//! 團隊協作的訊息與狀態（teams.rs）：用真的 tap-code-server，成員是終端（不必裝 CLI）。成員的會話結束
//! （休眠、使用者結束）之後再送訊息會恢復成新的會話、訊息送到新的會話；使用者在成員自己的會話頁按
//! 「恢复」時團隊改指新的會話；派發失敗、狀態不對的停止與重試回錯，不悄悄改任務；時間線給最新一頁、
//! 往前翻得到更早的。統籌從自己的會話照團隊說明的命令協調成員（`tap-code-server team …`），別的會話、
//! 別的團隊、成員越權都被拒絕（成員的終端換成照命令檔執行的腳本，見 `FAKE_SHELL`）。
#![cfg(unix)]

use crate::common;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

/// 測試裡 git 的作者（後端替你提交、測試自己提交都用它）。
const GIT_AUTHOR: [(&str, &str); 4] = [
    ("GIT_AUTHOR_NAME", "测试"),
    ("GIT_AUTHOR_EMAIL", "test@example.com"),
    ("GIT_COMMITTER_NAME", "测试"),
    ("GIT_COMMITTER_EMAIL", "test@example.com"),
];

/// 測試用的終端（後端的 `SHELL`）：照順序執行寫給這個會話的命令檔（`<會話>-<序號>.sh`），輸出寫在
/// `<會話>-<序號>.out`，最後一行是 `exit=<結束碼>`。命令是終端的子程序，跟 CLI 在終端裡跑命令一樣。
const FAKE_SHELL: &str = r#"#!/bin/sh
if [ "${1:-}" = "--tap-probe-ready" ]; then exit 0; fi
dir="$TEAM_TEST_COMMANDS"
while :; do
  for file in "$dir/$TAP_CODE_SESSION"-*.sh; do
    [ -f "$file" ] || continue
    sh "$file" > "$file.part" 2>&1
    echo "exit=$?" >> "$file.part"
    mv "$file.part" "${file%.sh}.out"
    rm -f "$file"
  done
  sleep 0.1
done
"#;

/// 寫入測試用執行腳本並預熱至不再回傳 ETXTBSY（避免同程序其他測試執行緒同時 fork 時留下寫入代號）。
fn write_executable_script(path: &Path, content: &str, probe_arg: &str) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::write(path, content).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let start = Instant::now();
    while let Err(error) = Command::new(path)
        .arg(probe_arg)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
    {
        if error.kind() != std::io::ErrorKind::ExecutableFileBusy
            || start.elapsed() > Duration::from_secs(30)
        {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// 一台測試用的後端：暫時的資料目錄與專案目錄，結束時收掉後端與會話的保管程序。流程頁的整合測試（`team_flow.rs`）也用。
pub(crate) struct Backend {
    child: Child,
    pub(crate) address: String,
    pub(crate) token: String,
    _reaper: common::HolderReaper,
    pub(crate) data: tempfile::TempDir,
    project: tempfile::TempDir,
    /// 測試用終端的命令檔（`with_fake_shell`）。
    commands: tempfile::TempDir,
    sent: AtomicUsize,
}

impl Backend {
    fn start() -> Self {
        Self::launch(false)
    }

    /// 成員的終端是 `FAKE_SHELL`：測試照 `run` 在會話裡執行命令。
    pub(crate) fn with_fake_shell() -> Self {
        Self::launch(true)
    }

    fn launch(fake_shell: bool) -> Self {
        Self::configured(fake_shell, |_, _| {}).0
    }

    fn launch_with_isolated_home(fake_shell: bool, isolated_home: bool) -> Self {
        Self::configured(fake_shell, |command, root| {
            if isolated_home {
                command.env("HOME", root);
            }
        })
        .0
    }

    fn configured(
        fake_shell: bool,
        configure: impl FnOnce(&mut Command, &Path),
    ) -> (Self, Command) {
        let data = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let commands = tempfile::tempdir().unwrap();
        let reaper = common::HolderReaper::new(data.path());
        reaper.watch_dir(project.path());
        reaper.watch_dir(commands.path());
        let dir = data.path().to_str().unwrap().to_string();
        let created = Command::new(SERVER)
            .args(["--data-dir", &dir, "token", "create"])
            .output()
            .unwrap();
        let token: Value = serde_json::from_slice(&created.stdout).unwrap();
        let token = token["token"].as_str().unwrap().to_string();
        let mut command = Command::new(SERVER);
        command
            .args(["--data-dir", &dir, "serve", "--listen", "127.0.0.1:0"])
            .env_remove("TAP_CODE_SESSION")
            .env_remove("TAP_CODE_TEAM_ID")
            // 狀態測試只讀隔離的原生紀錄，不碰執行測試者的 CLI 設定與歷史。
            .env("CLAUDE_CONFIG_DIR", commands.path().join("claude"))
            .env("CODEX_HOME", commands.path().join("codex"))
            // 整合測試使用充足假資源，避免受測試機真實可用記憶體或 tapcode-members.slice 影響而誤報失敗。
            .env("TAP_CODE_TEST_ADMISSION_AMPLE", "1")
            // 合併前替你提交、合併提交要有作者（跑測試的機器不一定設了 git 的 user）。
            .envs(GIT_AUTHOR);
        if fake_shell {
            let shell = commands.path().join("fake-shell.sh");
            write_executable_script(&shell, FAKE_SHELL, "--tap-probe-ready");
            command
                .env("SHELL", &shell)
                .env("TEAM_TEST_COMMANDS", commands.path());
        }
        configure(&mut command, commands.path());
        let (child, address) = Self::spawn(&mut command);
        (
            Self {
                child,
                address,
                token,
                _reaper: reaper,
                data,
                project,
                commands,
                sent: AtomicUsize::new(0),
            },
            command,
        )
    }

    fn spawn(command: &mut Command) -> (Child, String) {
        let mut child = command
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let address = loop {
            let line = lines.next().expect("server exited").unwrap();
            if let Some(at) = line.find("listening http://127.0.0.1:") {
                break line[at + "listening http://".len()..].trim().to_string();
            }
        };
        std::thread::spawn(move || lines.for_each(drop));
        (child, address)
    }

    /// 在會話的終端裡執行一行命令（`with_fake_shell`），傳回有沒有成功與輸出。
    pub(crate) async fn run(&self, session: &str, command: &str) -> (bool, String) {
        let n = self.sent.fetch_add(1, Ordering::Relaxed);
        let dir = self.commands.path();
        let staged = dir.join(format!("{session}-{n}.tmp"));
        std::fs::write(&staged, command).unwrap();
        std::fs::rename(&staged, dir.join(format!("{session}-{n}.sh"))).unwrap();
        let out = dir.join(format!("{session}-{n}.out"));
        let start = Instant::now();
        while !out.exists() {
            assert!(
                start.elapsed() < Duration::from_secs(60),
                "会话 {session} 没有执行：{command}"
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let text = std::fs::read_to_string(&out).unwrap();
        let (output, code) = text.rsplit_once("exit=").unwrap();
        (code.trim() == "0", output.trim().to_string())
    }

    /// 協調命令的開頭（統籌收到的說明裡寫的那一段）。
    pub(crate) fn command_base(&self) -> String {
        let data = self.data.path().canonicalize().unwrap();
        format!("'{SERVER}' --data-dir '{}'", data.display())
    }

    pub(crate) async fn project_id(&self) -> String {
        let project = self
            .ok(
                "POST",
                "/projects",
                Some(json!({ "name": "应用", "path": self.project.path() })),
            )
            .await;
        project["id"].as_str().unwrap().to_string()
    }

    /// 成員都是終端的團隊：（名稱、要不要 worktree），第一位是統籌。傳回團隊 ID 與成員的佔位 ID。
    pub(crate) async fn team_of(
        &self,
        project: &str,
        name: &str,
        worktree: bool,
        members: &[(&str, bool)],
    ) -> (String, Vec<String>) {
        let members: Vec<Value> = members
            .iter()
            .map(|(name, worktree)| {
                json!({ "displayName": name, "agent": "shell", "useWorktree": worktree })
            })
            .collect();
        let detail = self
            .ok(
                "POST",
                "/teams",
                Some(json!({
                    "projectId": project,
                    "name": name,
                    "autoWorktree": worktree,
                    "members": members,
                })),
            )
            .await;
        let ids = detail["members"]
            .as_array()
            .unwrap()
            .iter()
            .map(|member| member["sessionId"].as_str().unwrap().to_string())
            .collect();
        (detail["id"].as_str().unwrap().to_string(), ids)
    }

    pub(crate) async fn wake(&self, team: &str, member: &str) -> String {
        self.ok(
            "POST",
            &format!("/teams/{team}/members/{member}/wake"),
            Some(json!({})),
        )
        .await["sessionId"]
            .as_str()
            .unwrap()
            .to_string()
    }

    pub(crate) async fn tasks(&self, team: &str) -> Vec<Value> {
        self.ok("GET", &format!("/teams/{team}"), None).await["tasks"]
            .as_array()
            .unwrap()
            .clone()
    }

    pub(crate) async fn call(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        let client = reqwest::Client::new();
        let url = format!("http://{}/api/v1{path}", self.address);
        let request = match method {
            "GET" => client.get(url),
            "POST" => client.post(url),
            "PATCH" => client.patch(url),
            "PUT" => client.put(url),
            "DELETE" => client.delete(url),
            other => panic!("{other}"),
        };
        let mut request = request.bearer_auth(&self.token);
        if let Some(body) = body {
            request = request
                .header("content-type", "application/json")
                .body(body.to_string());
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        let bytes = response.bytes().await.unwrap();
        let value = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into_owned()));
        (status, value)
    }

    pub(crate) async fn ok(&self, method: &str, path: &str, body: Option<Value>) -> Value {
        let (status, value) = self.call(method, path, body).await;
        assert!(
            (200..300).contains(&status),
            "{method} {path}：{status} {value}"
        );
        value
    }

    /// 一個成員都是終端的團隊（Leader 與「成员」），傳回團隊 ID 與兩個成員的佔位 ID。
    async fn shell_team(&self) -> (String, String, String) {
        let project = self
            .ok(
                "POST",
                "/projects",
                Some(json!({ "name": "应用", "path": self.project.path() })),
            )
            .await;
        let detail = self
            .ok(
                "POST",
                "/teams",
                Some(json!({
                    "projectId": project["id"],
                    "name": "终端组",
                    "autoWorktree": false,
                    "members": [
                        { "displayName": "Leader", "agent": "shell" },
                        { "displayName": "成员", "agent": "shell" },
                    ],
                })),
            )
            .await;
        let members = detail["members"].as_array().unwrap();
        (
            detail["id"].as_str().unwrap().to_string(),
            members[0]["sessionId"].as_str().unwrap().to_string(),
            members[1]["sessionId"].as_str().unwrap().to_string(),
        )
    }

    async fn session(&self, id: &str) -> Value {
        let list = self.ok("GET", "/sessions", None).await;
        list.as_array()
            .unwrap()
            .iter()
            .find(|session| session["id"] == id)
            .cloned()
            .unwrap_or_else(|| panic!("找不到会话 {id}"))
    }

    pub(crate) async fn queued(&self, id: &str) -> Vec<String> {
        self.session(id).await["queue"]
            .as_array()
            .map(|items| {
                items
                    .iter()
                    .map(|item| item["text"].as_str().unwrap().to_string())
                    .collect()
            })
            .unwrap_or_default()
    }

    pub(crate) async fn end(&self, id: &str) {
        self.ok("POST", &format!("/sessions/{id}/terminate"), None)
            .await;
        let start = Instant::now();
        while self.session(id).await["status"] == "running" {
            assert!(start.elapsed() < Duration::from_secs(10), "会话没有结束");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    async fn member_sessions(&self, team: &str) -> Vec<String> {
        self.ok("GET", &format!("/teams/{team}"), None).await["members"]
            .as_array()
            .unwrap()
            .iter()
            .map(|member| member["sessionId"].as_str().unwrap().to_string())
            .collect()
    }

    async fn fake_cli(&self, agent: &str) {
        let executable = self.commands.path().join(format!("fake-{agent}"));
        let script = format!(
            r#"#!/bin/sh
if [ "$1" = "--version" ]; then echo '2.1.152'; exit 0; fi
printf '%s\n' "$@" > '{}/'$TAP_CODE_SESSION.args
exec sh '{}'
"#,
            self.commands.path().display(),
            self.commands.path().join("fake-shell.sh").display()
        );
        write_executable_script(&executable, &script, "--version");
        self.ok(
            "PUT",
            &format!("/agents/{agent}"),
            Some(json!({"executable": executable})),
        )
        .await;
    }

    async fn launched_args(&self, id: &str) -> Vec<String> {
        let path = self.commands.path().join(format!("{id}.args"));
        let start = Instant::now();
        while !path.exists() {
            assert!(start.elapsed() < Duration::from_secs(30));
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        std::fs::read_to_string(path)
            .unwrap()
            .lines()
            .map(String::from)
            .collect()
    }

    async fn wait_status(&self, team: &str, member: usize, model: &str) -> Value {
        self.wait_status_after(team, member, model, 0).await
    }

    async fn wait_status_after(
        &self,
        team: &str,
        member: usize,
        model: &str,
        revision: u64,
    ) -> Value {
        let start = Instant::now();
        loop {
            let detail = self.ok("GET", &format!("/teams/{team}"), None).await;
            // 輪詢在整批更新完才遞增修訂號；摘要先讀修訂號再讀資料，同時等兩者才確認這次更新。
            if detail["members"][member]["cliStatus"]["model"] == model
                && detail["revision"].as_u64().unwrap() > revision
            {
                return detail;
            }
            assert!(start.elapsed() < Duration::from_secs(15), "{detail}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        // 接著欄位順序由 reaper.drop() 精準收掉殘留保管程序並結束看守，最後刪除暫存目錄。
    }
}

fn held_claude() -> (Backend, Command) {
    use std::{fs, os::unix::fs::PermissionsExt};
    Backend::configured(false, |command, root| {
        let cli = root.join("claude");
        fs::create_dir(root.join("sessions")).unwrap();
        fs::write(
            &cli,
            r#"#!/bin/sh
if [ "$1" = --version ]; then echo '2.1.152'; exit; fi
echo "$$" > "$CLAUDE_CONFIG_DIR/pid"
if [ -f "$CLAUDE_CONFIG_DIR/capture-keys" ]; then stty -icanon -echo; exec cat > "$CLAUDE_CONFIG_DIR/keys"; fi
while IFS= read -r line; do printf '%s\n' "$line" >> "$CLAUDE_CONFIG_DIR/received"; done
"#,
        )
        .unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
        command
            .env("HOME", root)
            .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
            .env("CLAUDE_CONFIG_DIR", root)
            .env("TAP_CODE_HOLD", "1")
            .env_remove("TAP_CODE_SESSION");
    })
}

#[tokio::test]
async fn held_cli_receives_pending_messages_in_order_after_backend_restart() {
    use std::fs;
    let (mut backend, mut command) = held_claude();
    let root = backend.commands.path();
    let received = root.join("received");
    let project = backend.project_id().await;
    let session = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({"projectId":project,"agent":"claude"})),
        )
        .await;
    let id = session["id"].as_str().unwrap();
    let mut expected = Vec::new();
    for text in ["first", "second"] {
        expected.push(
            backend
                .ok(
                    "POST",
                    &format!("/sessions/{id}/queue"),
                    Some(json!({"text":text})),
                )
                .await,
        );
    }
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert_eq!(backend.session(id).await["queue"], json!(expected));
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    let registry = json!({"pid":pid.trim().parse::<u32>().unwrap(),"status":"idle","sessionId":session["agentSessionId"]});
    fs::write(
        root.join(format!("sessions/{}.json", pid.trim())),
        registry.to_string(),
    )
    .unwrap();
    let start = Instant::now();
    loop {
        let input = fs::read_to_string(&received).unwrap_or_default();
        let lines: Vec<_> = input
            .lines()
            .map(|line| {
                line.strip_prefix("\x1b[200~")
                    .and_then(|text| text.strip_suffix("\x1b[201~"))
                    .unwrap_or(line)
            })
            .collect();
        if lines == ["first", "second"] && backend.queued(id).await.is_empty() {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "{:?}: {}",
            fs::read_to_string(&received),
            backend.session(id).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(id).await;
}

#[tokio::test]
async fn unreadable_queue_is_archived_without_interrupting_either_session() {
    let (mut backend, mut command) = held_claude();
    let project = backend.project_id().await;
    let mut sessions = Vec::new();
    for title in ["正常的队列", "损坏的队列"] {
        let session = backend
            .ok(
                "POST",
                "/sessions",
                Some(json!({"projectId":project,"agent":"claude","title":title})),
            )
            .await;
        let id = session["id"].as_str().unwrap().to_string();
        let item = backend
            .ok(
                "POST",
                &format!("/sessions/{id}/queue"),
                Some(json!({"text":title})),
            )
            .await;
        sessions.push((id, item));
    }
    let [(healthy, pending), (broken, _)] = sessions.as_slice() else {
        unreachable!()
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    let original = "[{broken";
    assert_eq!(
        db.execute(
            "UPDATE session_queues SET data=?2 WHERE id=?1",
            [broken.as_str(), original]
        )
        .unwrap(),
        1
    );
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert_eq!(backend.session(broken).await["status"], "running");
    assert!(backend.queued(broken).await.is_empty());
    assert_eq!(backend.session(healthy).await["queue"], json!([pending]));
    backend
        .ok(
            "POST",
            &format!("/sessions/{broken}/queue"),
            Some(json!({"text":"新消息"})),
        )
        .await;
    assert_eq!(backend.queued(broken).await, ["新消息"]);
    let logs = std::fs::read_to_string(backend.data.path().join("logs/tap-code.log")).unwrap();
    assert!(logs
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .any(|entry| entry["level"] == "warn"
            && entry["message"].as_str().is_some_and(|message| message
                .contains("无法恢复会话「损坏的队列」的排队消息")
                && message.contains("line 1"))));
    backend.end(broken).await;
    backend.end(healthy).await;
    let archived: String = db
        .query_row(
            "SELECT data FROM session_queues WHERE id GLOB ?1",
            [format!("{broken}:unreadable:*")],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(archived, original);
}

#[tokio::test]
async fn info_advertises_team_task_cancellation() {
    let backend = Backend::start();
    assert_eq!(
        backend.ok("GET", "/info", None).await["capabilities"]["teamTaskCancel"],
        true
    );
}

async fn wait_verify(backend: &Backend, team: &str, id: &Value, status: &str) -> Value {
    let start = Instant::now();
    loop {
        let list = backend
            .ok("GET", &format!("/teams/{team}/verify"), None)
            .await;
        let job = list["jobs"]
            .as_array()
            .unwrap()
            .iter()
            .find(|job| &job["id"] == id)
            .unwrap();
        if job["status"] == status {
            return job.clone();
        }
        assert!(start.elapsed() < Duration::from_secs(20), "{job}");
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
}

#[tokio::test]
async fn verify_cli_captures_the_callers_linked_worktree_and_rejects_other_repositories() {
    use std::fs;
    let backend = Backend::with_fake_shell();
    let root = backend.project.path();
    git_repo(root);
    fs::write(root.join("tracked"), "main\n").unwrap();
    git(root, &["add", "tracked"]);
    git(root, &["commit", "-qm", "base"]);
    let outside = tempfile::tempdir().unwrap();
    let linked = outside.path().join("member");
    git(
        root,
        &[
            "worktree",
            "add",
            "-qb",
            "team/member",
            linked.to_str().unwrap(),
        ],
    );
    fs::write(linked.join("tracked"), "member\n").unwrap();
    git(&linked, &["commit", "-qam", "member change"]);
    let commit = git(&linked, &["rev-parse", "HEAD"]).trim().to_string();
    fs::create_dir(linked.join("sub")).unwrap();
    fs::write(linked.join("dirty"), "dirty\n").unwrap();
    fs::write(root.join("tap-code.json"),json!({"verify":[{"name":"检查","group":"rust","command":"cat tracked; if test -f dirty; then cat dirty; fi"}]}).to_string()).unwrap();
    let (team, leader_id, member) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader_id).await;
    let worker = backend.wake(&team, &member).await;
    let run = |dir: &Path| {
        format!(
            "cd '{}' && \"$TAP_CODE_SERVER\" team verify 检查 --wait 1",
            dir.display()
        )
    };
    // 非統籌席位成員不可透過 CLI 要求驗證。
    let (ok, text) = backend.run(&worker, &run(&linked.join("sub"))).await;
    assert!(
        !ok && text.contains("验证由统筹在整合分支统一执行") && text.contains("成员不能要求验证"),
        "{text}"
    );
    let (ok, text) = backend.run(&leader, &run(&linked.join("sub"))).await;
    assert!(
        ok && text.contains(linked.to_str().unwrap())
            && text.contains("team/member")
            && text.contains(&commit),
        "{text}"
    );
    let url = format!("/teams/{team}/verify");
    let jobs = backend.ok("GET", &url, None).await;
    let job = &jobs["jobs"][0];
    assert_eq!(job["sourceDir"], json!(linked));
    assert_eq!(job["branch"], "team/member");
    assert_eq!(job["commit"], commit);
    assert_eq!(job["tail"], "member\ndirty");
    let log = fs::read_to_string(job["logPath"].as_str().unwrap()).unwrap();
    assert!(
        log.contains(&commit)
            && log.contains("team/member")
            && log.contains(linked.to_str().unwrap())
    );
    let other = outside.path().join("other");
    fs::create_dir(&other).unwrap();
    git_repo(&other);
    for dir in [&other, outside.path()] {
        let (ok, text) = backend.run(&leader, &run(dir)).await;
        assert!(!ok && text.contains("当前目录不属于本团队的项目"), "{text}");
    }
    let shared = outside.path().join("same");
    git(
        root,
        &[
            "worktree",
            "add",
            "--detach",
            shared.to_str().unwrap(),
            &commit,
        ],
    );
    fs::write(shared.join("dirty"), "dirty\n").unwrap();
    let (ok, text) = backend.run(&leader, &run(&shared)).await;
    assert!(
        ok && text.contains("已有结果")
            && text.contains(shared.to_str().unwrap())
            && text.contains("分离的 HEAD")
            && text.contains(job["id"].as_str().unwrap()),
        "{text}"
    );
    assert_eq!(
        backend.ok("GET", &url, None).await["jobs"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    let legacy = backend
        .ok(
            "POST",
            &url,
            Some(json!({"sessionId":worker,"name":"检查"})),
        )
        .await;
    let legacy = wait_verify(&backend, &team, &legacy["job"]["id"], "passed").await;
    assert_eq!(legacy["sourceDir"], json!(root));
    assert_eq!(legacy["tail"], "main");
    // 端到端測試 CLI 多次 --commit 參數解析與 git cat-file -e 查核（含主倉庫與 linked worktree 提交）。
    let root_commit = git(root, &["rev-parse", "--short", "HEAD"])
        .trim()
        .to_string();
    let short_linked = git(&linked, &["rev-parse", "--short", "HEAD"])
        .trim()
        .to_string();
    let (ok, assign_out) = backend
        .run(
            &leader,
            r#""$TAP_CODE_SERVER" team assign --to 成员 --title 提交核对 --prompt 核对多次commit"#,
        )
        .await;
    assert!(ok && assign_out.contains("T01"), "{assign_out}");
    // linked 與 shared 工作樹仍留有測試驗證快照時寫入的 dirty 未追蹤檔：直接回報完成會被攔下（主目錄的 tap-code.json 則被排除）。
    let (dirty_ok, dirty_out) = backend
        .run(
            &worker,
            &format!(
                r#""$TAP_CODE_SERVER" team report --task T01 --status done --commit {root_commit} --commit {short_linked} --changes "- 改动一" --verification "- cargo test 通过" --notes "无遗留""#
            ),
        )
        .await;
    assert!(
        !dirty_ok
            && dirty_out.contains("工作树「member」、「same」存在未提交或未追踪的文件")
            && dirty_out.contains("dirty")
            && !dirty_out.contains("tap-code.json"),
        "{dirty_out}"
    );
    fs::remove_file(linked.join("dirty")).unwrap();
    fs::remove_file(shared.join("dirty")).unwrap();
    let (ok, rep_out) = backend
        .run(
            &worker,
            &format!(
                r#""$TAP_CODE_SERVER" team report --task T01 --status done --commit {root_commit} --commit {short_linked} --changes "- 改动一" --verification "- cargo test 通过" --notes "无遗留""#
            ),
        )
        .await;
    assert!(ok && rep_out.contains("任务 T01"), "{rep_out}");
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let t01_text = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["kind"] == "task_done" && e["payload"]["taskCode"] == "T01")
        .unwrap()["payload"]["text"]
        .as_str()
        .unwrap();
    assert_eq!(
        t01_text,
        format!(
            "### 提交\n{root_commit}、{short_linked}\n\n### 改动\n- 改动一\n\n### 验证\n- cargo test 通过\n\n### 未覆盖与注意事项\n无遗留"
        )
    );
    backend.end(&worker).await;
    backend.end(&leader).await;
}

#[tokio::test]
async fn verification_uses_project_definitions_for_member_snapshots_and_cache_keys() {
    let backend = Backend::with_fake_shell();
    let root = backend.project.path();
    git_repo(root);
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(&project, "验证", true, &[("统筹", false), ("开发", true)])
        .await;
    let worker = backend.wake(&team, &members[1]).await;
    let session = backend.session(&worker).await;
    let worktree = Path::new(session["worktree"]["path"].as_str().unwrap());
    assert!(!worktree.join("tap-code.json").exists());
    std::fs::write(root.join("source"), "project").unwrap();
    std::fs::write(worktree.join("source"), "member").unwrap();
    let configure = |dir: &Path, group: &str, command: &str| {
        std::fs::write(dir.join("tap-code.json"), json!({"verify":[{"name":"检查","group":group,"command":command}],"verifyGroups":{(group):2}}).to_string()).unwrap();
    };
    let url = format!("/teams/{team}/verify");
    let request = || Some(json!({"sessionId":worker,"name":"检查"}));
    let mut previous = Value::Null;
    let mut tree = Value::Null;
    for (group, command, output) in [
        ("cpu", "cat source", "member"),
        ("cpu", "echo v2; cat source", "v2\nmember"),
        ("rust", "echo v2; cat source", "v2\nmember"),
    ] {
        configure(root, group, command);
        let result = backend.ok("POST", &url, request()).await;
        let id = &result["job"]["id"];
        assert_ne!(*id, previous);
        if !tree.is_null() {
            assert_eq!(result["job"]["contentHash"], tree);
        }
        tree = result["job"]["contentHash"].clone();
        let passed = wait_verify(&backend, &team, id, "passed").await;
        assert_eq!(passed["tail"], output);
        assert_eq!(passed["group"], group);
        let cached = backend.ok("POST", &url, request()).await;
        assert_eq!(cached["cached"], true);
        assert_eq!(cached["job"]["id"], *id);
        // 沿用既有結果時排隊時間照舊，最近一次被要求的時刻（整體與這位要求者的）更新到這一次。
        assert_eq!(cached["job"]["queuedAt"], passed["queuedAt"]);
        let requested = cached["job"]["requestedAt"].as_u64().unwrap();
        assert!(
            requested >= passed["finishedAt"].as_u64().unwrap(),
            "{cached}"
        );
        assert_eq!(cached["job"]["requests"][worker.as_str()], requested);
        previous = id.clone();
    }
    configure(worktree, "fallback", "echo fallback; cat source");
    git(worktree, &["add", "tap-code.json"]);
    git(worktree, &["commit", "-qm", "worktree config"]);
    let root_wins = backend.ok("POST", &url, request()).await;
    assert_eq!(
        wait_verify(&backend, &team, &root_wins["job"]["id"], "passed").await["tail"],
        "v2\nmember"
    );
    std::fs::write(root.join("tap-code.json"), "{\"actions\":[]}").unwrap();
    assert_ne!(backend.call("POST", &url, request()).await.0, 200);
    std::fs::remove_file(root.join("tap-code.json")).unwrap();
    let fallback = backend.ok("POST", &url, request()).await;
    let passed = wait_verify(&backend, &team, &fallback["job"]["id"], "passed").await;
    assert_eq!(passed["tail"], "fallback\nmember");
    assert_eq!(passed["group"], "fallback");
    backend.end(&worker).await;
}

#[tokio::test]
async fn team_verification_shares_resources_snapshots_results_and_recovers_queued_jobs() {
    use std::fs;
    let (mut backend, mut command) = Backend::configured(true, |_, _| {});
    git_repo(backend.project.path());
    let gate = backend.commands.path().join("gate");
    let guard = backend.commands.path().join("guard");
    let config = json!({"verify":[
        {"name":"占用","group":"cpu","command":format!("echo $$ > '{}'; while [ ! -f '{}' ]; do sleep 0.1; done",guard.display(),gate.display())},
        {"name":"测试","group":"cpu","command":"cat tracked extra"},
        {"name":"并行","group":"net","command":"echo error >&2; exit 9"},
        {"name":"统筹独立验证","group":"cpu","command":"true"}
    ],"verifyGroups":{"cpu":1}});
    fs::write(
        backend.project.path().join("tap-code.json"),
        config.to_string(),
    )
    .unwrap();
    let tracked = backend.project.path().join("tracked");
    fs::write(&tracked, "base\n").unwrap();
    git(backend.project.path(), &["add", "tracked"]);
    git(
        backend.project.path(),
        &[
            "-c",
            "user.name=测试",
            "-c",
            "user.email=t@example.com",
            "commit",
            "-qm",
            "base",
        ],
    );
    fs::write(&tracked, "dirty\n").unwrap();
    let extra = backend.project.path().join("extra");
    fs::write(&extra, "first\n").unwrap();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "验证",
            false,
            &[("统筹", false), ("开发", false), ("测试", false)],
        )
        .await;
    let mut ids = Vec::new();
    for member in members {
        ids.push(backend.wake(&team, &member).await);
    }
    let url = format!("/teams/{team}/verify");
    let post = |name: &str, idx: usize| Some(json!({"name":name,"sessionId":ids[idx]}));
    assert_eq!(
        backend.ok("GET", "/info", None).await["capabilities"]["teamVerify"],
        true
    );
    let first = backend.ok("POST", &url, post("占用", 1)).await["job"]["id"].clone();
    wait_verify(&backend, &team, &first, "running").await;
    assert_eq!(
        backend.ok("POST", &url, post("占用", 1)).await["job"]["id"],
        first
    );
    let queued = backend.ok("POST", &url, post("测试", 1)).await["job"]["id"].clone();
    let attached = backend.ok("POST", &url, post("测试", 2)).await;
    assert_eq!(attached["job"]["id"], queued);
    assert_eq!(attached["job"]["requesters"], json!([ids[1], ids[2]]));
    assert_eq!(attached["position"], 1);
    let fail = backend.ok("POST", &url, post("并行", 2)).await["job"]["id"].clone();
    assert_eq!(
        wait_verify(&backend, &team, &fail, "failed").await["exitCode"],
        9
    );
    let summary = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(summary["stats"]["verifyRunning"], 1);
    assert_eq!(summary["stats"]["verifyQueued"], 1);
    assert_eq!(
        backend.ok("POST", &url, post("并行", 2)).await["cached"],
        true
    );
    let start = Instant::now();
    while !backend
        .queued(&ids[2])
        .await
        .iter()
        // 直接送給要求者的那一則以「【验证结果】」開頭，失敗時接上日誌尾段。
        .any(|s| s.contains("【验证结果】并行 · 失败") && s.contains("error") && s.contains(".log"))
    {
        assert!(start.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    fs::write(&extra, "second\n").unwrap();
    let changed = backend.ok("POST", &url, post("测试", 1)).await["job"]["id"].clone();
    assert_ne!(changed, queued);
    fs::write(&tracked, "later\n").unwrap();
    let pid = fs::read_to_string(&guard)
        .unwrap()
        .trim()
        .parse::<u32>()
        .unwrap();
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    wait_verify(&backend, &team, &first, "interrupted").await;
    let passed = wait_verify(&backend, &team, &queued, "passed").await;
    let later = wait_verify(&backend, &team, &changed, "passed").await;
    assert!(passed["finishedAt"].as_u64().unwrap() <= later["startedAt"].as_u64().unwrap());
    assert_eq!(
        backend
            .ok(
                "GET",
                &format!("{url}/{}/log?tail=2", queued.as_str().unwrap()),
                None
            )
            .await,
        "dirty\nfirst"
    );
    assert_eq!(
        backend
            .ok(
                "GET",
                &format!("{url}/{}/log?tail=1", changed.as_str().unwrap()),
                None
            )
            .await,
        "second"
    );
    assert!(!tap_code_server::system::alive(pid));
    fs::write(&tracked, "dirty\n").unwrap();
    let cache = backend.ok("POST", &url, post("测试", 1)).await;
    assert_eq!(cache["cached"], true);
    assert_eq!(cache["job"]["id"], changed);
    let (ok, text) = backend
        .run(
            &ids[1],
            r#""$TAP_CODE_SERVER" team verify 测试 --rerun --wait 1"#,
        )
        .await;
    assert!(
        !ok && text.contains("成员不能要求验证"),
        "成员不应允许 --rerun 要求验证：{text}"
    );
    // 頁面由使用者指定成員工作目錄觸發 --rerun，仍照舊運作並將結果送給該成員而不另開統籌一輪。
    let rerun_resp = backend
        .ok(
            "POST",
            &url,
            Some(json!({"name":"测试","sessionId":ids[1],"rerun":true})),
        )
        .await;
    let rerun = rerun_resp["job"]["id"].clone();
    wait_verify(&backend, &team, &rerun, "passed").await;
    let start = Instant::now();
    while !backend
        .queued(&ids[1])
        .await
        .iter()
        .any(|s| s.contains("【验证结果】测试 · 通过"))
    {
        assert!(start.elapsed() < Duration::from_secs(18));
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
    // 成員仍會收到自己的結果；沒有新結論時，不單獨開統籌的一輪。
    // 超過 5 秒合併等待與佇列輪詢，才確認沒有額外通知。
    tokio::time::sleep(Duration::from_secs(8)).await;
    // 重啟前未送達的結果會補送；只檢查這次重跑的驗證。
    let contains_rerun = |payload: &Value| {
        payload["entries"].as_array().is_some_and(|entries| {
            entries
                .iter()
                .any(|entry| entry["kind"] == "verify" && entry["verifyJobId"] == rerun)
        })
    };
    assert!(!backend.session(&ids[0]).await["queue"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|item| contains_rerun(&item["teamNotice"]["payload"])));
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert!(!detail["events"].as_array().unwrap().iter().any(|event| {
        event["kind"] == "system"
            && event["payload"]["notice"] == true
            && contains_rerun(&event["payload"])
    }));
    // 統籌自己的驗證仍直接回報，無須等成員的新結論或保底時間。
    let own = backend
        .ok(
            "POST",
            &url,
            Some(json!({"name":"统筹独立验证","sessionId":ids[0],"rerun":true})),
        )
        .await;
    wait_verify(&backend, &team, &own["job"]["id"], "passed").await;
    let start = Instant::now();
    while !backend
        .queued(&ids[0])
        .await
        .iter()
        .any(|s| s.contains("【验证结果】统筹独立验证 · 通过"))
    {
        assert!(start.elapsed() < Duration::from_secs(18));
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
    let leader_session = backend.session(&ids[0]).await;
    let direct = leader_session["queue"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["teamNotice"]["payload"]["jobId"] == own["job"]["id"])
        .unwrap();
    assert_eq!(direct["teamNotice"]["payload"]["markdown"], true);
    assert_eq!(direct["teamNotice"]["payload"]["directVerification"], true);
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let states = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "verify" && e["payload"]["jobId"] == queued)
        .map(|e| e["payload"]["status"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert!(states.starts_with(&["queued"]) && states.ends_with(&["running", "passed"]));
    for id in ids {
        backend.end(&id).await;
    }
}

#[tokio::test]
async fn unreadable_session_list_does_not_prevent_startup() {
    let (mut backend, mut command) = Backend::configured(false, |_, _| {});
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.execute("INSERT INTO sessions VALUES ('broken', '{}')", [])
        .unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert_eq!(backend.ok("GET", "/projects", None).await, json!([]));
    let logs = std::fs::read_to_string(backend.data.path().join("logs/tap-code.log")).unwrap();
    assert!(logs.contains("无法读取会话列表"));
}

#[tokio::test(flavor = "multi_thread")]
async fn member_launch_settings_survive_lazy_start_restore_and_replacement() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let profile = backend
        .ok(
            "POST",
            "/agents/claude/profiles",
            Some(json!({"name":"团队配置"})),
        )
        .await["id"]
        .clone();
    let project = backend.project_id().await;
    let args = json!([
        "--model",
        "sonnet",
        "--effort",
        "high",
        "--permission-mode",
        "acceptEdits"
    ]);
    let created = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId":project, "name":"配置组", "autoWorktree":false,
                "members":[{"displayName":"统筹", "agent":"claude", "args":args, "profile":profile}, {"displayName":"待命", "agent":"shell"}]
            })),
        )
        .await;
    let team = created["id"].as_str().unwrap();
    assert_eq!(created["members"][0]["args"], args);
    assert_eq!(created["members"][0]["profile"], profile);
    assert!(created["members"][0].get("cliStatus").unwrap().is_null());
    let pending = created["members"][0]["sessionId"].as_str().unwrap();
    assert!(pending.starts_with("pending:"));
    let first = backend.wake(team, pending).await;
    for id in [&first, &backend.wake(team, &first).await] {
        let launched = backend.launched_args(id).await;
        for pair in [
            ["--model", "sonnet"],
            ["--effort", "high"],
            ["--permission-mode", "acceptEdits"],
        ] {
            assert!(launched.windows(2).any(|args| args == pair), "{launched:?}");
        }
        assert_eq!(backend.session(id).await["profile"], profile);
    }
    backend.end(&first).await;
    let second = backend.wake(team, &first).await;
    assert_ne!(first, second);
    let launched = backend.launched_args(&second).await;
    for pair in [
        ["--model", "sonnet"],
        ["--effort", "high"],
        ["--permission-mode", "acceptEdits"],
    ] {
        assert!(launched.windows(2).any(|args| args == pair), "{launched:?}");
    }
    assert_eq!(backend.session(&second).await["profile"], profile);

    // 從成員自己的會話頁改設定並接替，團隊保存的設定也跟著換。
    backend.end(&second).await;
    let changed = json!([
        "--model",
        "opus",
        "--effort",
        "low",
        "--permission-mode",
        "plan"
    ]);
    let replacement = backend.ok("POST", "/sessions", Some(json!({
        "projectId":project, "agent":"claude", "replaces":second, "args":changed, "profile":profile
    }))).await;
    let third = replacement["id"].as_str().unwrap();
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["members"][0]["sessionId"], third);
    assert_eq!(detail["members"][0]["args"], changed);
    assert_eq!(detail["members"][0]["profile"], profile);
    backend.end(third).await;
    backend
        .ok("DELETE", &format!("/sessions/{third}"), None)
        .await;
    let next = backend.member_sessions(team).await;
    let fourth = backend.wake(team, &next[0]).await;
    assert_ne!(
        backend.session(&fourth).await["agentSessionId"],
        replacement["agentSessionId"]
    );
    let launched = backend.launched_args(&fourth).await;
    for pair in [
        ["--model", "opus"],
        ["--effort", "low"],
        ["--permission-mode", "plan"],
    ] {
        assert!(launched.windows(2).any(|args| args == pair), "{launched:?}");
    }

    let added = backend
        .ok(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({
                "displayName":"成员", "agent":"claude", "args":args, "profile":profile
            })),
        )
        .await;
    assert_eq!(added["members"][2]["args"], args);
    assert_eq!(added["members"][2]["profile"], profile);
    assert!(added["members"][2].get("cliStatus").unwrap().is_null());
    let added_id = backend
        .wake(team, added["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let launched = backend.launched_args(&added_id).await;
    assert!(launched
        .windows(2)
        .any(|args| args == ["--permission-mode", "acceptEdits"]));
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(list["teams"][0]["members"][2]["args"], args);
    assert_eq!(list["teams"][0]["members"][2]["profile"], profile);
}

#[tokio::test(flavor = "multi_thread")]
async fn member_replies_and_their_conclusion_survive_a_backend_restart() {
    use std::{fs, io::Write};
    let (mut backend, mut command) = held_claude();
    let project = backend.project_id().await;
    let detail=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"投影","autoWorktree":false,"members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"claude","useWorktree":false}]}))).await;
    let team = detail["id"].as_str().unwrap();
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let session = backend.session(&worker).await;
    let conversation = session["agentSessionId"].as_str().unwrap();
    let root = backend.commands.path().to_owned();
    let folder = root
        .join("projects")
        .join(tap_code_server::native::encode_cwd(
            backend.project.path().to_str().unwrap(),
        ));
    fs::create_dir_all(&folder).unwrap();
    let path = folder.join(format!("{conversation}.jsonl"));
    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"title":"核对回复","assigneeSessionId":worker})),
        )
        .await;
    backend.ok("POST",&format!("/teams/{team}/report"),Some(json!({"sessionId":worker,"taskId":task["id"],"summary":"正在处理","status":"running"}))).await;
    let long_reply = format!("完整结论\n{}\n末尾保留", "界".repeat(10_000));
    let stamp = jiff::Timestamp::now();
    let assistant = |uuid: &str, at: &str, content: Value| json!({"type":"assistant","uuid":uuid,"sessionId":conversation,"timestamp":at,"message":{"role":"assistant","model":"fake","content":content}});
    let append = |value: Value| {
        writeln!(
            fs::OpenOptions::new()
                .append(true)
                .create(true)
                .open(&path)
                .unwrap(),
            "{value}"
        )
        .unwrap()
    };
    let text = |text: &str| json!([{"type":"text","text":text}]);
    append(assistant("old", "2020-01-01T00:00:00Z", text("加入前")));
    append(assistant(
        "silent",
        &stamp.to_string(),
        json!([{"type":"thinking","thinking":"内部思考"}]),
    ));
    append(assistant(
        "one",
        &stamp.to_string(),
        json!([{"type":"text","text":"第一则"},{"type":"text","text":"同一条记录的第二段"}]),
    ));
    append(assistant("two", &stamp.to_string(), text(&long_reply)));
    let registry = |status: &str| {
        let pid = fs::read_to_string(root.join("pid")).unwrap();
        fs::write(root.join(format!("sessions/{}.json",pid.trim())),json!({"pid":pid.trim().parse::<u32>().unwrap(),"status":status,"sessionId":conversation}).to_string()).unwrap();
    };
    registry("idle");
    for restart in [false, true] {
        if restart {
            backend.child.kill().unwrap();
            backend.child.wait().unwrap();
            (backend.child, backend.address) = Backend::spawn(&mut command);
            backend.wait_status(team, 1, "fake").await;
            tokio::time::sleep(Duration::from_secs(2)).await;
            let unchanged = backend.ok("GET", &format!("/teams/{team}"), None).await;
            let events = unchanged["events"].as_array().unwrap();
            assert_eq!(events.iter().filter(|e| e["kind"] == "reply").count(), 3);
            assert_eq!(
                events
                    .iter()
                    .filter(|e| e["payload"]["autoProjected"] == true)
                    .count(),
                1
            );
            backend.child.kill().unwrap();
            backend.child.wait().unwrap();
            append(assistant(
                "during-restart",
                &jiff::Timestamp::now().to_string(),
                text("停机期间"),
            ));
            let padding = json!({"type":"ignored","data":"x".repeat(64*1024)});
            for _ in 0..26 {
                append(padding.clone());
            }
            append(assistant(
                "three",
                &jiff::Timestamp::now().to_string(),
                text(&long_reply),
            ));
            (backend.child, backend.address) = Backend::spawn(&mut command);
        }
        let start = Instant::now();
        loop {
            let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
            let events = detail["events"].as_array().unwrap();
            let replies: Vec<_> = events.iter().filter(|e| e["kind"] == "reply").collect();
            let cards: Vec<_> = events
                .iter()
                .filter(|e| e["payload"]["autoProjected"] == true)
                .collect();
            if cards
                .last()
                .is_some_and(|e| e["payload"]["replyKey"] == if restart { "three" } else { "two" })
            {
                assert_eq!(replies.len(), if restart { 5 } else { 3 });
                if restart {
                    assert_eq!(replies[3]["payload"]["key"], "during-restart");
                }
                assert_eq!(replies[1]["payload"]["key"], "one#2");
                assert_eq!(replies.last().unwrap()["payload"]["text"], long_reply);
                assert!(replies.last().unwrap()["payload"]
                    .get("truncated")
                    .is_none());
                let conclusion = &cards.last().unwrap()["payload"];
                assert_eq!(conclusion["text"], long_reply);
                assert!(conclusion["summary"].as_str().unwrap().chars().count() <= 300);
                assert!(conclusion.get("clipped").is_none());
                assert_eq!(cards.len(), if restart { 2 } else { 1 });
                assert_eq!(replies[0]["sessionId"], worker);
                assert_eq!(replies[0]["taskId"], task["id"]);
                assert_eq!(
                    replies[0]["payload"],
                    json!({"text":"第一则","key":"one","at":stamp.as_millisecond()})
                );
                break;
            }
            assert!(start.elapsed() < Duration::from_secs(15), "{detail}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
    registry("busy");
    let start = Instant::now();
    while backend.session(&worker).await["cli"]["state"] != "busy" {
        assert!(start.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    for (name, input, expected, kind) in [
        (
            "Bash",
            json!({"command":"cargo test\necho ok"}),
            "cargo test\necho ok",
            "command",
        ),
        (
            "Edit",
            json!({"file_path":"src/main.rs","old_string":"a","new_string":"b"}),
            "Edit src/main.rs",
            "tool",
        ),
    ] {
        append(assistant(
            name,
            &stamp.to_string(),
            json!([{"type":"tool_use","id":name,"name":name,"input":input}]),
        ));
        let start = Instant::now();
        loop {
            let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
            let activity = &detail["members"][1]["activity"];
            if activity["text"] == expected {
                assert_eq!(
                    *activity,
                    json!({"kind":kind,"text":expected,"at":stamp.as_millisecond()})
                );
                break;
            }
            assert!(start.elapsed() < Duration::from_secs(10), "{detail}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
    registry("idle");
    let start = Instant::now();
    while !backend.ok("GET", &format!("/teams/{team}"), None).await["members"][1]["activity"]
        .is_null()
    {
        assert!(start.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(&worker).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn member_cli_status_combines_transcript_and_statusline_and_pushes_changes() {
    use tokio_tungstenite::tungstenite::Message;
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId":project, "name":"状态组", "autoWorktree":false,
                "members":[{"displayName":"统筹", "agent":"claude"}, {"displayName":"待命", "agent":"shell"}]
            })),
        )
        .await;
    let team = created["id"].as_str().unwrap();
    let id = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let session = backend.session(&id).await;
    let conversation = session["agentSessionId"].as_str().unwrap();
    let folder =
        backend
            .commands
            .path()
            .join("claude/projects")
            .join(tap_code_server::native::encode_cwd(
                backend.project.path().to_str().unwrap(),
            ));
    std::fs::create_dir_all(&folder).unwrap();
    let record = folder.join(format!("{conversation}.jsonl"));
    std::fs::write(&record, format!("{}\n", json!({
        "type":"assistant", "uuid":"a1", "sessionId":conversation,
        "permissionMode":"acceptEdits", "effort":"high",
        "message":{"role":"assistant", "model":"recorded-model", "content":[], "usage":{"input_tokens":123}}
    }))).unwrap();
    let initial = backend.wait_status(team, 0, "recorded-model").await;
    assert_eq!(
        initial["members"][0]["cliStatus"]["permissionMode"],
        "acceptEdits"
    );
    let (mut events, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
            .await
            .unwrap();
    events
        .send(Message::Text(
            json!({"type":"auth", "token":backend.token})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    let line_dir = backend.data.path().join("statusline");
    std::fs::create_dir_all(&line_dir).unwrap();
    let line = json!({
        "at":tap_code_server::storage::now(),
        "model":{"id":"live-model", "display_name":"即时模型"}, "effort":{"level":"max"},
        "context_window":{"total_input_tokens":4800, "context_window_size":200000, "used_percentage":2.4},
        "rate_limits":{"five_hour":{"used_percentage":18.5, "resets_at":1900000000, "window_minutes":300}}
    });
    let line_path = line_dir.join(format!("{id}.json"));
    std::fs::write(&line_path, line.to_string()).unwrap();
    let pushed = tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let message = events.next().await.unwrap().unwrap();
            if let Message::Text(text) = message {
                let value: Value = serde_json::from_str(&text).unwrap();
                if value["type"] == "teams"
                    && value["teams"][0]["members"][0]["cliStatus"]["model"] == "live-model"
                {
                    break value["teams"][0].clone();
                }
            }
        }
    })
    .await
    .unwrap();
    let status = &pushed["members"][0]["cliStatus"];
    assert_eq!(status["modelName"], "即时模型");
    assert_eq!(status["effort"], "max");
    assert_eq!(status["permissionMode"], "acceptEdits");
    assert_eq!(status["contextTokens"], 4800);
    assert_eq!(status["contextWindow"], 200000);
    assert_eq!(
        status["limits"],
        json!([{"kind":"five_hour", "usedPercent":18.5, "resetsAt":1900000000, "windowMinutes":300}])
    );
    let detail = backend
        .wait_status_after(team, 0, "live-model", initial["revision"].as_u64().unwrap())
        .await;
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(detail["members"][0]["cliStatus"], *status);
    assert_eq!(list["teams"][0]["members"][0]["cliStatus"], *status);
    assert!(detail["revision"].as_u64().unwrap() > initial["revision"].as_u64().unwrap());
    // 改寫相同內容不遞增修訂號；過期的 statusLine 回到紀錄裡的狀態。
    tokio::time::sleep(Duration::from_millis(1200)).await;
    let revision = backend.ok("GET", &format!("/teams/{team}"), None).await["revision"].clone();
    std::fs::write(&line_path, line.to_string()).unwrap();
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(
        backend.ok("GET", &format!("/teams/{team}"), None).await["revision"],
        revision
    );
    let mut expired = line;
    expired["at"] = json!(tap_code_server::storage::now() - 3_600_001);
    std::fs::write(&line_path, expired.to_string()).unwrap();
    let fallback = backend.wait_status(team, 0, "recorded-model").await;
    assert_eq!(fallback["members"][0]["cliStatus"]["contextTokens"], 123);
    assert!(fallback["members"][0]["cliStatus"].get("limits").is_none());
    assert!(fallback["members"][0]["cliStatus"]
        .get("contextWindow")
        .is_none());

    expired["model"]["id"] = json!("recorded-model");
    expired["context_window"]["context_window_size"] = json!(1_000_000);
    std::fs::write(&line_path, expired.to_string()).unwrap();
    let same_model = backend
        .wait_status_after(
            team,
            0,
            "recorded-model",
            fallback["revision"].as_u64().unwrap(),
        )
        .await;
    let status = &same_model["members"][0]["cliStatus"];
    assert_eq!(status["contextWindow"], 1_000_000);
    assert_eq!(status["contextTokens"], 123);
    assert_eq!(status["effort"], "high");
    assert!(status.get("limits").is_none());

    use std::io::Write as _;
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&record)
        .unwrap();
    let mut revision = same_model["revision"].as_u64().unwrap();
    for (metadata, tokens) in [
        (json!({"postTokens": 42}), json!(42)),
        (json!({}), Value::Null),
    ] {
        writeln!(
            file,
            "{}",
            json!({"type":"system", "subtype":"compact_boundary", "compactMetadata":metadata})
        )
        .unwrap();
        let compacted = backend
            .wait_status_after(team, 0, "recorded-model", revision)
            .await;
        let status = &compacted["members"][0]["cliStatus"];
        assert_eq!(status["contextTokens"], tokens);
        assert!(status.get("contextUsage").is_none());
        assert_eq!(status["contextWindow"], 1_000_000);
        revision = compacted["revision"].as_u64().unwrap();
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn member_cli_status_reads_codex_tail_and_resets_on_truncation() {
    use std::io::Write;
    let backend = Backend::with_fake_shell();
    backend.fake_cli("codex").await;
    let project = backend.project_id().await;
    let conversation = "3f2a1b4c-5d6e-4f70-8a91-b2c3d4e5f607";
    let folder = backend.commands.path().join("codex/sessions/2026/12/02");
    std::fs::create_dir_all(&folder).unwrap();
    let record = folder.join(format!("rollout-2026-12-02T00-00-00-{conversation}.jsonl"));
    let context = |model: &str| {
        json!({"type":"turn_context", "payload":{
            "model":model, "effort":"xhigh", "approval_policy":"never", "sandbox_policy":{"type":"danger-full-access"}
        }})
    };
    std::fs::write(&record, format!("{}\n{}\n{}\n",
        json!({"type":"session_meta", "payload":{"id":conversation,"cwd":backend.project.path()}}),
        context("gpt-5.1-codex-max"),
        json!({"type":"event_msg", "payload":{"type":"token_count",
            "info":{"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":100}, "model_context_window":272000},
            "rate_limits":{"primary":{"used_percent":12.5,"window_minutes":300,"resets_at":1900000000u64}}}})
    )).unwrap();
    let created = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId":project, "name":"Codex 状态组", "autoWorktree":false,
                "members":[{"displayName":"统筹", "agent":"codex", "args":["resume", conversation]}, {"displayName":"待命", "agent":"shell"}]
            })),
        )
        .await;
    let team = created["id"].as_str().unwrap();
    backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let detail = backend.wait_status(team, 0, "gpt-5.1-codex-max").await;
    let status = &detail["members"][0]["cliStatus"];
    assert_eq!(status["effort"], "xhigh");
    assert_eq!(status["permissionMode"], "full-access");
    assert_eq!(status["contextTokens"], 5000);
    assert_eq!(status["contextWindow"], 272000);
    assert_eq!(status["limits"][0]["usedPercent"], 12.5);
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&record)
        .unwrap();
    writeln!(file, "{}", context("changed-model")).unwrap();
    let changed = backend
        .wait_status_after(
            team,
            0,
            "changed-model",
            detail["revision"].as_u64().unwrap(),
        )
        .await;
    assert!(changed["revision"].as_u64().unwrap() > detail["revision"].as_u64().unwrap());
    std::fs::write(&record, format!("{}\n", context("new-model"))).unwrap();
    let reset = backend.wait_status(team, 0, "new-model").await;
    assert!(reset["members"][0]["cliStatus"].get("limits").is_none());
    assert!(reset["members"][0]["cliStatus"]
        .get("contextTokens")
        .is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn messages_follow_a_member_whose_session_ended_or_was_restored() {
    let backend = Backend::start();
    let (team, _, _) = backend.shell_team().await;
    let send = |text: &'static str| {
        let backend = &backend;
        let team = team.clone();
        async move {
            backend
                .ok(
                    "POST",
                    &format!("/teams/{team}/messages"),
                    Some(json!({ "text": text })),
                )
                .await
        }
    };

    // 第一個需求：按需啟動 Leader，訊息排進它的佇列（前面接著團隊說明，見下面的
    // `the_leader_coordinates_from_its_own_session_and_nobody_else_can`）。
    let first = send("第一条").await["targetSessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let queued = backend.queued(&first).await;
    assert_eq!(queued.len(), 1);
    assert!(queued[0].starts_with("【团队说明】"), "{queued:?}");
    assert!(
        queued[0].ends_with("以下是用户的消息：\n第一条"),
        "{queued:?}"
    );

    // 成員的會話結束（休眠、使用者結束）之後再送：恢復成新的會話，訊息送到新的會話。
    backend.end(&first).await;
    let second = send("第二条").await["targetSessionId"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(second, first);
    assert_eq!(backend.queued(&second).await, ["第二条"]);
    assert_eq!(backend.member_sessions(&team).await[0], second);

    // 使用者在成員自己的會話頁按「恢复」：團隊改指新的會話，之後的訊息送到它，不另開。
    backend.end(&second).await;
    let restored = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({
                "projectId": backend.session(&second).await["projectId"],
                "agent": "shell",
                "replaces": second,
            })),
        )
        .await;
    let third = restored["id"].as_str().unwrap().to_string();
    assert_eq!(backend.member_sessions(&team).await[0], third);
    let reply = send("第三条").await;
    assert_eq!(reply["targetSessionId"], third.as_str());
    assert_eq!(backend.queued(&third).await, ["第三条"]);

    // 時間線上的訊息記著當時送到哪個會話；事件本身跟著成員改指現在的會話（頭像照它找成員）。
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let messages: Vec<&Value> = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|event| event["kind"] == "user_msg")
        .collect();
    let targets: Vec<&str> = messages
        .iter()
        .map(|event| event["payload"]["targetSessionId"].as_str().unwrap())
        .collect();
    assert_eq!(targets, [first.as_str(), second.as_str(), third.as_str()]);
    assert!(messages
        .iter()
        .all(|event| event["sessionId"] == third.as_str()));
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelling_tasks_retracts_messages_interrupts_only_active_turns_and_allows_retry() {
    use std::fs;
    let (backend, _) = held_claude();
    let root = backend.commands.path();
    fs::write(root.join("capture-keys"), "").unwrap();
    let project = backend.project_id().await;
    let detail = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"取消测试","autoWorktree":false,"members":[{"displayName":"统筹","agent":"shell","useWorktree":false},{"displayName":"开发","agent":"claude","useWorktree":false}]}))).await;
    let team = detail["id"].as_str().unwrap();
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let start = Instant::now();
    while !root.join("keys").exists() {
        assert!(start.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    let session = backend.session(&worker).await;
    let registry = json!({"pid":pid.trim().parse::<u32>().unwrap(),"status":"busy","sessionId":session["agentSessionId"]});
    fs::write(
        root.join(format!("sessions/{}.json", pid.trim())),
        registry.to_string(),
    )
    .unwrap();
    let mut keys = 0;
    for (index, status) in ["pending", "blocked", "running", "waiting_approval"]
        .into_iter()
        .enumerate()
    {
        let title = format!("任务{index}");
        let task = backend
            .ok(
                "POST",
                &format!("/teams/{team}/tasks"),
                Some(json!({"title":title,"assigneeSessionId":worker})),
            )
            .await;
        let id = task["id"].as_str().unwrap();
        let url = format!("/teams/{team}/tasks/{id}");
        if status != "pending" {
            backend.ok("POST", &format!("/teams/{team}/report"), Some(json!({"taskId":id,"sessionId":worker,"status":status,"summary":"状态更新"}))).await;
        }
        assert_eq!(backend.queued(&worker).await.len(), 1);
        let cancelled = backend.ok("POST", &format!("{url}/cancel"), None).await;
        assert_eq!(cancelled["task"]["status"], "cancelled");
        assert!(cancelled["task"]["finishedAt"].is_u64());
        assert_eq!(
            cancelled["task"]["finishedAt"],
            cancelled["task"]["updatedAt"]
        );
        assert!(backend.queued(&worker).await.is_empty());
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        assert_eq!(detail["stats"]["totalTasks"], 0);
        assert_eq!(detail["stats"]["blockedTasks"], 0);
        assert_eq!(detail["stats"]["doneTasks"], 0);
        let event = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|event| event["taskId"] == id && event["kind"] == "task_cancelled")
            .unwrap();
        let code = task["code"].as_str().unwrap();
        assert_eq!(event["sessionId"], worker);
        assert_eq!(
            event["payload"],
            json!({"taskCode":code,"taskTitle":title,"text":format!("已取消任务 {code}，不再处理")})
        );
        if matches!(status, "running" | "waiting_approval") {
            keys += 1;
        }
        let start = Instant::now();
        loop {
            let input = fs::read(root.join("keys")).unwrap();
            if input == vec![0x1b; keys] {
                break;
            }
            assert!(start.elapsed() < Duration::from_secs(5), "{input:?}");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        if index == 3 {
            let retried = backend.ok("POST", &format!("{url}/retry"), None).await;
            assert_eq!(retried["status"], "pending");
            assert_eq!(retried.get("finishedAt"), Some(&Value::Null));
            assert_eq!(
                backend.tasks(&team).await.last().unwrap()["finishedAt"],
                Value::Null
            );
            assert_eq!(backend.queued(&worker).await.len(), 1);
            assert_eq!(
                backend.ok("GET", &format!("/teams/{team}"), None).await["stats"]["totalTasks"],
                1
            );
            backend.end(&worker).await;
            assert_eq!(backend.queued(&worker).await.len(), 1);
            backend.ok("POST", &format!("{url}/cancel"), None).await;
            assert!(backend.queued(&worker).await.is_empty());
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn only_leaders_can_report_cancellation_and_only_page_actions_notify_them() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({
        "projectId": project, "name": "取消任务", "autoWorktree": false,
        "members": [{"displayName":"统筹","agent":"claude"}, {"displayName":"成员","agent":"shell"}]
    }))).await;
    let team = created["id"].as_str().unwrap();
    let messages = format!("/teams/{team}/messages");
    let send = |text| backend.ok("POST", &messages, Some(json!({"text":text})));
    let first = send("开始").await;
    let leader = first["targetSessionId"].as_str().unwrap();
    // 先交付第一次的團隊說明；假的 Claude 仍由 shell 模擬，沒有回合狀態。
    backend.send_user_message(leader, "开始").await;
    let worker = backend
        .wake(team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    for title in ["命令取消", "页面取消"] {
        backend
            .ok(
                "POST",
                &format!("/teams/{team}/tasks"),
                Some(json!({"title":title,"assigneeSessionId":worker})),
            )
            .await;
    }
    let command =
        r#""$TAP_CODE_SERVER" team report --task T01 --status cancelled --summary 不再需要构建"#;
    let (ok, text) = backend.run(&worker, command).await;
    assert!(!ok && text.contains("只有统筹可以取消任务"), "{text}");
    let (ok, text) = backend.run(leader, command).await;
    assert!(ok, "{text}");
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let event = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| event["kind"] == "task_cancelled")
        .unwrap();
    assert_eq!(event["sessionId"], worker);
    assert_eq!(
        event["payload"]["text"],
        "已取消任务 T01，不再处理：不再需要构建"
    );
    let (ok, text) = backend
        .run(leader, r#""$TAP_CODE_SERVER" team status"#)
        .await;
    assert!(ok && text.contains("已取消"), "{text}");
    let second = detail["tasks"][1]["id"].as_str().unwrap();
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{second}/cancel"),
            None,
        )
        .await;
    tokio::time::sleep(Duration::from_secs(15)).await;
    assert!(backend.queued(leader).await.is_empty());
    assert!(backend.notice_lines(team).await.is_empty());
    send("继续").await;
    assert_eq!(backend.queued(leader).await, ["继续"]);
    // 送達後，讓佇列的接手等待逾時，才會把暫存的頁面取消另行通知。
    backend.send_user_message(leader, "继续").await;
    let started = Instant::now();
    let notices = loop {
        let notices = backend.notices(leader).await;
        if !notices.is_empty() {
            break notices;
        }
        assert!(
            started.elapsed() < Duration::from_secs(30),
            "{:?}",
            backend.queued(leader).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(notices.len(), 1, "{notices:?}");
    assert!(
        notices[0].contains("用户已取消")
            && notices[0].contains("T02")
            && !notices[0].contains("命令取消"),
        "{notices:?}"
    );
    let sent = backend.send_notice(team, leader, false).await;
    let entries = sent["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["kind"], "cancelled");
    assert_eq!(entries[0]["taskId"], second);
    assert_eq!(entries[0]["taskCode"], "T02");
    backend.end(&worker).await;
    backend.end(leader).await;
}

#[tokio::test]
async fn dispatch_failures_and_unreasonable_task_actions_are_reported() {
    let backend = Backend::start();
    let (team, _, worker) = backend.shell_team().await;

    // 派任務給成員：按需啟動。
    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "构建", "assigneeSessionId": worker })),
        )
        .await;
    let worker = task["assigneeSessionId"].as_str().unwrap().to_string();
    let task_id = task["id"].as_str().unwrap().to_string();

    // 佇列已滿：派發回錯，不留下一個標成執行中、成員卻沒收到的任務。
    for n in 1..10 {
        backend
            .ok(
                "POST",
                &format!("/teams/{team}/messages"),
                Some(json!({ "text": format!("第 {n} 条"), "targetSessionId": worker })),
            )
            .await;
    }
    let (status, error) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "测试", "assigneeSessionId": worker })),
        )
        .await;
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap()
            .contains("任务未能派发给成员"),
        "{error}"
    );
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["tasks"].as_array().unwrap().len(), 1);

    // 佇列已滿時重試仍回錯；停止待開始的任務會撤回尚未送出的那則。
    let (status, _) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/retry"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 400);
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/stop"),
            Some(json!({})),
        )
        .await;
    // 已暫停的不能再停止。
    let (status, _) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/stop"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 400);

    // 負責的成員已移出團隊：重試回錯，不送到已不在團隊的會話。
    backend
        .ok("DELETE", &format!("/teams/{team}/members/{worker}"), None)
        .await;
    let (status, error) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/retry"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"].as_str().unwrap().contains("已不在团队中"),
        "{error}"
    );

    // 成員匯報已完成：已完成的任務不能停止、重試或轉派。
    let leader_id = backend.member_sessions(&team).await[0].clone();
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({ "sessionId": leader_id, "taskId": task_id, "summary": "已完成", "status": "done" })),
        )
        .await;
    for action in ["stop", "retry", "cancel"] {
        let (status, error) = backend
            .call(
                "POST",
                &format!("/teams/{team}/tasks/{task_id}/{action}"),
                Some(json!({})),
            )
            .await;
        assert_eq!(status, 400, "{action}：{error}");
        assert!(
            error["error"].as_str().unwrap().contains("任务已完成"),
            "{error}"
        );
    }
    let (status, _) = backend
        .call(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/reassign"),
            Some(json!({ "assigneeSessionId": leader_id })),
        )
        .await;
    assert_eq!(status, 400);
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["tasks"][0]["status"], "done");
}

#[tokio::test(flavor = "multi_thread")]
async fn opening_a_long_timeline_shows_the_latest_events_first() {
    let backend = Backend::start();
    let (team, leader, _) = backend.shell_team().await;
    for n in 1..=230 {
        backend
            .ok(
                "POST",
                &format!("/teams/{team}/report"),
                Some(json!({ "sessionId": leader, "summary": format!("进度 {n}") })),
            )
            .await;
    }
    let latest = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let events = latest["events"].as_array().unwrap();
    assert_eq!(events.len(), 200);
    assert_eq!(events.last().unwrap()["payload"]["text"], "进度 230");
    assert_eq!(latest["hasOlder"], true);
    assert_eq!(latest["hasMore"], false);
    assert!(latest["revision"].as_u64().unwrap() > 0);

    // 往前翻：更早的一頁，到建立團隊的那一筆為止。
    let first = events[0]["seq"].as_i64().unwrap();
    let older = backend
        .ok("GET", &format!("/teams/{team}?beforeSeq={first}"), None)
        .await;
    let older_events = older["events"].as_array().unwrap();
    assert_eq!(older["hasOlder"], false);
    assert_eq!(older_events.len(), 31);
    assert_eq!(
        older_events.last().unwrap()["seq"].as_i64().unwrap() + 1,
        first
    );

    // 增量讀取拿滿一頁時說後面還有。
    let start = older_events[0]["seq"].as_i64().unwrap();
    let after = backend
        .ok("GET", &format!("/teams/{team}?afterSeq={start}"), None)
        .await;
    assert_eq!(after["events"].as_array().unwrap().len(), 200);
    assert_eq!(after["hasMore"], true);
}

/// 頁面表示支援精簡時只給常用的資料，已結束的任務、派工全文與角色說明各自讀取；沒有表示的舊頁面照舊拿到完整內容。
#[tokio::test(flavor = "multi_thread")]
async fn slim_pages_read_the_rest_on_demand_and_older_pages_still_get_everything() {
    use tokio_tungstenite::tungstenite::Message;
    let backend = Backend::start();
    let (team, _, worker) = backend.shell_team().await;
    let role = "负责后端接口\n第二行说明";
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team}/members/{worker}"),
            Some(json!({ "rolePrompt": role })),
        )
        .await;
    let assign = |title: &'static str| {
        let (backend, team, worker) = (&backend, team.clone(), worker.clone());
        async move {
            backend
                .ok(
                    "POST",
                    &format!("/teams/{team}/tasks"),
                    Some(json!({ "assigneeSessionId": worker, "title": title, "prompt": format!("{title}的完整要求") })),
                )
                .await
        }
    };
    let old = assign("旧任务").await;
    let old_id = old["id"].as_str().unwrap().to_string();
    let worker = old["assigneeSessionId"].as_str().unwrap().to_string();
    // 只有統籌的命令能要求中途通知；這裡直接設定，看各個接口都帶得到。
    rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3"))
        .unwrap()
        .execute(
            "UPDATE team_tasks SET notify_progress=1 WHERE id=?1",
            [&old_id],
        )
        .unwrap();
    let slim_path = format!("/teams/{team}?slim=1");
    let first = backend.ok("GET", &slim_path, None).await;
    assert_eq!(first["taskIds"], json!([old_id]));
    assert_eq!(first["tasksDelta"], false);
    assert_eq!(first["tasks"][0]["notifyProgress"], true);
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{old_id}/cancel"),
            None,
        )
        .await;

    // 帶上次的標記：剛結束的移出清單，附上對照。
    let rev = first["tasksRev"].as_str().unwrap();
    let seq = first["events"].as_array().unwrap().last().unwrap()["seq"].clone();
    let delta = backend
        .ok(
            "GET",
            &format!("{slim_path}&afterSeq={seq}&tasksRev={rev}"),
            None,
        )
        .await;
    assert_eq!(delta["tasksDelta"], true);
    assert_eq!(delta["taskIds"], json!([]));
    assert_eq!(delta["tasks"], json!([]));
    assert_eq!(delta["taskRefs"][0]["title"], "旧任务");
    assert_eq!(delta["taskRefs"][0]["status"], "cancelled");
    assert_eq!(delta["endedCounts"]["cancelled"], 1);
    let member = |detail: &Value| {
        let members = detail["members"].as_array().unwrap();
        members
            .iter()
            .find(|member| member["displayName"] == "成员")
            .cloned()
            .unwrap()
    };
    let view = member(&delta);
    assert!(view.get("rolePrompt").is_none(), "{view}");
    assert_eq!(view["rolePromptOmitted"], true);
    assert_eq!(view["rolePromptPreview"], "负责后端接口");

    // 需要時才讀：已結束的任務一頁一頁讀，單一任務與成員各自的完整內容。
    let page = backend
        .ok("GET", &format!("/teams/{team}/tasks?q=旧"), None)
        .await;
    assert_eq!(page["total"], 1);
    assert_eq!(page["tasks"][0]["id"], old_id);
    assert_eq!(page["tasks"][0]["notifyProgress"], true);
    assert_eq!(page["next"], Value::Null);
    let one = backend
        .ok("GET", &format!("/teams/{team}/tasks/{old_id}"), None)
        .await;
    assert_eq!(one["task"]["prompt"], "旧任务的完整要求");
    assert_eq!(one["task"]["notifyProgress"], true);
    let profile = backend
        .ok("GET", &format!("/teams/{team}/members/{worker}"), None)
        .await;
    assert_eq!(profile["rolePrompt"], role);
    for path in [
        format!("/teams/{team}/tasks/none"),
        format!("/teams/{team}/members/none"),
        "/teams/none/tasks".to_string(),
    ] {
        assert_eq!(backend.call("GET", &path, None).await.0, 404, "{path}");
    }

    // 舊的頁面：任務、角色說明都照舊在同一份裡。
    let full = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(full["tasks"][0]["id"], old_id);
    assert_eq!(full["tasks"][0]["notifyProgress"], true);
    assert_eq!(member(&full)["rolePrompt"], role);
    assert!(full.get("tasksRev").is_none());
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(member(&list["teams"][0])["rolePrompt"], role);
    let list = backend.ok("GET", "/teams?slim=1", None).await;
    assert_eq!(member(&list["teams"][0])["rolePromptOmitted"], true);

    // 推送的團隊摘要也照連線時的表示。
    for (slim, auth) in [
        (
            true,
            json!({ "type": "auth", "token": backend.token, "teamSlim": true }),
        ),
        (false, json!({ "type": "auth", "token": backend.token })),
    ] {
        let (mut events, _) =
            tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
                .await
                .unwrap();
        events
            .send(Message::Text(auth.to_string().into()))
            .await
            .unwrap();
        let pushed = tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                if let Message::Text(text) = events.next().await.unwrap().unwrap() {
                    let value: Value = serde_json::from_str(&text).unwrap();
                    if value["type"] == "teams" {
                        return value;
                    }
                }
            }
        })
        .await
        .unwrap();
        let view = member(&pushed["teams"][0]);
        assert_eq!(view.get("rolePrompt").is_none(), slim, "{view}");
        assert_eq!(view["rolePromptOmitted"] == true, slim, "{view}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn interrupting_a_member_and_errors_with_their_causes() {
    let backend = Backend::start();
    let (team, leader, worker) = backend.shell_team().await;
    let interrupt = |session: String| {
        let backend = &backend;
        let team = team.clone();
        async move {
            backend
                .call(
                    "POST",
                    &format!("/teams/{team}/members/{session}/interrupt"),
                    Some(json!({})),
                )
                .await
        }
    };

    // 還沒啟動的成員：不在跑，不按。
    let (status, reply) = interrupt(worker.clone()).await;
    assert_eq!((status, reply), (200, json!({ "sent": false })));
    // 不是這個團隊的成員：404。
    let (status, reply) = interrupt("s-nobody".into()).await;
    assert_eq!(status, 404, "{reply}");
    assert_eq!(reply["error"], "成员不在团队中");
    // 在跑的終端讀不出忙閒（沒觀察到在做這一輪）：不按，免得 Ctrl+C 結束它。
    let started = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "开始", "targetSessionId": leader })),
        )
        .await;
    let leader = started["targetSessionId"].as_str().unwrap().to_string();
    let (status, reply) = interrupt(leader.clone()).await;
    assert_eq!((status, reply), (200, json!({ "sent": false })));
    assert_eq!(backend.session(&leader).await["status"], "running");

    // 錯誤訊息寫出整串原因：外層的說明不蓋掉真正的原因。
    let project = backend.ok("GET", "/projects", None).await[0]["id"].clone();
    let (status, error) = backend
        .call(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "错误组",
                "members": [
                    { "displayName": "统筹", "agent": "shell" },
                    { "displayName": "成员", "agent": "no-such-cli" },
                ],
            })),
        )
        .await;
    assert_eq!(status, 400, "{error}");
    let text = error["error"].as_str().unwrap();
    let outer = "成员「成员」所选的 CLI（no-such-cli）不存在：";
    assert!(
        text.starts_with(outer) && text.len() > outer.len(),
        "{text}"
    );
}

/// 把專案目錄做成有一個提交的 git 倉庫（能建 worktree）。
fn git_repo(dir: &Path) {
    for args in [
        vec!["init", "-q"],
        vec![
            "-c",
            "user.name=测试",
            "-c",
            "user.email=test@example.com",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "初始",
        ],
    ] {
        let status = Command::new("git")
            .args(&args)
            .current_dir(dir)
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn the_leader_coordinates_from_its_own_session_and_nobody_else_can() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "文档组",
            false,
            &[("统筹", false), ("前端", false), ("测试", false)],
        )
        .await;
    let base = backend.command_base();

    // 統籌第一次收到團隊的訊息：前面接上團隊說明，成員、各自的 CLI 與照抄就能跑的命令。
    let first = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "请让成员在 README 末尾加一行说明" })),
        )
        .await;
    let leader = first["targetSessionId"].as_str().unwrap().to_string();
    let queued = backend.queued(&leader).await;
    assert_eq!(queued.len(), 1, "{queued:?}");
    let briefing = &queued[0];
    assert!(
        briefing.starts_with("【团队说明】你是团队「文档组」的统筹"),
        "{briefing}"
    );
    assert!(briefing.contains("\n- 前端（") && briefing.contains("\n- 测试（"));
    for command in ["team status", "team assign --to", "team report --summary"] {
        assert!(
            briefing.contains(&format!("{base} {command}")),
            "{command}：{briefing}"
        );
    }
    assert!(briefing.ends_with("以下是用户的消息：\n请让成员在 README 末尾加一行说明"));
    // 之後的訊息不再帶說明。
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "第二条" })),
        )
        .await;
    assert_eq!(backend.queued(&leader).await[1], "第二条");

    // 成員的環境帶著後端執行檔的絕對路徑。
    let (ok, out) = backend
        .run(&leader, r#"printf '%s' "$TAP_CODE_SERVER""#)
        .await;
    assert!(ok, "{out}");
    assert_eq!(out, SERVER);

    // 統籌照說明的命令分派：成員按需啟動、收到任務，時間線記成統籌派的。
    let assign =
        format!("{base} team assign --to 前端 --title 写说明 --prompt '在 README 末尾加一行'");
    let (ok, out) = backend.run(&leader, &assign).await;
    assert!(ok, "{out}");
    assert!(out.contains("已分派任务 T01 给「前端」：写说明"), "{out}");
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let developer = detail["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(developer, members[1]);
    assert_eq!(detail["tasks"][0]["assigneeSessionId"], developer.as_str());
    let dispatch = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| event["kind"] == "dispatch")
        .expect("没有派发卡")
        .clone();
    assert_eq!(dispatch["sessionId"], leader.as_str());
    assert_eq!(dispatch["payload"]["assignments"][0]["code"], "T01");
    assert_eq!(
        backend.queued(&developer).await,
        ["[团队任务 T01] 写说明\n\n在 README 末尾加一行"]
    );

    // 重試相同的命令（例如等不到回覆）：不重複建立，同時送兩次也一樣。
    let (ok, out) = backend.run(&leader, &assign).await;
    assert!(ok && out.contains("未重复分派"), "{out}");
    assert_eq!(backend.tasks(&team).await.len(), 1);
    let again = format!("{base} team assign --to 前端 --title 写测试");
    let (ok, out) = backend
        .run(&leader, &format!("{again} & {again}; wait"))
        .await;
    assert!(ok, "{out}");
    assert_eq!(backend.tasks(&team).await.len(), 2, "{out}");
    // 團隊沒開 worktree：`--worktree` 回錯。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 测试 --title 隔离 --worktree"),
        )
        .await;
    assert!(!ok && out.contains("团队未启用 worktree"), "{out}");

    // 成員不能分派；只能回報自己的任務；統籌驗收別人的任務。
    let (ok, out) = backend
        .run(
            &developer,
            r#""$TAP_CODE_SERVER" team assign --to 测试 --title 越权"#,
        )
        .await;
    assert!(!ok && out.contains("只有统筹可以分派任务"), "{out}");
    let tester = backend.wake(&team, &members[2]).await;
    let (ok, out) = backend
        .run(
            &tester,
            r#""$TAP_CODE_SERVER" team report --task T01 --status done --summary 抢先完成"#,
        )
        .await;
    assert!(!ok && out.contains("不是分派给你的"), "{out}");
    let (ok, out) = backend
        .run(
            &developer,
            r#""$TAP_CODE_SERVER" team report --task t01 --status done --summary 已在末尾加一行"#,
        )
        .await;
    assert!(
        !ok && out.contains("--commit")
            && out.contains("--changes")
            && out.contains("--verification")
            && out.contains("--notes"),
        "成员 --status done 仅给 --summary 应拒绝并列出固定字段：{out}"
    );
    let (ok, out) = backend
        .run(
            &developer,
            r#""$TAP_CODE_SERVER" team report --task t01 --status done --commit deadbeef1234 --changes 已在末尾加一行 --verification 已核对 --notes 无"#,
        )
        .await;
    assert!(
        !ok && out.contains("deadbeef1234"),
        "查不到的提交编号应被拒绝并写明提交：{out}"
    );
    let (ok, out) = backend
        .run(
            &developer,
            r#""$TAP_CODE_SERVER" team report --task t01 --status done --commit 无 --changes 已在末尾加一行 --verification 已人工核对 --notes 无代码提交"#,
        )
        .await;
    assert!(ok && out.contains("任务 T01"), "{out}");
    let detail_after_dev = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let t01_done_text = detail_after_dev["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["kind"] == "task_done" && e["payload"]["taskCode"] == "T01")
        .unwrap()["payload"]["text"]
        .as_str()
        .unwrap();
    assert_eq!(
        t01_done_text,
        "### 提交\n无\n\n### 改动\n已在末尾加一行\n\n### 验证\n已人工核对\n\n### 未覆盖与注意事项\n无代码提交"
    );
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team report --task T02 --status done --summary 验收通过"),
        )
        .await;
    assert!(ok, "{out}");
    let completed = backend.tasks(&team).await;
    assert!(completed
        .iter()
        .all(|task| task["finishedAt"] == task["updatedAt"] && task["finishedAt"].is_u64()));
    let statuses: Vec<String> = completed
        .iter()
        .map(|task| task["status"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(statuses, ["done", "done"]);

    // 統籌看團隊：短的文字，寫出自己、成員與最新結論。
    let (ok, out) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(ok, "{out}");
    assert!(
        out.starts_with("团队「文档组」：3 名成员，2/2 项任务已完成"),
        "{out}"
    );
    assert!(out.contains("统筹，你）"), "{out}");
    assert!(
        out.contains(
            "- T01 写说明 → 前端：已完成\n  最新结论：### 提交 无 ### 改动 已在末尾加一行 ### 验证 已人工核对 ### 未覆盖与注意事项 无代码提交"
        ),
        "{out}"
    );

    // 不在任何團隊的會話、別的團隊的統籌、會話以外的程式：都拒絕，無法查看或操作這個團隊。
    let plain = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({ "projectId": project, "agent": "shell" })),
        )
        .await["id"]
        .as_str()
        .unwrap()
        .to_string();
    let (ok, out) = backend
        .run(&plain, &format!("{base} team status --team {team}"))
        .await;
    assert!(!ok && out.contains("不是任何进行中团队的成员"), "{out}");
    let (other, other_members) = backend
        .team_of(
            &project,
            "别的组",
            false,
            &[("统筹", false), ("成员", false)],
        )
        .await;
    let other_leader = backend.wake(&other, &other_members[0]).await;
    let (ok, out) = backend
        .run(
            &other_leader,
            &format!(r#""$TAP_CODE_SERVER" team status --team {team}"#),
        )
        .await;
    assert!(!ok && out.contains("不是该团队的成员"), "{out}");
    let (ok, out) = backend
        .run(
            &other_leader,
            &format!(
                r#"TAP_CODE_TEAM_ID={team} "$TAP_CODE_SERVER" team assign --to 前端 --title 越权"#
            ),
        )
        .await;
    assert!(!ok && out.contains("不是该团队的成员"), "{out}");
    let outside = Command::new(SERVER)
        .args(["--data-dir", backend.data.path().to_str().unwrap()])
        .args([
            "team", "assign", "--team", &team, "--to", "前端", "--title", "越权",
        ])
        .env_remove("TAP_CODE_SESSION")
        .output()
        .unwrap();
    assert!(!outside.status.success());
    let error = String::from_utf8_lossy(&outside.stderr);
    assert!(error.contains("无法确认调用方"), "{error}");
    assert_eq!(backend.tasks(&team).await.len(), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn assigning_with_worktree_starts_the_member_on_its_own_branch() {
    let backend = Backend::with_fake_shell();
    git_repo(backend.project.path());
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "隔离组",
            true,
            &[("统筹", false), ("前端", false), ("后端", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    // 「后端」已在專案目錄裡啟動。
    let started = backend.wake(&team, &members[2]).await;
    assert!(backend.session(&started).await["worktree"].is_null());

    // 還沒啟動的成員：照 `--worktree` 在自己的 worktree 裡啟動。
    let (ok, out) = backend
        .run(
            &leader,
            r#""$TAP_CODE_SERVER" team assign --to 前端 --title 隔离改动 --worktree"#,
        )
        .await;
    assert!(ok && out.contains("（分支 "), "{out}");
    let tasks = backend.tasks(&team).await;
    let frontend = tasks[0]["assigneeSessionId"].as_str().unwrap().to_string();
    let worktree = backend.session(&frontend).await["worktree"].clone();
    assert!(worktree["branch"].is_string(), "{worktree}");
    assert_eq!(tasks[0]["worktreeBranch"], worktree["branch"]);

    // 已在專案目錄裡啟動的成員無法改用：回錯，不建任務。
    let (ok, out) = backend
        .run(
            &leader,
            r#""$TAP_CODE_SERVER" team assign --to 后端 --title 隔离改动 --worktree"#,
        )
        .await;
    assert!(!ok && out.contains("已在项目目录中启动"), "{out}");
    assert_eq!(backend.tasks(&team).await.len(), 1);
}

// ---------------------------------------------------------------------------------------------------------------------
// 歸檔與合併的安全檢查

/// 在 `dir` 跑 git（帶測試的作者），失敗時讓測試失敗；傳回標準輸出。
fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .envs(GIT_AUTHOR)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// 分支還在不在。
fn branch_exists(dir: &Path, branch: &str) -> bool {
    Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "show-ref",
            "--verify",
            "--quiet",
            &format!("refs/heads/{branch}"),
        ])
        .status()
        .unwrap()
        .success()
}

impl Backend {
    /// 會話的 worktree：清單裡的（執行中的照記憶體裡那一份）與資料庫裡存的。
    async fn worktrees(&self, id: &str) -> (Value, Value) {
        let listed = self.session(id).await["worktree"].clone();
        let stored = self.ok("GET", &format!("/sessions/{id}"), None).await["worktree"].clone();
        (listed, stored)
    }

    async fn archive(&self, team: &str, terminate: bool) -> Value {
        self.ok(
            "PATCH",
            &format!("/teams/{team}"),
            Some(json!({
                "archived": true,
                "terminateSessions": terminate,
                "cleanupMergedWorktrees": true,
            })),
        )
        .await["archive"]
            .clone()
    }

    async fn merge(&self, team: &str, body: Value) -> Vec<Value> {
        self.ok("POST", &format!("/teams/{team}/merge"), Some(body))
            .await["results"]
            .as_array()
            .unwrap()
            .clone()
    }
}

/// 歸檔結果裡某一類的成員名稱。
fn names(report: &Value, key: &str) -> Vec<String> {
    report[key]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| {
            item.as_str()
                .map(String::from)
                .unwrap_or_else(|| item["displayName"].as_str().unwrap().to_string())
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn archiving_skips_running_members_and_marks_the_cleanup_everywhere() {
    let backend = Backend::start();
    git_repo(backend.project.path());
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "归档组",
            true,
            &[("统筹", false), ("前端", true), ("后端", true)],
        )
        .await;
    let frontend = backend.wake(&team, &members[1]).await;
    let first = backend.wake(&team, &members[2]).await;
    let front_tree = backend.session(&frontend).await["worktree"].clone();
    let back_tree = backend.session(&first).await["worktree"].clone();
    let back_path = back_tree["path"].as_str().unwrap().to_string();
    let back_branch = back_tree["branch"].as_str().unwrap().to_string();

    // 「后端」結束後在自己的會話頁按「恢复」再結束：兩筆會話紀錄用同一個 worktree。
    backend.end(&first).await;
    let restored = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({ "projectId": project, "agent": "shell", "replaces": first })),
        )
        .await;
    let second = restored["id"].as_str().unwrap().to_string();
    assert_eq!(restored["worktree"]["path"], back_path.as_str());
    backend.end(&second).await;

    // 只歸檔、不結束會話：「前端」還在跑，它的 worktree 不刪；「后端」已結束、已合併（沒有改動），刪掉。
    let report = backend.archive(&team, false).await;
    assert_eq!(names(&report, "terminated"), Vec::<String>::new());
    assert_eq!(names(&report, "cleaned"), ["后端"]);
    assert_eq!(names(&report, "skipped"), ["前端"]);
    assert_eq!(report["skipped"][0]["reason"], "running");
    assert!(Path::new(front_tree["path"].as_str().unwrap()).exists());
    assert!(!Path::new(&back_path).exists());
    assert!(!branch_exists(backend.project.path(), &back_branch));
    assert_eq!(backend.session(&frontend).await["status"], "running");

    // 兩筆會話紀錄（恢復前的舊會話也是）在清單與資料庫裡都記下刪除的時間。
    for id in [&first, &second] {
        let (listed, stored) = backend.worktrees(id).await;
        assert!(listed["removedAt"].is_u64(), "{id} {listed}");
        assert!(stored["removedAt"].is_u64(), "{id} {stored}");
    }
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let text = detail["events"].as_array().unwrap().last().unwrap()["payload"]["text"]
        .as_str()
        .unwrap()
        .to_string();
    assert!(
        text.contains("已删除 1 个已合并的 worktree") && text.contains("「前端」的 CLI 仍在运行"),
        "{text}"
    );

    // 結束全部會話再歸檔：等程序真的結束才清理；有沒提交改動的保留。結束之後存的資料不把刪除的時間蓋掉。
    let (team, members) = backend
        .team_of(
            &project,
            "结束组",
            true,
            &[("统筹", false), ("文档", true), ("测试", true)],
        )
        .await;
    let docs = backend.wake(&team, &members[1]).await;
    let tests = backend.wake(&team, &members[2]).await;
    let path_of = |value: Value| value["worktree"]["path"].as_str().unwrap().to_string();
    let docs_path = path_of(backend.session(&docs).await);
    let tests_path = path_of(backend.session(&tests).await);
    std::fs::write(Path::new(&tests_path).join("wip.txt"), "做到一半\n").unwrap();
    let report = backend.archive(&team, true).await;
    let mut ended = names(&report, "terminated");
    ended.sort();
    let mut expected = vec!["文档".to_string(), "测试".to_string()];
    expected.sort();
    assert_eq!(ended, expected);
    assert_eq!(names(&report, "cleaned"), ["文档"]);
    assert_eq!(names(&report, "skipped"), ["测试"]);
    assert_eq!(report["skipped"][0]["reason"], "dirty");
    assert!(!Path::new(&docs_path).exists());
    assert!(Path::new(&tests_path).join("wip.txt").exists());
    tokio::time::sleep(Duration::from_millis(500)).await;
    let (listed, stored) = backend.worktrees(&docs).await;
    assert!(listed["removedAt"].is_u64(), "{listed}");
    assert!(stored["removedAt"].is_u64(), "{stored}");
    assert_ne!(backend.session(&docs).await["status"], "running");
}

#[tokio::test(flavor = "multi_thread")]
async fn merging_commits_nothing_by_default_and_leaves_nothing_half_done() {
    let backend = Backend::start();
    let root = backend.project.path().to_path_buf();
    git_repo(&root);
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "合并组",
            true,
            &[("统筹", false), ("前端", true), ("后端", true)],
        )
        .await;
    let front = backend.wake(&team, &members[1]).await;
    let back = backend.wake(&team, &members[2]).await;
    let dir_of = |value: Value| PathBuf::from(value["worktree"]["path"].as_str().unwrap());
    let front_dir = dir_of(backend.session(&front).await);
    let back_dir = dir_of(backend.session(&back).await);

    // 「前端」提交了一個檔案，另有一個沒提交的：預設只合併提交了的，沒提交的留在 worktree 裡、不替它提交。
    std::fs::write(front_dir.join("x.txt"), "前端\n").unwrap();
    git(&front_dir, &["add", "x.txt"]);
    git(&front_dir, &["commit", "-q", "-m", "前端的提交"]);
    std::fs::write(front_dir.join("wip.txt"), "做到一半\n").unwrap();
    let changes = backend
        .ok("GET", &format!("/teams/{team}/changes"), None)
        .await;
    let front_change = changes["branches"]
        .as_array()
        .unwrap()
        .iter()
        .find(|branch| branch["sessionId"] == front.as_str())
        .unwrap()
        .clone();
    assert_eq!(front_change["dirtyCount"], 1);
    assert_eq!(front_change["working"], false);
    let results = backend.merge(&team, json!({ "sessionIds": [front] })).await;
    assert_eq!(results.len(), 1);
    assert_eq!(results[0]["ok"], true, "{results:?}");
    assert_eq!(results[0]["uncommitted"], 1);
    assert!(results[0].get("autoCommitted").is_none());
    assert_eq!(
        std::fs::read_to_string(root.join("x.txt")).unwrap(),
        "前端\n"
    );
    assert!(!root.join("wip.txt").exists());
    assert_eq!(
        git(&front_dir, &["log", "-1", "--format=%s"]).trim(),
        "前端的提交"
    );
    assert!(git(&front_dir, &["status", "--porcelain"]).contains("?? wip.txt"));

    // 「后端」只有沒提交的改動，其中 x.txt 跟已合併的「前端」衝突。預設不合併、說明原因。
    std::fs::write(back_dir.join("x.txt"), "后端\n").unwrap();
    std::fs::write(back_dir.join("y.txt"), "后端\n").unwrap();
    let back_head = git(&back_dir, &["rev-parse", "HEAD"]);
    let back_status = git(&back_dir, &["status", "--porcelain"]);
    let main_head = git(&root, &["rev-parse", "HEAD"]);
    let results = backend.merge(&team, json!({ "sessionIds": [back] })).await;
    assert_eq!(results[0]["ok"], false);
    assert!(
        results[0]["error"].as_str().unwrap().contains("未提交"),
        "{results:?}"
    );
    assert_eq!(git(&back_dir, &["rev-parse", "HEAD"]), back_head);

    // 選了「先提交」：提交後合併有衝突，主工作目錄還原，替你做的提交也撤銷，改動照舊沒提交。
    let results = backend
        .merge(&team, json!({ "sessionIds": [back], "commitDirty": true }))
        .await;
    assert_eq!(results[0]["ok"], false);
    let error = results[0]["error"].as_str().unwrap();
    assert!(
        error.contains("冲突") && error.contains("已撤销合并前的自动提交"),
        "{error}"
    );
    assert_eq!(git(&back_dir, &["rev-parse", "HEAD"]), back_head);
    assert_eq!(git(&back_dir, &["status", "--porcelain"]), back_status);
    assert_eq!(git(&root, &["rev-parse", "HEAD"]), main_head);
    assert_eq!(git(&root, &["status", "--porcelain"]), "");
    assert!(!root.join(".git").join("MERGE_HEAD").exists());

    // 拿掉衝突的檔案再合併：替你提交、合併進去。
    std::fs::remove_file(back_dir.join("x.txt")).unwrap();
    let results = backend
        .merge(&team, json!({ "sessionIds": [back], "commitDirty": true }))
        .await;
    assert_eq!(results[0]["ok"], true, "{results:?}");
    assert_eq!(results[0]["autoCommitted"], true);
    assert_eq!(
        std::fs::read_to_string(root.join("y.txt")).unwrap(),
        "后端\n"
    );

    // 合併後不刪 worktree（成員還可以接著用）；「未合并分支数」：「前端」還有沒提交的，算一個。
    assert!(front_dir.exists() && back_dir.exists());
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(
        detail["stats"]["unmergedBranches"], 1,
        "{}",
        detail["stats"]
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn deleting_a_member_session_or_the_project_leaves_no_broken_team() {
    let backend = Backend::start();
    git_repo(backend.project.path());
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(&project, "删除组", true, &[("统筹", false), ("前端", true)])
        .await;
    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "改首页", "assigneeSessionId": members[1] })),
        )
        .await;
    let first = task["assigneeSessionId"].as_str().unwrap().to_string();
    let old_branch = backend.session(&first).await["worktree"]["branch"]
        .as_str()
        .unwrap()
        .to_string();

    // 刪掉成員的會話：成員改回待啟動，任務標成已暫停（可以重試、轉派）。
    backend
        .ok("DELETE", &format!("/sessions/{first}"), None)
        .await;
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let member = detail["members"][1].clone();
    let pending = member["sessionId"].as_str().unwrap().to_string();
    assert!(pending.starts_with("pending:"), "{member}");
    assert_eq!(member["liveState"], "standby");
    assert_eq!(detail["tasks"][0]["status"], "blocked");
    assert_eq!(detail["tasks"][0]["assigneeSessionId"], pending.as_str());

    // 再啟動：舊的 worktree 與分支還在，改用下一個名稱，不撞名。
    let next = backend.wake(&team, &pending).await;
    let new_branch = backend.session(&next).await["worktree"]["branch"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(new_branch, old_branch);
    assert!(branch_exists(backend.project.path(), &old_branch));
    let retried = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{}/retry", task["id"].as_str().unwrap()),
            Some(json!({})),
        )
        .await;
    assert_eq!(retried["status"], "pending");

    // 移除專案：它的團隊一起刪掉，不再出現在清單裡。
    backend
        .ok("DELETE", &format!("/projects/{project}"), None)
        .await;
    let list = backend.ok("GET", "/teams", None).await;
    assert!(list["teams"].as_array().unwrap().is_empty(), "{list}");
    let (status, _) = backend.call("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(status, 404);
}

#[tokio::test(flavor = "multi_thread")]
async fn member_names_stay_distinct_and_their_worktrees_never_collide() {
    let backend = Backend::start();
    git_repo(backend.project.path());
    let project = backend.project_id().await;

    // 重名（不分大小寫、去掉頭尾空白）：建立時拒絕。
    let (status, error) = backend
        .call(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "重名组",
                "members": [
                    { "displayName": "统筹", "agent": "shell" },
                    { "displayName": "Dev", "agent": "shell" },
                    { "displayName": " dev ", "agent": "shell" },
                ],
            })),
        )
        .await;
    assert_eq!(status, 400);
    assert!(error["error"].as_str().unwrap().contains("重复"), "{error}");

    // slug 相同的兩個名稱（`Dev 1` 與 `Dev-1`）：各自的 worktree，都啟動得了。
    let (team, members) = backend
        .team_of(
            &project,
            "相似组",
            true,
            &[("统筹", false), ("Dev 1", true), ("Dev-1", true)],
        )
        .await;
    let one = backend.wake(&team, &members[1]).await;
    let other = backend.wake(&team, &members[2]).await;
    let branch_of = |value: Value| value["worktree"]["branch"].as_str().unwrap().to_string();
    let first_branch = branch_of(backend.session(&one).await);
    assert_ne!(first_branch, branch_of(backend.session(&other).await));

    // 加入同名的成員：拒絕。移除後用同名重新加入：拿新的序號，啟動得了。
    let (status, error) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({ "displayName": "DEV 1", "agent": "shell" })),
        )
        .await;
    assert_eq!(status, 400);
    assert!(error["error"].as_str().unwrap().contains("已有"), "{error}");
    backend
        .ok("DELETE", &format!("/teams/{team}/members/{one}"), None)
        .await;
    let summary = backend
        .ok(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({ "displayName": "Dev 1", "agent": "shell" })),
        )
        .await;
    let rejoined = summary["members"]
        .as_array()
        .unwrap()
        .iter()
        .find(|member| member["displayName"] == "Dev 1")
        .unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let again = backend.wake(&team, &rejoined).await;
    assert_ne!(branch_of(backend.session(&again).await), first_branch);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_session_is_upgraded_to_a_team_only_once_with_a_fitting_name() {
    let backend = Backend::start();
    let project = backend.project_id().await;
    let long_title = "整理".repeat(40);
    let leader = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({ "projectId": project, "agent": "shell", "title": long_title })),
        )
        .await["id"]
        .as_str()
        .unwrap()
        .to_string();

    // 還沒派出子會話：不能升級。
    let (status, error) = backend
        .call(
            "POST",
            &format!("/teams/from-session/{leader}"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 400);
    assert!(
        error["error"].as_str().unwrap().contains("尚未派出子会话"),
        "{error}"
    );

    // 派出兩個標題相同的子會話：升級成團隊，名稱截短，成員名稱不重複。
    for _ in 0..2 {
        backend
            .ok(
                "POST",
                "/sessions",
                Some(json!({
                    "projectId": project,
                    "agent": "shell",
                    "title": "修复登录",
                    "origin": leader,
                })),
            )
            .await;
    }
    let detail = backend
        .ok(
            "POST",
            &format!("/teams/from-session/{leader}"),
            Some(json!({})),
        )
        .await;
    let name = detail["name"].as_str().unwrap();
    assert_eq!(name.chars().count(), 60, "{name}");
    assert!(name.ends_with('…'), "{name}");
    let members: Vec<&str> = detail["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|member| member["displayName"].as_str().unwrap())
        .collect();
    assert_eq!(members, ["统筹", "修复登录", "修复登录 2"]);

    // 再升級一次：已屬於團隊，拒絕，不建第二個。
    let (status, error) = backend
        .call(
            "POST",
            &format!("/teams/from-session/{leader}"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 400);
    assert!(
        error["error"].as_str().unwrap().contains("已属于团队"),
        "{error}"
    );
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(list["teams"].as_array().unwrap().len(), 1);
}

// ---------------------------------------------------------------------------------------------------------------------
// 成員完成回合後自動通知統籌

impl Backend {
    /// 統籌佇列裡的團隊通知。
    async fn notices(&self, leader: &str) -> Vec<String> {
        self.queued(leader)
            .await
            .into_iter()
            .filter(|text| text.starts_with("【团队通知】"))
            .collect()
    }

    /// 假 CLI 不回報忙閒，主動把指定的使用者訊息交給它。
    async fn send_user_message(&self, leader: &str, suffix: &str) {
        let session = self.session(leader).await;
        let item = session["queue"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| {
                item["text"]
                    .as_str()
                    .is_some_and(|text| text.ends_with(suffix))
            })
            .unwrap();
        assert!(item.get("teamNotice").is_none(), "{item}");
        let id = item["id"].as_str().unwrap();
        self.ok("POST", &format!("/sessions/{leader}/queue/{id}/send"), None)
            .await;
    }

    async fn send_notice(&self, team: &str, leader: &str, with_message: bool) -> Value {
        let started = Instant::now();
        let queue_id = loop {
            let session = self.session(leader).await;
            if let Some(item) = session["queue"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|item| {
                    item["text"].as_str().is_some_and(|text| {
                        text.lines().any(|line| line.starts_with("【团队通知】"))
                            && text.contains("以下是用户的消息：") == with_message
                    })
                })
            {
                break item["id"].as_str().unwrap().to_string();
            }
            assert!(started.elapsed() < Duration::from_secs(30), "{session}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        let detail = self.ok("GET", &format!("/teams/{team}"), None).await;
        let seq = detail["lastSeq"].as_i64().unwrap();
        assert!(!detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|event| event["payload"]["queueId"] == queue_id));
        let before = tap_code_server::storage::now();
        self.ok(
            "POST",
            &format!("/sessions/{leader}/queue/{queue_id}/send"),
            None,
        )
        .await;
        let after = tap_code_server::storage::now();
        let detail = self
            .ok("GET", &format!("/teams/{team}?afterSeq={seq}"), None)
            .await;
        let event = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|event| event["payload"]["queueId"] == queue_id)
            .unwrap();
        assert_eq!(event["kind"], "system");
        assert_eq!(event["sessionId"], leader);
        assert_eq!(event["payload"]["notice"], true);
        assert_eq!(event["payload"]["withMessage"], with_message);
        assert!((before..=after).contains(&event["payload"]["deliveredAt"].as_u64().unwrap()));
        event["payload"].clone()
    }

    /// 時間線上跟通知有關的那幾句（帶 `notice`）。
    async fn notice_lines(&self, team: &str) -> Vec<String> {
        self.ok("GET", &format!("/teams/{team}"), None).await["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["payload"]["notice"] == true)
            .map(|event| event["payload"]["text"].as_str().unwrap().to_string())
            .collect()
    }

    /// 等到時間線上出現以它開頭的一句（最多 30 秒）。
    async fn wait_notice_line(&self, team: &str, starts: &str) -> String {
        let start = Instant::now();
        loop {
            if let Some(line) = self
                .notice_lines(team)
                .await
                .into_iter()
                .find(|line| line.starts_with(starts))
            {
                return line;
            }
            assert!(
                start.elapsed() < Duration::from_secs(30),
                "时间线上没有「{starts}」：{:?}",
                self.notice_lines(team).await
            );
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn member_progress_reaches_the_leader_as_one_notice_unless_turned_off() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let detail = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId":project, "name":"通知组", "autoWorktree":false,
                "members":[{"displayName":"统筹","agent":"claude"},
                    {"displayName":"前端","agent":"shell"},{"displayName":"测试","agent":"shell"}]
            })),
        )
        .await;
    let team = detail["id"].as_str().unwrap().to_string();
    // 預設打開，存在團隊資料裡。
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["notifyLeader"], true);
    let first = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "开始" })),
        )
        .await;
    let leader = first["targetSessionId"].as_str().unwrap().to_string();
    backend.send_user_message(&leader, "开始").await;
    let base = backend.command_base();
    for (to, title) in [("前端", "写说明"), ("测试", "写测试")] {
        let (ok, out) = backend
            .run(
                &leader,
                &format!("{base} team assign --to {to} --title {title}"),
            )
            .await;
        assert!(ok, "{out}");
    }
    let sessions = backend.member_sessions(&team).await;
    let (developer, tester) = (sessions[1].clone(), sessions[2].clone());
    let report = |task: &str, text: &str| {
        format!(r#""$TAP_CODE_SERVER" team report --task {task} --status blocked --summary {text}"#)
    };

    // 兩位成員差不多同時回報受阻：合成一則送進統籌的佇列，時間線寫一句。
    let (first, second) = (
        report("T01", "'缺少依赖\n\n- 已检查配置'"),
        report("T02", "没有测试数据"),
    );
    let (a, b) = tokio::join!(
        backend.run(&developer, &first),
        backend.run(&tester, &second),
    );
    assert!(a.0 && b.0, "{a:?} {b:?}");
    let started = Instant::now();
    while backend.notices(&leader).await.is_empty() {
        assert!(started.elapsed() < Duration::from_secs(30));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let notices = backend.notices(&leader).await;
    let sent = backend.send_notice(&team, &leader, false).await;
    assert_eq!(sent["markdown"], true);
    assert_eq!(
        sent["entries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["taskCode"] == "T01")
            .unwrap()["detail"],
        "缺少依赖\n\n- 已检查配置"
    );
    let line = sent["text"].as_str().unwrap();
    assert!(
        line.starts_with("已通知统筹 2 条成员进展：")
            && line.contains("「前端」T01")
            && line.contains("「测试」T02"),
        "{line}"
    );
    assert_eq!(notices.len(), 1, "{notices:?}");
    let notice = &notices[0];
    assert!(
        notice.starts_with("【团队通知】成员有新的进展（自动发送，不是用户的消息）："),
        "{notice}"
    );
    for part in [
        "「前端」报告任务 T01「写说明」受阻：\n\n   缺少依赖\n\n   - 已检查配置",
        "「测试」报告任务 T02「写测试」受阻：\n\n   没有测试数据",
        "- 已暂停的任务可用 team assign 分派给其他成员。",
    ] {
        assert!(notice.contains(part), "{part}\n{notice}");
    }
    assert!(notice.contains(&format!("- 查看全部成员与任务：{base} team status")));

    // 關掉「成员完成后通知统筹」：不再送。
    let patched = backend
        .ok(
            "PATCH",
            &format!("/teams/{team}"),
            Some(json!({ "notifyLeader": false })),
        )
        .await;
    assert_eq!(patched["notifyLeader"], false);
    let (ok, out) = backend
        .run(&developer, &report("T01", "仍然缺少依赖"))
        .await;
    assert!(ok, "{out}");
    // 超過 8 秒接手等待與 5 秒通知合併，避免因檢查太早而通過。
    tokio::time::sleep(Duration::from_secs(15)).await;
    assert!(backend.notices(&leader).await.is_empty());
    assert_eq!(backend.notice_lines(&team).await.len(), 1);

    // 打開，你結束了統籌：不替你啟動，時間線寫明已暫存。
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team}"),
            Some(json!({ "notifyLeader": true })),
        )
        .await;
    backend.end(&leader).await;
    let (ok, out) = backend.run(&tester, &report("T02", "数据库连不上")).await;
    assert!(ok, "{out}");
    backend
        .wait_notice_line(&team, "统筹未在运行，成员的进展已暂存")
        .await;
    assert_eq!(backend.member_sessions(&team).await[0], leader);
    assert_ne!(backend.session(&leader).await["status"], "running");

    // 你給統籌發消息：恢復它，先送使用者訊息，進展另外送。
    let sent = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "继续" })),
        )
        .await;
    let resumed = sent["targetSessionId"].as_str().unwrap().to_string();
    assert_ne!(resumed, leader);
    let queued = backend.queued(&resumed).await;
    let question = queued
        .iter()
        .find(|text| text.ends_with("继续"))
        .unwrap_or_else(|| panic!("{queued:?}"));
    assert!(
        !question.contains("团队通知") && !question.contains("数据库连不上"),
        "{question}"
    );
    assert!(backend.notices(&resumed).await.is_empty());
    backend.send_user_message(&resumed, "继续").await;
    let sent = backend.send_notice(&team, &resumed, false).await;
    assert_eq!(sent["text"], "已通知统筹：「测试」报告 T02 受阻");
}

#[tokio::test]
async fn queue_source_restores_a_legacy_user_briefing_before_its_body() {
    let (mut backend, mut command) = held_claude();
    let project = backend.project_id().await;
    let session = backend
        .ok(
            "POST",
            "/sessions",
            Some(json!({"projectId":project,"agent":"claude"})),
        )
        .await;
    let id = session["id"].as_str().unwrap();
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    let raw = json!([
        {"id":"explanation","text":"【Tap-Code 团队说明】旧团队说明","at":1,"state":"pending"},
        {"id":"body","text":"输入正文","at":1,"state":"pending"},
        {"id":"combined","text":"【Tap-Code 角色说明】旧角色说明\n以下是本次的消息：\n用户的下一则","at":2,"state":"pending"},
        {"id":"verify","text":"【Tap-Code 验证结果】通过","at":3,"state":"pending"}
    ]);
    db.execute(
        "INSERT INTO session_queues VALUES (?1,?2)",
        rusqlite::params![id, raw.to_string()],
    )
    .unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let snapshot = backend.session(id).await;
    let items = snapshot["queue"].as_array().unwrap();
    let source = items
        .iter()
        .map(|item| {
            (
                item["id"].as_str().unwrap(),
                item["source"].as_str().unwrap(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        source,
        [
            ("explanation", "user"),
            ("body", "user"),
            ("combined", "user"),
            ("verify", "team")
        ]
    );
    let saved: String = db
        .query_row("SELECT data FROM session_queues WHERE id=?1", [id], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&saved).unwrap(),
        snapshot["queue"]
    );
    backend.end(id).await;
}

#[tokio::test]
async fn queue_source_distinguishes_team_dispatches_and_rejects_edits() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let team=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"队列来源","autoWorktree":false,"notifyLeader":false,
        "members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"agy"}]}))).await;
    assert_eq!(
        backend.ok("GET", "/info", None).await["capabilities"]["queueSource"],
        true
    );
    let team_id = team["id"].as_str().unwrap();
    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team_id}/tasks"),
            Some(json!({"assigneeSessionId":team["members"][1]["sessionId"],"title":"自动派发"})),
        )
        .await;
    let worker = task["assigneeSessionId"].as_str().unwrap();
    let path = format!("/sessions/{worker}/queue");
    let user = backend
        .ok("POST", &path, Some(json!({"text":"用户输入"})))
        .await;
    assert_eq!(user["source"], "user");
    assert!(user.get("teamKind").is_none());
    let view = backend.session(worker).await;
    let items = view["queue"].as_array().unwrap();
    let automatic = &items[0];
    assert_eq!(automatic["source"], "team");
    assert_eq!(automatic["teamKind"], "task");
    let auto_id = automatic["id"].as_str().unwrap();
    let (status, res) = backend
        .call(
            "PUT",
            &format!("{path}/{auto_id}"),
            Some(json!({"text":"改写任务"})),
        )
        .await;
    assert_eq!(status, 409, "{res}");
    assert_eq!(res["code"], "team_message_readonly");
    assert_eq!(res["error"], "团队自动发送的消息不能修改");
    assert_eq!(backend.session(worker).await["queue"][0], *automatic);
    let user_id = user["id"].as_str().unwrap();
    backend
        .ok(
            "PUT",
            &format!("{path}/{user_id}"),
            Some(json!({"text":"更新用户输入"})),
        )
        .await;
    backend.end(worker).await;
}

#[tokio::test]
async fn queue_source_keeps_a_dispatched_group_together_after_the_first_write() {
    use std::os::unix::fs::PermissionsExt;
    let backend = Backend::launch_with_isolated_home(false, true);
    let executable = backend.commands.path().join("fake-agy");
    // 真實 CLI 會持續讀取 PTY；長說明不能留在不消耗輸入的測試殼層裡。
    std::fs::write(
        &executable,
        r#"#!/bin/sh
if [ "$1" = --version ]; then echo '1.5.17'; exit 0; fi
stty -icanon -echo
exec cat >/dev/null
"#,
    )
    .unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
    backend
        .ok("PUT", "/agents/agy", Some(json!({"executable":executable})))
        .await;
    let project = backend.project_id().await;
    let team=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"分段派发","autoWorktree":false,"notifyLeader":false,
        "members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"agy","rolePrompt":"甲".repeat(3900)}]}))).await;
    let team_id = team["id"].as_str().unwrap();
    let task=backend.ok("POST",&format!("/teams/{team_id}/tasks"),Some(json!({"assigneeSessionId":team["members"][1]["sessionId"],"title":"派发正文","prompt":"乙".repeat(4500)}))).await;
    let worker = task["assigneeSessionId"].as_str().unwrap();
    let path = format!("/sessions/{worker}/queue");
    let view = backend.session(worker).await;
    let parts = view["queue"].as_array().unwrap();
    assert_eq!(parts.len(), 2, "{parts:?}");
    assert!(parts[0]["group"].is_string());
    assert_eq!(parts[0]["group"], parts[1]["group"]);
    let first = parts[0]["id"].as_str().unwrap();
    let second = parts[1]["id"].as_str().unwrap();
    let dir = backend.data.path().join("statusline");
    std::fs::create_dir_all(&dir).unwrap();
    let conversation = uuid::Uuid::new_v4().to_string();
    let set_state = |state| {
        let file = dir.join(format!("{worker}.json"));
        let tmp = file.with_extension("tmp");
        std::fs::write(&tmp,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":state}).to_string()).unwrap();
        std::fs::rename(tmp, file).unwrap();
    };
    set_state("working");
    backend
        .ok("POST", &format!("{path}/{first}/send"), None)
        .await;
    let user = backend
        .ok("POST", &path, Some(json!({"text":"此时才发出的用户追问"})))
        .await;
    set_state("idle");
    let start = Instant::now();
    loop {
        let snapshot = backend.session(worker).await;
        let items = snapshot["queue"].as_array().unwrap();
        assert!(
            items
                .iter()
                .any(|item| item["id"] == user["id"] && item["state"] == "pending"),
            "用户追问不应先于任务正文：{items:?}"
        );
        if !items.iter().any(|item| item["id"] == second) {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "分段任务未继续发送：{items:?}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(backend.tasks(team_id).await[0]["status"], "running");
    let start = Instant::now();
    while !backend.queued(worker).await.is_empty() {
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "同组送完后用户追问未发出"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(worker).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn tasks_remain_pending_until_their_queue_message_is_sent() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({"projectId":project, "name":"送达组", "autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"claude"},{"displayName":"成员","agent":"claude"}]}))).await;
    let team = created["id"].as_str().unwrap().to_string();
    let leader = created["members"][0]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let worker = created["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let first = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"title":"第一项", "assigneeSessionId":worker})),
        )
        .await;
    let worker = first["assigneeSessionId"].as_str().unwrap();
    assert_eq!(first["status"], "pending");
    assert_eq!(first.get("deliveredAt"), Some(&Value::Null));
    assert_eq!(first.get("finishedAt"), Some(&Value::Null));
    let first_queue = backend.session(worker).await["queue"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    backend
        .ok(
            "POST",
            &format!("/sessions/{worker}/queue/{first_queue}/send"),
            None,
        )
        .await;
    let delivered = &backend.tasks(&team).await[0];
    assert_eq!(delivered["status"], "running");
    assert!(delivered["deliveredAt"].as_u64().unwrap() >= first["createdAt"].as_u64().unwrap());
    assert!(delivered["finishedAt"].is_null());
    let second = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"title":"第二项", "assigneeSessionId":worker})),
        )
        .await;
    assert_eq!(second["status"], "pending");
    let result = backend
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({"sessionId":worker,"summary":"第一项的结论"})),
        )
        .await;
    assert_eq!(result["taskId"], first["id"]);
    let second_queue = backend.session(worker).await["queue"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    backend
        .ok(
            "POST",
            &format!("/sessions/{worker}/queue/{second_queue}/send"),
            None,
        )
        .await;
    let result = backend
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({"sessionId":worker,"summary":"第二项的结论"})),
        )
        .await;
    assert_eq!(result["taskId"], second["id"]);
    assert_eq!(backend.tasks(&team).await[1]["status"], "running");
    let task_id = second["id"].as_str().unwrap();
    backend
        .ok("POST", &format!("/teams/{team}/tasks/{task_id}/stop"), None)
        .await;
    let retried = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/retry"),
            None,
        )
        .await;
    assert_eq!(retried["status"], "pending");
    assert!(retried["deliveredAt"].is_null());
    assert!(retried["finishedAt"].is_null());
    assert_eq!(backend.queued(worker).await.len(), 1);
    let reassigned = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks/{task_id}/reassign"),
            Some(json!({"assigneeSessionId":leader})),
        )
        .await;
    assert_eq!(reassigned["status"], "pending");
    assert!(reassigned["deliveredAt"].is_null());
    assert!(reassigned["finishedAt"].is_null());
    assert!(backend.queued(worker).await.is_empty());
    let leader = reassigned["assigneeSessionId"].as_str().unwrap();
    let queue = backend.session(leader).await["queue"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    backend
        .ok(
            "POST",
            &format!("/sessions/{leader}/queue/{queue}/send"),
            None,
        )
        .await;
    assert_eq!(backend.tasks(&team).await[1]["status"], "running");
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({"sessionId":leader,"taskId":task_id,"status":"done","summary":"已完成"})),
        )
        .await;
    let completed = &backend.tasks(&team).await[1];
    assert_eq!(completed["status"], "done");
    let delivered_at = completed["deliveredAt"].as_u64().unwrap();
    let finished_at = completed["finishedAt"].as_u64().unwrap();
    assert!(finished_at >= delivered_at);
}

#[tokio::test(flavor = "multi_thread")]
async fn exhausted_member_quota_is_visible_and_notifies_the_leader_again_after_reset() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"额度组","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"claude"},{"displayName":"前端主力","agent":"agy"},{"displayName":"同账号成员","agent":"agy"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let leader = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"text":"开始"})),
        )
        .await["targetSessionId"]
        .as_str()
        .unwrap()
        .to_string();
    backend.send_user_message(&leader, "开始").await;
    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(
                json!({"title":"完成界面","assigneeSessionId":created["members"][1]["sessionId"]}),
            ),
        )
        .await;
    let member = task["assigneeSessionId"].as_str().unwrap();
    let item = backend.session(member).await["queue"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    backend
        .ok(
            "POST",
            &format!("/sessions/{member}/queue/{item}/send"),
            None,
        )
        .await;
    let resets = tap_code_server::storage::now() / 1000 + 3600;
    let conversation = uuid::Uuid::new_v4().to_string();
    let directory = backend.data.path().join("statusline");
    std::fs::create_dir_all(&directory).unwrap();
    let path = directory.join(format!("{member}.json"));
    let write = |remaining: f64, state: &str| {
        std::fs::write(&path, json!({"product":"antigravity","at":tap_code_server::storage::now(),"agent_state":state,
            "task_count":0,"conversation_id":conversation,"quota":{"gemini-5h":{"remaining_fraction":remaining,"reset_time":jiff::Timestamp::from_second(resets as i64).unwrap().to_string()}}}).to_string()).unwrap();
    };
    write(0.0, "idle");
    let started = Instant::now();
    let exhausted = loop {
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        let events = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["payload"]["quota"] == true)
            .count();
        if events == 2 && detail["members"][1]["liveState"] == "quota_exhausted" {
            break detail;
        }
        assert!(started.elapsed() < Duration::from_secs(20), "{detail}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let quota = json!({"exhausted":true,"label":"Gemini 5 小时","resetsAt":resets * 1000});
    assert_eq!(exhausted["members"][1]["quota"], quota);
    assert_eq!(exhausted["members"][2]["quota"], quota);
    assert!(exhausted["members"][0]["quota"].is_null());
    assert_eq!(exhausted["tasks"][0]["status"], "running");
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(list["teams"][0]["members"][1]["quota"], quota);
    let command = format!("{} team status", backend.command_base());
    let (ok, status) = backend.run(&leader, &command).await;
    assert!(ok && status.contains("额度已用完，约"), "{status}");
    let started = Instant::now();
    while backend.notices(&leader).await.is_empty() {
        assert!(started.elapsed() < Duration::from_secs(30));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let notices = backend.notices(&leader).await;
    assert_eq!(notices.len(), 1);
    assert!(
        notices[0].contains("Gemini 5 小时")
            && notices[0].contains("team assign")
            && notices[0].contains("T01")
    );
    backend.send_notice(team, &leader, false).await;
    write(0.0, "working");
    let started = Instant::now();
    loop {
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        if detail["members"][1]["liveState"] == "running" {
            assert_eq!(detail["members"][1]["quota"], quota);
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(15), "{detail}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    write(1.0, "idle");
    let started = Instant::now();
    loop {
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        let reset = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| {
                event["payload"]["quota"] == true && event["payload"]["quotaReset"] == true
            })
            .count();
        if reset == 2
            && detail["members"][1]["quota"].is_null()
            && backend.notices(&leader).await.len() == 1
        {
            assert_eq!(detail["tasks"][0]["status"], "running");
            assert_eq!(detail["members"][1]["liveState"], "idle");
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(20), "{detail}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let notices = backend.notices(&leader).await;
    assert!(notices[0].contains("额度已重置") && notices[0].contains("继续 T01"));
    write(1.0, "idle");
    tokio::time::sleep(Duration::from_millis(2200)).await;
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(
        detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["payload"]["quota"] == true)
            .count(),
        4
    );
    assert_eq!(backend.notices(&leader).await.len(), 1);
}

// 成員詳情改名：校驗、重名、只改名稱不動角色說明、改名後照新名稱分派，時間線記一則「已更名」。
#[tokio::test(flavor = "multi_thread")]
async fn members_can_be_renamed_with_validation_and_assign_uses_the_new_name() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "改名组",
            false,
            &[("统筹", false), ("前端", false), ("测试", false)],
        )
        .await;
    let base = backend.command_base();
    let path = format!("/teams/{team}/members/{}", members[1]);
    let before = backend.ok("GET", &format!("/teams/{team}"), None).await;

    // 去頭尾空白；只帶名稱時角色說明不變。
    let renamed = backend
        .ok("PATCH", &path, Some(json!({"displayName":"  界面开发  "})))
        .await;
    assert_eq!(renamed["members"][1]["displayName"], "界面开发");
    assert_eq!(
        renamed["members"][1]["rolePrompt"],
        before["members"][1]["rolePrompt"]
    );
    assert!(renamed["revision"].as_u64().unwrap() > before["revision"].as_u64().unwrap());
    // 同一個名稱再送一次：不寫事件。
    let same = backend
        .ok("PATCH", &path, Some(json!({"displayName":"界面开发"})))
        .await;
    assert_eq!(same["lastSeq"], renamed["lastSeq"]);

    for (body, message) in [
        (json!({"displayName":"   "}), "请输入 1–60 字的成员名称"),
        (json!({"displayName":"甲\n乙"}), "成员名称不能包含换行"),
        (
            json!({"displayName":"界".repeat(61)}),
            "请输入 1–60 字的成员名称",
        ),
        // 跟其他成員重名（不分大小寫、去頭尾空白）。
        (
            json!({"displayName":" 测试 "}),
            "团队中已有名为「测试」的成员",
        ),
    ] {
        let (code, error) = backend.call("PATCH", &path, Some(body)).await;
        assert_eq!(code, 400, "{error}");
        assert!(error.to_string().contains(message), "{error}");
    }
    // 原統籌可以改名（統籌身分照角色認）。
    let leader_path = format!("/teams/{team}/members/{}", members[0]);
    let leader = backend
        .ok("PATCH", &leader_path, Some(json!({"displayName":"总协调"})))
        .await;
    assert_eq!(leader["members"][0]["displayName"], "总协调");
    assert_eq!(leader["members"][0]["role"], "leader");

    // 時間線記一則已更名；照新名稱分派，舊名稱找不到。
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert!(detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .any(|event| event["kind"] == "system"
            && event["payload"]["text"] == "成员「前端」已更名为「界面开发」"));
    let first = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "开始" })),
        )
        .await;
    let leader_session = first["targetSessionId"].as_str().unwrap().to_string();
    let briefing = &backend.queued(&leader_session).await[0];
    assert!(briefing.contains("\n- 界面开发（"), "{briefing}");
    // 第一次啟動帶著團隊說明（已是新名單）：不再附上待送的改名通知，之後也不另外送。
    assert!(!briefing.contains("已更名为"), "{briefing}");
    let (ok, out) = backend
        .run(
            &leader_session,
            &format!("{base} team assign --to 界面开发 --title 写说明 --prompt 加一行"),
        )
        .await;
    assert!(ok && out.contains("给「界面开发」"), "{out}");
    let (ok, out) = backend
        .run(
            &leader_session,
            &format!("{base} team assign --to 前端 --title 写测试 --prompt 加一项"),
        )
        .await;
    assert!(!ok && out.contains("找不到成员「前端」"), "{out}");

    let say = |text: &'static str| {
        let backend = &backend;
        let team = team.clone();
        async move {
            backend
                .ok(
                    "POST",
                    &format!("/teams/{team}/messages"),
                    Some(json!({ "text": text })),
                )
                .await;
        }
    };
    say("第二条").await;
    assert_eq!(
        backend.queued(&leader_session).await.last().unwrap(),
        "第二条",
        "改名通知已跟著團隊說明處理掉，不再附上"
    );

    // 統籌已經在跑：改名後你發給統籌的訊息前面附上改名那一行（不另開一輪），之後的訊息不再附上。
    // 分派時成員已按需啟動，會話換了：照現在的會話改名。
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let developer = detail["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team}/members/{developer}"),
            Some(json!({"displayName":"界面主力"})),
        )
        .await;
    say("第三条").await;
    let third = backend
        .queued(&leader_session)
        .await
        .last()
        .unwrap()
        .clone();
    assert!(
        third.contains("成员「界面开发」已更名为「界面主力」，分派时使用新名称"),
        "{third}"
    );
    assert!(third.ends_with("以下是用户的消息：\n第三条"), "{third}");
    say("第四条").await;
    let queued = backend.queued(&leader_session).await;
    assert_eq!(queued.last().unwrap(), "第四条");
    assert_eq!(
        queued
            .iter()
            .filter(|text| text.contains("已更名为"))
            .count(),
        1,
        "{queued:?}"
    );
}

// 改名的邊界：不分大小寫重名、只改自己的大小寫、剛好 60 字、保留名稱「临时统筹」、與已封存的代理席位重名、臨時統籌
// 不能改名、名稱與角色說明一起送（角色說明不合格時名稱也不改）、已啟動成員的會話標題跟著換（超過 100 字時截斷）。
#[tokio::test(flavor = "multi_thread")]
async fn renaming_handles_case_reserved_archived_seats_both_fields_and_session_titles() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "标题组",
            false,
            &[("统筹", false), ("Dev", false), ("测试", false)],
        )
        .await;
    let path = |sid: &str| format!("/teams/{team}/members/{sid}");
    let fail = |body: Value, message: &'static str, sid: String| {
        let backend = &backend;
        let path = path(&sid);
        async move {
            let (code, error) = backend.call("PATCH", &path, Some(body)).await;
            assert_eq!(code, 400, "{error}");
            assert!(error.to_string().contains(message), "{error}");
        }
    };

    // 不分大小寫重名；只改自己名稱的大小寫允許。
    fail(
        json!({"displayName":"dev"}),
        "团队中已有名为「dev」的成员",
        members[2].clone(),
    )
    .await;
    let upper = backend
        .ok(
            "PATCH",
            &path(&members[1]),
            Some(json!({"displayName":"DEV"})),
        )
        .await;
    assert_eq!(upper["members"][1]["displayName"], "DEV");
    // 剛好 60 字通過。
    let sixty = "界".repeat(60);
    let long = backend
        .ok(
            "PATCH",
            &path(&members[2]),
            Some(json!({"displayName":sixty})),
        )
        .await;
    assert_eq!(long["members"][2]["displayName"], sixty.as_str());
    // 保留名稱：改名與新增成員都不能用（去頭尾空白後比對）。
    fail(
        json!({"displayName":" 临时统筹 "}),
        "统筹休假时使用的名称",
        members[2].clone(),
    )
    .await;
    let (code, error) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({"displayName":"临时统筹", "agent":"shell"})),
        )
        .await;
    assert_eq!(code, 400, "{error}");
    assert!(
        error.to_string().contains("统筹休假时使用的名称"),
        "{error}"
    );

    // 已封存的代理席位留在成員表裡：改成它的名稱算重名；臨時統籌（acting_leader）本身不能改名。
    {
        let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
        db.execute(
            "INSERT INTO team_members (team_id, session_id, display_name, role, use_worktree, sort_order, agent, args_json, joined_at)
             VALUES (?1, 'archived-deputy', '旧代理', 'acting_leader', 0, 9, 'shell', '[]', 0)",
            [&team],
        )
        .unwrap();
    }
    fail(
        json!({"displayName":"旧代理"}),
        "团队中已有名为「旧代理」的成员",
        members[2].clone(),
    )
    .await;
    fail(
        json!({"displayName":"新代理"}),
        "临时统筹的名称由交接指定",
        "archived-deputy".to_string(),
    )
    .await;

    // 名稱與角色說明一起送：角色說明太長時整個不改；都合格時一起改。
    fail(
        json!({"displayName":"不该改","rolePrompt":"界".repeat(4001)}),
        "角色说明最多 4000 字",
        members[2].clone(),
    )
    .await;
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["members"][2]["displayName"], sixty.as_str());
    let both = backend
        .ok(
            "PATCH",
            &path(&members[2]),
            Some(json!({"displayName":"测试员","rolePrompt":"负责回归"})),
        )
        .await;
    assert_eq!(both["members"][2]["displayName"], "测试员");
    assert_eq!(both["members"][2]["rolePrompt"], "负责回归");

    // 已啟動的成員：會話標題從「标题组-DEV」換成「标题组-开发」。
    let started = backend.wake(&team, &members[1]).await;
    let title = |sid: String| {
        let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
        db.query_row(
            "SELECT name FROM session_names WHERE id=?1",
            [&sid],
            |row| row.get::<_, String>(0),
        )
        .ok()
    };
    assert_eq!(title(started.clone()).as_deref(), Some("标题组-DEV"));
    backend
        .ok(
            "PATCH",
            &path(&started),
            Some(json!({"displayName":"开发"})),
        )
        .await;
    assert_eq!(title(started.clone()).as_deref(), Some("标题组-开发"));
    // 團隊名 60 字＋成員名 60 字超過會話名稱的 100 字：截斷後照樣換，不會默默沒換。
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team}"),
            Some(json!({"name":"队".repeat(60)})),
        )
        .await;
    assert_eq!(
        title(started.clone()),
        Some(format!("{}-开发", "队".repeat(60)))
    );
    backend
        .ok(
            "PATCH",
            &path(&started),
            Some(json!({"displayName":"员".repeat(60)})),
        )
        .await;
    let expected: String = format!("{}-{}", "队".repeat(60), "员".repeat(60))
        .chars()
        .take(100)
        .collect();
    assert_eq!(title(started), Some(expected));
}

// 角色說明在團隊派發時附送，不改動原始訊息的時間線內容。
#[tokio::test]
async fn role_prompts_are_created_edited_cleared_and_validated() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let request = json!({"projectId":project, "name":"角色组", "autoWorktree":false,
        "members":[{"displayName":"统筹", "agent":"shell", "rolePrompt":"负责验收"},
        {"displayName":"前端主力", "agent":"shell", "rolePrompt":"负责界面\n验证交互"}]});
    let mut invalid = request.clone();
    invalid["members"][1]["rolePrompt"] = json!("界".repeat(4001));
    let (code, error) = backend.call("POST", "/teams", Some(invalid)).await;
    assert_eq!(code, 400, "{error}");
    assert!(error.to_string().contains("角色说明最多 4000 字"));
    let created = backend.ok("POST", "/teams", Some(request)).await;
    let team = created["id"].as_str().unwrap();
    let worker = created["members"][1]["sessionId"].as_str().unwrap();
    assert_eq!(created["members"][0]["rolePrompt"], "负责验收");
    assert_eq!(created["members"][1]["rolePrompt"], "负责界面\n验证交互");
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(
        list["teams"][0]["members"][1]["rolePrompt"],
        "负责界面\n验证交互"
    );
    let path = format!("/teams/{team}/members/{worker}");
    let changed = backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":"负责布局"})))
        .await;
    assert_eq!(changed["members"][1]["rolePrompt"], "负责布局");
    assert!(changed["revision"].as_u64().unwrap() > created["revision"].as_u64().unwrap());
    let unchanged = backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":"负责布局"})))
        .await;
    assert_eq!(changed["lastSeq"], unchanged["lastSeq"]);
    let cleared = backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":""})))
        .await;
    assert!(cleared["members"][1]["rolePrompt"].is_null());
    let (code, error) = backend
        .call(
            "PATCH",
            &path,
            Some(json!({"rolePrompt":"界".repeat(4001)})),
        )
        .await;
    assert_eq!(code, 400, "{error}");
    assert!(error.to_string().contains("角色说明最多 4000 字"));
    let (code, _) = backend
        .call(
            "PATCH",
            &format!("/teams/{team}/members/absent"),
            Some(json!({"rolePrompt":"说明"})),
        )
        .await;
    assert_eq!(code, 404);
    let (code, error) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({"displayName":"新增", "agent":"shell", "rolePrompt":"界".repeat(4001)})),
        )
        .await;
    assert_eq!(code, 400, "{error}");
    let added = backend
        .ok(
            "POST",
            &format!("/teams/{team}/members"),
            Some(json!({"displayName":"新增", "agent":"shell", "rolePrompt":"界".repeat(4000)})),
        )
        .await;
    assert_eq!(
        added["members"][2]["rolePrompt"]
            .as_str()
            .unwrap()
            .chars()
            .count(),
        4000
    );
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(
        detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["payload"]["text"] == "已更新成员「前端主力」的角色说明")
            .count(),
        2
    );
}

#[tokio::test]
async fn role_prompt_updates_wait_for_the_next_message_and_are_sent_once() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let detail = backend
        .ok(
            "POST",
            "/teams",
            Some(
                json!({"projectId":project,"name":"角色派发","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"shell","rolePrompt":"负责验收"},
        {"displayName":"前端主力","agent":"shell","rolePrompt":"负责界面\n验证交互"}]}),
            ),
        )
        .await;
    let team = detail["id"].as_str().unwrap();
    let pending = detail["members"][1]["sessionId"].as_str().unwrap();
    let message = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"targetSessionId":pending,"text":"第一条"})),
        )
        .await;
    let worker = message["targetSessionId"].as_str().unwrap();
    assert_eq!(
        backend.queued(worker).await,
        ["【角色说明】\n负责界面\n验证交互\n\n以下是本次的消息：\n第一条"]
    );
    let path = format!("/teams/{team}/members/{worker}");
    backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":"负责布局"})))
        .await;
    assert_eq!(backend.queued(worker).await.len(), 1);
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"第二条"})),
        )
        .await;
    assert!(backend.queued(worker).await[1]
        .starts_with("【角色说明已更新】\n负责布局\n\n以下是本次的消息：\n[团队任务 T01]"));
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"targetSessionId":worker,"text":"第三条"})),
        )
        .await;
    assert_eq!(backend.queued(worker).await[2], "第三条");
    backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":""})))
        .await;
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"targetSessionId":worker,"text":"第四条"})),
        )
        .await;
    assert!(backend.queued(worker).await[3].starts_with("【角色说明已更新】\n角色说明已清除。"));
    let pending_leader = detail["members"][0]["sessionId"].as_str().unwrap();
    let leader = backend.wake(team, pending_leader).await;
    let (success, status) = backend
        .run(&leader, &format!("{} team status", backend.command_base()))
        .await;
    assert!(success, "{status}");
    // 已清除的成員不再列摘要，統籌自己的摘要仍可查看。
    assert!(status.contains("角色：负责验收"), "{status}");
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"text":"验收"})),
        )
        .await;
    assert!(backend.queued(&leader).await[0].contains("【角色说明】\n负责验收"));
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert!(detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .any(|event| event["kind"] == "user_msg" && event["payload"]["text"] == "第一条"));
}

#[tokio::test]
async fn team_role_only_allows_the_leader_and_status_shows_full_roles_to_the_leader() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "角色组",
            false,
            &[("统筹", false), ("后端主力", false)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let worker = backend.wake(&team, &members[1]).await;
    let base = backend.command_base();
    let role = format!("{}\n负责实现方案和维护测试", "架".repeat(100));
    let (ok, text) = backend
        .run(
            &worker,
            &format!("{base} team role --to 统筹 --prompt 不可修改"),
        )
        .await;
    assert!(!ok && text.contains("只有统筹"), "{text}");
    let set = format!("{base} team role --to 后端主力 --prompt '{role}'");
    let (ok, text) = backend.run(&leader, &set).await;
    assert!(ok && text.contains("已更新成员"), "{text}");
    let path = format!("/teams/{team}");
    let before = backend.ok("GET", &path, None).await;
    assert_eq!(before["members"][1]["rolePrompt"], role);
    let (ok, text) = backend.run(&leader, &set).await;
    assert!(ok && text.contains("未更改"), "{text}");
    assert_eq!(
        backend.ok("GET", &path, None).await["lastSeq"],
        before["lastSeq"]
    );
    let (ok, text) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(
        ok && text.contains(&format!("角色说明：\n「后端主力」：\n{role}")),
        "{text}"
    );
    let (ok, text) = backend.run(&worker, &format!("{base} team status")).await;
    assert!(
        ok && text.contains("；角色：") && !text.contains("负责实现方案和维护测试"),
        "{text}"
    );
    let (ok, text) = backend
        .run(&leader, &format!("{base} team status --json"))
        .await;
    assert!(ok, "{text}");
    assert_eq!(
        serde_json::from_str::<Value>(&text).unwrap()["summary"]["members"][1]["rolePrompt"],
        role
    );

    let message_path = format!("{path}/messages");
    let send = || {
        backend.ok(
            "POST",
            &message_path,
            Some(json!({"targetSessionId":worker,"text":"继续"})),
        )
    };
    send().await;
    assert!(backend.queued(&worker).await[0].contains(&role));
    let max = "🧩".repeat(4000);
    let (ok, text) = backend
        .run(
            &leader,
            &format!("{base} team role --to {worker} --prompt '{max}'"),
        )
        .await;
    assert!(ok, "{text}");
    let (ok, text) = backend
        .run(
            &leader,
            &format!("{base} team role --to {worker} --prompt '{max}🧩'"),
        )
        .await;
    assert!(!ok && text.contains("角色说明最多 4000 字"), "{text}");
    assert_eq!(
        backend.ok("GET", &path, None).await["members"][1]["rolePrompt"],
        max
    );
    send().await;
    assert!(backend.queued(&worker).await[1].contains(&format!("【角色说明已更新】\n{max}")));
    let (ok, text) = backend
        .run(
            &leader,
            &format!("{base} team role --to {worker} --prompt ''"),
        )
        .await;
    assert!(ok, "{text}");
    assert!(backend.ok("GET", &path, None).await["members"][1]["rolePrompt"].is_null());
    send().await;
    assert!(backend.queued(&worker).await[2].contains("角色说明已清除"));
    assert!(backend.queued(&leader).await.is_empty());
    assert!(backend.notice_lines(&team).await.is_empty());
}

#[tokio::test]
async fn page_role_updates_wait_for_a_busy_leader_and_attach_full_text_to_user_messages() {
    let (backend, _) = held_claude();
    let project = backend.project_id().await;
    let detail = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"角色通知","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"claude"},{"displayName":"后端攻坚架构师","agent":"shell"}]}))).await;
    let team = detail["id"].as_str().unwrap();
    let leader = backend
        .wake(team, detail["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = detail["members"][1]["sessionId"].as_str().unwrap();
    let root = backend.commands.path();
    let started = Instant::now();
    let pid = loop {
        if let Ok(text) = std::fs::read_to_string(root.join("pid")) {
            if let Ok(pid) = text.trim().parse::<u32>() {
                break pid;
            }
        }
        assert!(started.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let session = backend.session(&leader).await;
    let registry = |status| {
        std::fs::write(
            root.join(format!("sessions/{pid}.json")),
            json!({"pid":pid,"status":status,"sessionId":session["agentSessionId"]}).to_string(),
        )
        .unwrap()
    };
    registry("busy");
    let started = Instant::now();
    while backend.session(&leader).await["cli"]["state"] != "busy" {
        assert!(started.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let path = format!("/teams/{team}/members/{worker}");
    let role = format!("负责疑难架构方案\n{}\n实现交给后端主力", "架".repeat(3500));
    backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":"旧说明"})))
        .await;
    backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":role})))
        .await;
    tokio::time::sleep(Duration::from_millis(6200)).await;
    assert!(backend.queued(&leader).await.is_empty());
    assert!(backend.notice_lines(team).await.is_empty());
    backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({"text":"@统筹 请按角色分派", "targetSessionId":leader})),
        )
        .await;
    let queued = backend.queued(&leader).await;
    assert_eq!(queued.len(), 1);
    assert!(queued[0].contains(&format!(
        "「后端攻坚架构师」的角色说明已更新\n\n   {}",
        role.replace('\n', "\n   ")
    )));
    assert!(!queued[0].contains("旧说明"));
    assert!(queued[0].ends_with("以下是用户的消息：\n@统筹 请按角色分派"));
    let sent = backend.send_notice(team, &leader, true).await;
    assert_eq!(sent["entries"][0]["kind"], "role_updated");

    backend
        .ok("PATCH", &path, Some(json!({"rolePrompt":""})))
        .await;
    registry("idle");
    backend
        .wait_notice_line(team, "已通知统筹：「后端攻坚架构师」的角色说明已更新")
        .await;
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let sent = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| {
            event["payload"]["withMessage"] == false
                && event["payload"]["entries"][0]["kind"] == "role_updated"
        })
        .unwrap();
    assert!(sent["payload"]["deliveredAt"].is_u64());
    assert!(sent["payload"]["queueId"].is_string());
}

impl Backend {
    fn latest_attempt(&self, task: &Value) -> (String, String, Option<String>, String) {
        let db = rusqlite::Connection::open(self.data.path().join("tap-code.sqlite3")).unwrap();
        db.busy_timeout(Duration::from_secs(5)).unwrap();
        db.query_row(
            "SELECT a.id,a.kind,a.parent_attempt_id,a.queue_id FROM team_task_attempts a
            JOIN team_tasks t ON t.id=a.task_id AND t.queue_id=a.queue_id
            WHERE a.task_id=?1 ORDER BY a.rowid DESC LIMIT 1",
            [task["id"].as_str().unwrap()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap()
    }
}

impl Backend {
    async fn task_requirements_survive_retry_and_reassignment(&self, via_command: bool) {
        let project = self.project_id().await;
        let (team, members) = self
            .team_of(
                &project,
                "任务要求",
                false,
                &[("统筹", false), ("成员", false), ("接手", false)],
            )
            .await;
        let requirements = "保留原有接口\n新增多行要求的测试\n仅修改独立分支";
        let title = "实现查询";
        let leader = self.wake(&team, &members[0]).await;
        let task = if via_command {
            let command = format!(
                "{} team assign --to 成员 --title {title} --prompt '{requirements}'",
                self.command_base()
            );
            let (success, output) = self.run(&leader, &command).await;
            assert!(success, "{output}");
            // 團隊詳情不附派工全文，要讀單一任務。
            let listed = self.tasks(&team).await.remove(0);
            assert!(listed.get("prompt").is_none());
            let path = format!("/teams/{team}/tasks/{}", listed["id"].as_str().unwrap());
            self.ok("GET", &path, None).await["task"].clone()
        } else {
            self.ok("POST", &format!("/teams/{team}/tasks"), Some(json!({
                "assigneeSessionId":members[1], "title":title, "prompt":format!("  {requirements}\n ")
            }))).await
        };
        assert_eq!(task["prompt"], requirements);
        let first = self.latest_attempt(&task);
        assert_eq!((&*first.1, first.2.as_deref()), ("assign", None));

        let task_id = task["id"].as_str().unwrap();
        let code = task["code"].as_str().unwrap();
        let worker = task["assigneeSessionId"].as_str().unwrap();
        let original = format!("[团队任务 {code}] {title}\n\n{requirements}");
        assert_eq!(self.queued(worker).await, [original.clone()]);
        // 團隊詳情不帶派工全文，要看時讀單一任務。
        let detail = self.ok("GET", &format!("/teams/{team}"), None).await;
        assert!(detail["tasks"][0].get("prompt").is_none());
        let one = self
            .ok("GET", &format!("/teams/{team}/tasks/{task_id}"), None)
            .await;
        assert_eq!(one["task"]["prompt"], requirements);
        let (success, output) = self
            .run(
                &leader,
                &format!("{} team status --json", self.command_base()),
            )
            .await;
        assert!(success, "{output}");
        let status: Value = serde_json::from_str(output.trim()).unwrap();
        assert_eq!(status["tasks"][0]["prompt"], requirements);
        let path = format!("/teams/{team}/tasks/{task_id}");
        // 待開始的任務可直接重試；先前佇列項目應撤回，只留下帶完整要求的新訊息。
        let retried = self.ok("POST", &format!("{path}/retry"), None).await;
        assert_eq!(retried["prompt"], requirements);
        let retry = self.latest_attempt(&retried);
        assert_eq!(
            (&*retry.1, retry.2.as_deref()),
            ("retry", Some(first.0.as_str()))
        );
        assert_ne!(retry.3, first.3);
        assert_eq!(self.session(worker).await["queue"][0]["id"], retry.3);

        assert_eq!(
            self.queued(worker).await,
            [format!(
                "[重试任务 {code}] 请重新推进「{title}」。\n{original}"
            )]
        );
        let reassigned = self
            .ok(
                "POST",
                &format!("{path}/reassign"),
                Some(json!({
                    "assigneeSessionId":members[2], "note":"额外检查旧版本兼容"
                })),
            )
            .await;
        assert_eq!(reassigned["prompt"], requirements);
        assert!(self.queued(worker).await.is_empty());
        let next = reassigned["assigneeSessionId"].as_str().unwrap();
        let reassign = self.latest_attempt(&reassigned);
        assert_eq!(
            (&*reassign.1, reassign.2.as_deref()),
            ("reassign", Some(retry.0.as_str()))
        );
        assert_ne!(reassign.3, retry.3);
        assert_eq!(self.session(next).await["queue"][0]["id"], reassign.3);
        assert_eq!(self.queued(next).await, [format!("[转派任务 {code}] 请接手并完成「{title}」。\n{original}\n补充说明：额外检查旧版本兼容")]);
        let one = self.ok("GET", &path, None).await;
        assert_eq!(one["task"]["prompt"], requirements);
    }
}

#[tokio::test]
async fn page_task_requirements_are_kept_for_retry_reassignment_and_json_status() {
    Backend::with_fake_shell()
        .task_requirements_survive_retry_and_reassignment(false)
        .await;
}

#[tokio::test]
async fn command_task_requirements_are_kept_for_retry_reassignment_and_json_status() {
    Backend::with_fake_shell()
        .task_requirements_survive_retry_and_reassignment(true)
        .await;
}

#[tokio::test]
async fn old_shortened_conclusions_are_marked_in_team_detail_without_rewriting_history() {
    let backend = Backend::with_fake_shell();
    let (team, _, worker) = backend.shell_team().await;
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    let text = format!("{}…", "界".repeat(420));
    let payload = json!({"text":text}).to_string();
    db.execute(
        "INSERT INTO team_events (team_id, kind, session_id, payload_json, created_at) VALUES (?1, 'member_update', ?2, ?3, ?4)",
        rusqlite::params![team, worker, payload, tap_code_server::storage::now()],
    ).unwrap();
    let seq = db.last_insert_rowid();
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let event = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| event["seq"] == seq)
        .unwrap();
    assert_eq!(event["payload"]["text"], text);
    assert_eq!(event["payload"]["clipped"], true);
    let raw: String = db
        .query_row(
            "SELECT payload_json FROM team_events WHERE seq=?1",
            [seq],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(raw, payload);
}

#[tokio::test]
async fn member_review_requests_use_recent_work_and_do_not_queue_duplicates() {
    let backend = Backend::with_fake_shell();
    // 手動送達端點只支援能辨識忙閒的 CLI；假的 Claude 仍可執行測試的命令檔。
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let roles =
        ["统筹", "主力", "接手"].map(|name| json!({"displayName": name, "agent": "claude"}));
    let detail = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project, "name": "评价组", "autoWorktree": false,
                "notifyLeader": false, "members": roles,
            })),
        )
        .await;
    let team = detail["id"].as_str().unwrap();
    let members: Vec<_> = detail["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["sessionId"].as_str().unwrap())
        .collect();
    let path = format!("/teams/{team}");
    let req = format!("{path}/reviews/request");
    let leader = backend.wake(team, members[0]).await;
    let worker = backend.wake(team, members[1]).await;
    let base = backend.command_base();
    let old = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({
                "title":"旧任务", "assigneeSessionId":worker
            })),
        )
        .await;
    let worker_session = backend.session(&worker).await;
    let task_queue_id = worker_session["queue"][0]["id"].as_str().unwrap();
    backend
        .ok(
            "POST",
            &format!("/sessions/{worker}/queue/{task_queue_id}/send"),
            None,
        )
        .await;
    let done = format!(
        "{base} team report --task {} --status done --commit 无 --changes 已核对旧数据 --verification 已核对 --notes 无",
        old["code"].as_str().unwrap()
    );
    let (ok, text) = backend.run(&worker, &done).await;
    assert!(ok, "{text}");
    let old = backend.tasks(team).await.remove(0);
    // 若請求表寫入失敗，統籌的通知與請求時間線也不得留下，移除故障後可再要求。
    let conn = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    conn.execute_batch("CREATE TRIGGER fail_review BEFORE INSERT ON team_review_requests BEGIN SELECT RAISE(ABORT, 'test request write failed'); END;").unwrap();
    let (code, _) = backend
        .call("POST", &req, Some(json!({"members":[worker]})))
        .await;
    assert_eq!(code, 500);
    assert!(backend.queued(&leader).await.is_empty());
    let persisted: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM session_queues WHERE id = ?1",
            [&leader],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(persisted, 0);
    conn.execute_batch("DROP TRIGGER fail_review;").unwrap();
    let first = backend
        .ok("POST", &req, Some(json!({"members":[worker, worker]})))
        .await;
    assert_eq!(first["requestedMembers"], json!([worker]));
    let first_id = first["requestId"].as_str().unwrap();
    let queue = backend.queued(&leader).await;
    assert_eq!(queue.len(), 1);
    for text in [
        "旧任务",
        "已完成",
        "送达",
        "结束",
        "已核对旧数据",
        "team review",
        first_id,
    ] {
        assert!(queue[0].contains(text), "{text}: {}", queue[0]);
    }
    let delivered_dt = jiff::Timestamp::from_millisecond(
        i64::try_from(old["deliveredAt"].as_u64().unwrap()).unwrap(),
    )
    .unwrap()
    .to_zoned(jiff::tz::TimeZone::UTC);
    let finished_dt = jiff::Timestamp::from_millisecond(
        i64::try_from(old["finishedAt"].as_u64().unwrap()).unwrap(),
    )
    .unwrap()
    .to_zoned(jiff::tz::TimeZone::UTC);
    let delivered_stamp = format!(
        "送达 {:04}-{:02}-{:02} {:02}:{:02} UTC",
        delivered_dt.year(),
        delivered_dt.month(),
        delivered_dt.day(),
        delivered_dt.hour(),
        delivered_dt.minute()
    );
    let finished_stamp = if delivered_dt.date() == finished_dt.date() {
        format!("结束 {:02}:{:02}", finished_dt.hour(), finished_dt.minute())
    } else {
        format!(
            "结束 {:04}-{:02}-{:02} {:02}:{:02} UTC",
            finished_dt.year(),
            finished_dt.month(),
            finished_dt.day(),
            finished_dt.hour(),
            finished_dt.minute()
        )
    };
    assert!(
        queue[0].contains(&delivered_stamp),
        "{delivered_stamp}: {}",
        queue[0]
    );
    assert!(
        queue[0].contains(&finished_stamp),
        "{finished_stamp}: {}",
        queue[0]
    );
    let duplicate = backend
        .ok("POST", &req, Some(json!({"members":[worker]})))
        .await;
    assert!(duplicate["requestId"].is_null());
    assert_eq!(duplicate["requestedMembers"], json!([]));
    assert_eq!(duplicate["pendingMembers"], json!([worker]));
    assert_eq!(backend.queued(&leader).await, queue);
    let payload = backend.send_notice(team, &leader, false).await;
    assert_eq!(payload["reviewRequestId"], first_id);

    let (ok, text) = backend.run(&leader, &format!("{base} team review --to 主力 --score 0 --comment '第一次评价' --request {first_id}")).await;
    assert!(ok, "{text}");
    let (ok, text) = backend
        .run(
            &leader,
            &format!(
                "{base} team review --to 主力 --score 0 --comment '重复提交' --request {first_id}"
            ),
        )
        .await;
    assert!(!ok && text.contains("没有这项待完成的评价请求"), "{text}");

    let recent = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({
                "title":"新任务", "assigneeSessionId":worker
            })),
        )
        .await;
    let task_path = format!("{path}/tasks/{}", recent["id"].as_str().unwrap());
    backend
        .ok("POST", &format!("{task_path}/retry"), None)
        .await;
    let (ok, text) = backend
        .run(
            &worker,
            &format!(
                "{base} team report --task {} --summary 已整理重试结论",
                recent["code"].as_str().unwrap()
            ),
        )
        .await;
    assert!(ok, "{text}");
    let reassigned = backend
        .ok(
            "POST",
            &format!("{task_path}/reassign"),
            Some(json!({
                "assigneeSessionId":members[2]
            })),
        )
        .await;
    let next = reassigned["assigneeSessionId"].as_str().unwrap();
    let second = backend.ok("POST", &req, None).await;
    assert_eq!(second["requestedMembers"], json!([worker, next]));
    let queue = backend.queued(&leader).await;
    assert_eq!(queue.len(), 1);
    let text = &queue[0];
    assert!(!text.contains("旧任务"), "{text}");
    for part in [
        "新任务",
        "已转派",
        "重试 1 次",
        "转派 1 次",
        "已整理重试结论",
        "成员「接手」",
    ] {
        assert!(text.contains(part), "{part}: {text}");
    }
    let detail = backend.ok("GET", &path, None).await;
    assert_eq!(
        detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["payload"]["text"] == "已请求统筹评价成员")
            .count(),
        2
    );
}

#[tokio::test]
async fn member_reviews_are_private_and_only_the_leader_can_submit_them() {
    let backend = Backend::with_fake_shell();
    let (team, leader, worker) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let worker = backend.wake(&team, &worker).await;
    let base = backend.command_base();
    let command = |to: &str, score: i32, comment: &str| {
        format!("{base} team review --to {to} --score {score} --comment '{comment}'")
    };
    let (ok, text) = backend.run(&worker, &command("成员", 85, "禁止提交")).await;
    assert!(!ok && text.contains("只有统筹"), "{text}");
    for (to, score, comment, expected) in [
        ("成员", -1, "范围", "分数必须是 0–100 的整数"),
        ("成员", 101, "范围", "分数必须是 0–100 的整数"),
        ("成员", 85, "　 ", "评价不能为空"),
        ("Leader", 85, "自己", "不能评价统筹本人"),
    ] {
        let (ok, text) = backend.run(&leader, &command(to, score, comment)).await;
        assert!(!ok && text.contains(expected), "{text}");
    }
    let comment = "仅用户可查看\n第二行保留全文";
    assert!(
        backend
            .run(&leader, &command(&worker, 100, "第一笔"))
            .await
            .0
    );
    let (ok, text) = backend.run(&leader, &command("成员", 85, comment)).await;
    assert!(ok, "{text}");
    assert!(backend.queued(&worker).await.is_empty());
    assert!(backend.queued(&leader).await.is_empty());
    let url = format!("/teams/{team}");
    let detail = backend.ok("GET", &url, None).await;
    assert_eq!(detail["members"][1]["latestReview"]["comment"], comment);
    assert_eq!(detail["members"][1]["averageScore"], 92.5);
    assert_eq!(detail["members"][1]["reviewCount"], 2);
    assert!(!detail["events"].to_string().contains("第二行保留全文"));
    assert!(detail["events"]
        .to_string()
        .contains("统筹评价了「成员」：85 分"));
    let history = backend
        .ok("GET", &format!("{url}/reviews?member={worker}"), None)
        .await;
    let history = history["reviews"].as_array().unwrap();
    assert_eq!(history.len(), 2);
    assert_eq!(history[0]["score"], 85);
    assert_eq!(history[0]["reviewerSessionId"], leader);
    assert_eq!(history[0]["memberSessionId"], worker);
    assert!(history[0]["createdAt"].is_u64());
    assert!(history[0]["requestId"].is_null());
    assert_eq!(history[1]["score"], 100);
    let (ok, text) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(
        ok && text.contains("最近评价：85 分") && !text.contains(comment),
        "{text}"
    );
    let (ok, text) = backend
        .run(&worker, &format!("{base} team status --json"))
        .await;
    // 精確看成員那幾筆的鍵：任務上的 `latestReviewResult` 也含 `latestReview` 這幾個字。
    assert!(ok, "{text}");
    let status: Value = serde_json::from_str(&text).unwrap();
    let members = status["summary"]["members"].as_array().unwrap();
    assert!(!members.is_empty(), "{text}");
    for member in members {
        assert!(member.get("latestReview").is_none(), "{member}");
        assert!(member.get("reviewCount").is_none(), "{member}");
    }
    backend
        .ok(
            "POST",
            &format!("{url}/tasks"),
            Some(json!({"assigneeSessionId": worker, "title": "后续任务"})),
        )
        .await;
    assert!(backend
        .queued(&worker)
        .await
        .iter()
        .all(|text| !text.contains("第二行保留全文") && !text.contains("85 分")));
    let list = backend.ok("GET", "/teams", None).await;
    assert_eq!(list["teams"][0]["members"][1]["latestReview"]["score"], 85);
    let info = backend.ok("GET", "/info", None).await;
    assert_eq!(info["capabilities"]["teamReviews"], true);
}

#[tokio::test]
async fn assign_now_steers_busy_members_but_preserves_waiting_and_idle_delivery() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let team = backend.ok("POST", "/teams", Some(json!({
        "projectId":project, "name":"转向组", "autoWorktree":false, "notifyLeader":false,
        "members":[{"displayName":"统筹","agent":"shell"}, {"displayName":"成员","agent":"agy"}]
    }))).await;
    let id = team["id"].as_str().unwrap();
    let leader = backend
        .wake(id, team["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(id, team["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let dir = backend.data.path().join("statusline");
    std::fs::create_dir_all(&dir).unwrap();
    let status_path = dir.join(format!("{worker}.json"));
    let status_tmp = dir.join("status.tmp");
    let conversation = uuid::Uuid::new_v4().to_string();
    let cli = |state, waiting| {
        std::fs::write(&status_tmp, json!({
            "at":tap_code_server::storage::now(), "product":"antigravity",
            "conversation_id":conversation, "agent_state":state, "tool_confirmation_pending":waiting,
        }).to_string()).unwrap();
        std::fs::rename(&status_tmp, &status_path).unwrap();
    };
    let term = || {
        let root = backend.data.path().join("replay").join(&worker);
        let journal =
            tap_code_server::replay::Journal::closed(&root, 1024 * 1024, 8 * 1024 * 1024).unwrap();
        String::from_utf8_lossy(
            &journal
                .after(0)
                .frames
                .into_iter()
                .flat_map(|frame| frame.data)
                .collect::<Vec<_>>(),
        )
        .into_owned()
    };
    let base = backend.command_base();
    let assign = |title: &str, options: &str| {
        format!("{base} team assign --to 成员 --title {title} {options}")
    };
    let (ok, help) = backend
        .run(&leader, &format!("{base} team assign --help"))
        .await;
    assert!(
        ok && help.contains("--now") && help.contains("更正或改变"),
        "{help}"
    );

    cli("working", false);
    let started = Instant::now();
    while backend.session(&worker).await["cli"]["state"] != "busy" {
        assert!(
            started.elapsed() < Duration::from_secs(15),
            "成员未进入工作中"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    for title in ["first_waiting_task", "second_waiting_task"] {
        let (ok, output) = backend.run(&leader, &assign(title, "")).await;
        assert!(ok && output.contains("本轮结束后送达"), "{output}");
    }
    let old = backend.queued(&worker).await;
    assert_eq!(old.len(), 2);
    let steering = assign("steer_current_work", "--now --prompt 'steering-proof'");
    let (ok, output) = backend.run(&leader, &steering).await;
    assert!(ok && output.contains("已直接发送"), "{output}");
    assert_eq!(backend.queued(&worker).await, old);
    let tasks = backend.tasks(id).await;
    assert_eq!(tasks.len(), 3);
    assert!(tasks[..2]
        .iter()
        .all(|task| task["status"] == "pending" && task["deliveredAt"].is_null()));
    assert_eq!(tasks[2]["status"], "running");
    let first = backend.latest_attempt(&tasks[0]);
    let direct = backend.latest_attempt(&tasks[2]);
    assert_eq!((&*direct.1, direct.2.as_deref()), ("steer", None));
    assert_ne!(direct.3, first.3);
    assert!(backend.session(&worker).await["queue"]
        .as_array()
        .unwrap()
        .iter()
        .all(|item| item["id"] != direct.3));
    assert!(tasks[2]["deliveredAt"].as_u64().unwrap() >= tasks[2]["createdAt"].as_u64().unwrap());
    let output = term();
    assert!(output.contains("steering-proof"), "{output}");
    assert!(
        !output.contains("first_waiting_task") && !output.contains("second_waiting_task"),
        "{output}"
    );
    let report = backend
        .ok(
            "POST",
            &format!("/teams/{id}/report"),
            Some(json!({
                "sessionId":worker, "summary":"转向之后的结论"
            })),
        )
        .await;
    assert_eq!(report["taskId"], tasks[2]["id"]);
    let (ok, output) = backend.run(&leader, &steering).await;
    assert!(ok && output.contains("未重复分派"), "{output}");

    cli("working", true);
    let (ok, output) = backend
        .run(&leader, &assign("wait_for_response", "--now"))
        .await;
    assert!(
        ok && output.contains("正在等待审批或回答，已排队"),
        "{output}"
    );
    let queue = backend.session(&worker).await["queue"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(queue.len(), 3);
    assert_eq!(queue[0]["text"], old[0]);
    assert_eq!(queue[1]["text"], old[1]);
    assert!(queue[2]["text"]
        .as_str()
        .unwrap()
        .contains("wait_for_response"));
    assert_eq!(backend.tasks(id).await[3]["status"], "pending");
    assert!(!term().contains("wait_for_response"));
    let item = queue[2]["id"].as_str().unwrap();
    let (status, _) = backend
        .call(
            "POST",
            &format!("/sessions/{worker}/queue/{item}/send"),
            None,
        )
        .await;
    assert_eq!(status, 409);

    // 空閒時 --now 仍走原佇列，已有的任務先送到，不插隊。
    cli("idle", false);
    let (ok, output) = backend
        .run(&leader, &assign("idle_normal_order", "--now"))
        .await;
    assert!(
        ok && output.contains("已排队") && !output.contains("已直接发送"),
        "{output}"
    );
    let started = Instant::now();
    loop {
        let tasks = backend.tasks(id).await;
        if tasks[0]["status"] == "running" {
            assert_eq!(tasks[4]["status"], "pending");
            let queued = backend.queued(&worker).await;
            assert!(
                queued.last().unwrap().contains("idle_normal_order"),
                "{queued:?}"
            );
            assert!(term().contains("first_waiting_task"));
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(15), "{tasks:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    cli("working", false);
    backend
        .ok(
            "POST",
            &format!("/teams/{id}/reviews/request-leader"),
            Some(json!({"reviewerSessionId":worker,"targetSessionId":leader})),
        )
        .await;
    let (ok, out) = backend
        .run(
            &leader,
            &assign(
                "after_private_review",
                "--now --prompt 'private-turn-steer-probe'",
            ),
        )
        .await;
    assert!(ok && out.contains("已排队"), "{out}");
    let queue = backend.queued(&worker).await;
    let review = queue
        .iter()
        .position(|t| t.starts_with("【私人工作评价】"))
        .unwrap();
    assert!(queue[review + 1..]
        .iter()
        .any(|t| t.contains("private-turn-steer-probe")));
    assert!(!term().contains("private-turn-steer-probe"));
}

#[tokio::test]
async fn member_vacation_api_blocks_assign_allows_direct_mention_and_updates_summary() {
    let backend = Backend::with_fake_shell();
    let (team, leader, worker) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let base = backend.command_base();

    let info = backend.ok("GET", "/info", None).await;
    assert_eq!(info["capabilities"]["teamVacation"], true);

    // 統籌不能休假；過去時間與不存在成員回錯。
    let (status, err) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members/{leader}/vacation"),
            Some(json!({ "until": null })),
        )
        .await;
    assert_eq!(status, 400);
    assert!(
        err["error"].as_str().unwrap().contains("统筹不能休假"),
        "{err}"
    );

    let (status, err) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members/{worker}/vacation"),
            Some(json!({ "until": 1000 })),
        )
        .await;
    assert_eq!(status, 400);
    assert!(
        err["error"].as_str().unwrap().contains("晚于当前时间"),
        "{err}"
    );

    let (status, _) = backend
        .call(
            "POST",
            &format!("/teams/{team}/members/nonexistent/vacation"),
            Some(json!({ "until": null })),
        )
        .await;
    assert!(status >= 400);

    // 設為有回歸時間的休假：摘要帶 vacation 物件，不在休假的統籌為 null。
    let until_ms = jiff::Timestamp::now().as_millisecond() as u64 + 3_600_000;
    let summary = backend
        .ok(
            "POST",
            &format!("/teams/{team}/members/{worker}/vacation"),
            Some(json!({ "until": until_ms })),
        )
        .await;
    assert!(summary["members"][0]["vacation"].is_null());
    let vac = &summary["members"][1]["vacation"];
    let since = vac["since"].as_u64().unwrap();
    assert_eq!(vac["until"], until_ms);
    assert_eq!(summary["members"][1]["liveState"], "vacation");

    // 休假中再送一次 POST 更新為需手動銷假（保留原 since）。
    let updated = backend
        .ok(
            "POST",
            &format!("/teams/{team}/members/{worker}/vacation"),
            Some(json!({ "until": null })),
        )
        .await;
    assert_eq!(updated["members"][1]["vacation"]["since"], since);
    assert!(updated["members"][1]["vacation"]["until"].is_null());

    // 統籌 team assign 給休假成員被拒且不啟動待啟動成員。
    let (ok, text) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '不应派发' --prompt '测试'"),
        )
        .await;
    assert!(!ok, "{text}");
    assert!(text.contains("休假中（需手动销假）"), "{text}");
    assert!(text.contains("请改派其他成员"), "{text}");
    assert_eq!(backend.member_sessions(&team).await[1], worker);

    // 統籌 team status 標明休假狀態。
    let (ok, text) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(ok, "{text}");
    assert!(text.contains("休假中（需手动销假）"), "{text}");
    assert!(text.contains("休假中的成员不能分派"), "{text}");

    // 使用者在頁面直接 @ 休假成員：照常送出，且不結束休假。
    let sent = backend
        .ok(
            "POST",
            &format!("/teams/{team}/messages"),
            Some(json!({ "text": "@成员 请顺手确认一下" })),
        )
        .await;
    let worker_live = sent["targetSessionId"].as_str().unwrap().to_string();
    assert_ne!(worker_live, worker);
    assert_eq!(backend.queued(&worker_live).await, ["@成员 请顺手确认一下"]);
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["members"][1]["vacation"]["since"], since);
    assert!(detail["members"][1]["vacation"]["until"].is_null());

    // 手動銷假：vacation 變回 null，時間線記下手動銷假與毫秒時間。
    let cleared = backend
        .ok(
            "DELETE",
            &format!("/teams/{team}/members/{worker_live}/vacation"),
            None,
        )
        .await;
    assert!(cleared["members"][1]["vacation"].is_null());
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let events = detail["events"].as_array().unwrap();
    assert!(
        events.iter().any(|ev| {
            ev["payload"]["vacationAction"] == "start"
                && ev["payload"]["since"] == since
                && ev["payload"]["until"] == until_ms
                && ev["payload"]["text"]
                    .as_str()
                    .is_some_and(|t| t.contains("开始休假") && t.contains("回归"))
        }),
        "{events:?}"
    );
    assert!(
        events.iter().any(|ev| {
            ev["payload"]["vacationAction"] == "end"
                && ev["payload"]["reason"] == "manual"
                && ev["payload"]["endedAt"].is_u64()
                && ev["payload"]["text"]
                    .as_str()
                    .is_some_and(|t| t.contains("已销假") && t.contains("手动销假"))
        }),
        "{events:?}"
    );
}

#[tokio::test]
async fn assign_now_rejects_vacation_member_without_waking_or_steering() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let team = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "休假转向组",
                "autoWorktree": false,
                "notifyLeader": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "休假成员", "agent": "agy"},
                    {"displayName": "收尾成员", "agent": "agy"}
                ]
            })),
        )
        .await;
    let id = team["id"].as_str().unwrap();
    let leader = backend
        .wake(id, team["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let dormant = team["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let busy_member = backend
        .wake(id, team["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let base = backend.command_base();

    // 1. 待啟動（尚未喚醒）成員開啟休假後，team assign --now 必須拒絕且不喚醒。
    backend
        .ok(
            "POST",
            &format!("/teams/{id}/members/{dormant}/vacation"),
            Some(json!({ "until": null })),
        )
        .await;
    let (ok, text) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 休假成员 --title '紧急更正' --now --prompt '不应唤醒'"
            ),
        )
        .await;
    assert!(!ok, "{text}");
    assert!(text.contains("休假中（需手动销假）"), "{text}");
    assert!(text.contains("请改派其他成员"), "{text}");
    assert_eq!(backend.member_sessions(id).await[1], dormant);
    assert!(backend.tasks(id).await.is_empty());

    // 2. 正在工作中的成員開啟休假（不打斷收尾），team assign --now 仍須拒絕且不得直接寫入 CLI。
    let dir = backend.data.path().join("statusline");
    std::fs::create_dir_all(&dir).unwrap();
    let status_path = dir.join(format!("{busy_member}.json"));
    let status_tmp = dir.join("status.tmp");
    let conversation = uuid::Uuid::new_v4().to_string();
    std::fs::write(
        &status_tmp,
        json!({
            "at": tap_code_server::storage::now(),
            "product": "antigravity",
            "conversation_id": conversation,
            "agent_state": "working",
            "tool_confirmation_pending": false,
        })
        .to_string(),
    )
    .unwrap();
    std::fs::rename(&status_tmp, &status_path).unwrap();
    let started = Instant::now();
    while backend.session(&busy_member).await["cli"]["state"] != "busy" {
        assert!(
            started.elapsed() < Duration::from_secs(15),
            "成员未进入工作中"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend
        .ok(
            "POST",
            &format!("/teams/{id}/members/{busy_member}/vacation"),
            Some(json!({ "until": null })),
        )
        .await;
    let (ok, text) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 收尾成员 --title '不应转向' --now --prompt 'vacation-steer-blocked'"),
        )
        .await;
    assert!(!ok, "{text}");
    assert!(text.contains("休假中（需手动销假）"), "{text}");
    assert!(text.contains("请改派其他成员"), "{text}");
    assert!(backend.queued(&busy_member).await.is_empty());
    assert!(backend.tasks(id).await.is_empty());
    let root = backend.data.path().join("replay").join(&busy_member);
    let journal =
        tap_code_server::replay::Journal::closed(&root, 1024 * 1024, 8 * 1024 * 1024).unwrap();
    let output = String::from_utf8_lossy(
        &journal
            .after(0)
            .frames
            .into_iter()
            .flat_map(|frame| frame.data)
            .collect::<Vec<_>>(),
    )
    .into_owned();
    assert!(!output.contains("vacation-steer-blocked"), "{output}");
}

type LeaderControlWs =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn call_team_api_as(
    address: &str,
    token: &str,
    method: &str,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let client = reqwest::Client::new();
    let url = format!("http://{address}/api/v1{path}");
    let req = match method {
        "GET" => client.get(url),
        "POST" => client.post(url),
        other => panic!("{other}"),
    };
    let mut req = req.bearer_auth(token);
    if let Some(body) = body {
        req = req
            .header("content-type", "application/json")
            .body(body.to_string());
    }
    let resp = req.send().await.unwrap();
    let status = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap();
    let val = serde_json::from_slice::<Value>(&bytes)
        .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into_owned()));
    (status, val)
}

async fn clear_session_queue(backend: &Backend, session: &str) {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let items = backend.session(session).await["queue"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if items.is_empty() {
            return;
        }
        let mut busy = false;
        for item in items {
            let qid = item["id"].as_str().unwrap();
            let (status, value) = backend
                .call("DELETE", &format!("/sessions/{session}/queue/{qid}"), None)
                .await;
            match status {
                200..=299 | 404 => {}
                409 => busy = true,
                _ => panic!("DELETE /sessions/{session}/queue/{qid}：{status} {value}"),
            }
        }
        if !busy
            && backend.session(session).await["queue"]
                .as_array()
                .is_none_or(Vec::is_empty)
        {
            return;
        }
        assert!(Instant::now() < deadline, "无法清空会话队列：{session}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

pub(crate) async fn attach_leader_stream(
    address: &str,
    leader: &str,
    token: &str,
    page: &str,
    owner: &str,
) -> (LeaderControlWs, String, Value) {
    use tokio_tungstenite::tungstenite::Message;

    let (mut ws, _) =
        tokio_tungstenite::connect_async(format!("ws://{address}/api/v1/sessions/{leader}/stream"))
            .await
            .unwrap();
    ws.send(Message::Text(
        json!({
            "type": "auth",
            "token": token,
            "after": 0,
            "page": page,
            "ownerKey": owner,
        })
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    let mut att_id = None;
    let mut ctrl = None;
    common::until_json(&mut ws, "status", |val| match val["type"].as_str() {
        Some("attached") => {
            att_id = val["attachmentId"].as_str().map(str::to_string);
            false
        }
        Some("control") => {
            ctrl = Some(val.clone());
            false
        }
        Some("status") => true,
        _ => false,
    })
    .await;
    (
        ws,
        att_id.expect("missing attachmentId"),
        ctrl.expect("missing control"),
    )
}

pub(crate) async fn wait_leader_control(ws: &mut LeaderControlWs, want_mine: bool) -> Value {
    common::until_match(ws, "control", |val| {
        val["mine"].as_bool() == Some(want_mine)
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn leader_messages_enforce_input_control_while_members_and_auto_notices_pass() {
    use tokio_tungstenite::tungstenite::Message;

    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    // 建立第二把訪問憑據，代表另一台裝置。
    let dir = backend.data.path().to_str().unwrap().to_string();
    let created = Command::new(SERVER)
        .args(["--data-dir", &dir, "token", "create"])
        .output()
        .unwrap();
    let second_token: Value = serde_json::from_slice(&created.stdout).unwrap();
    let second_token = second_token["token"].as_str().unwrap().to_string();

    // `/info` 宣告 capabilities.teamLeaderControl = true。
    let info = backend.ok("GET", "/info", None).await;
    assert_eq!(info["capabilities"]["teamLeaderControl"], json!(true));

    let project = backend.project_id().await;
    let created_team = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "统筹输入权组",
                "autoWorktree": false,
                "members": [
                    { "displayName": "统筹", "agent": "claude" },
                    { "displayName": "成员", "agent": "claude" },
                ],
            })),
        )
        .await;
    let team = created_team["id"].as_str().unwrap().to_string();
    let msg_path = format!("/teams/{team}/messages");

    // 1. 統籌尚未啟動（pending:）時，首則需求正常喚醒並投遞。
    let first = backend
        .ok(
            "POST",
            &msg_path,
            Some(json!({ "text": "首个需求：拆分任务" })),
        )
        .await;
    let leader = first["targetSessionId"].as_str().unwrap().to_string();
    assert!(!leader.starts_with("pending:"));
    backend
        .send_user_message(&leader, "首个需求：拆分任务")
        .await;
    clear_session_queue(&backend, &leader).await;

    // 2. 尚無裝置持有輸入權時：不帶識別的舊請求放行；帶識別但尚未 acquire 的連線回 409 Unclaimed。
    let (mut ws_a, att_a, ctrl_a) = attach_leader_stream(
        &backend.address,
        &leader,
        &backend.token,
        "page_a",
        "owner_a",
    )
    .await;
    assert_eq!(ctrl_a["mine"], json!(false));
    let (status, err) = call_team_api_as(
        &backend.address,
        &backend.token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "尚未取得输入权就发送",
            "page": "page_a",
            "ownerKey": "owner_a",
        })),
    )
    .await;
    assert_eq!(status, 409, "{err}");
    assert_eq!(
        err["error"],
        json!("当前设备尚未取得输入权，请先切换到这台")
    );
    assert!(backend.queued(&leader).await.is_empty());

    let (status, ok_legacy) = call_team_api_as(
        &backend.address,
        &backend.token,
        "POST",
        &msg_path,
        Some(json!({ "text": "旧客户端在无人持有时发送" })),
    )
    .await;
    assert_eq!(status, 200, "{ok_legacy}");
    clear_session_queue(&backend, &leader).await;

    // 3. 裝置 A 取得輸入權後，裝置 B 連上成為觀看端。
    ws_a.send(Message::Text(
        json!({ "type": "acquire" }).to_string().into(),
    ))
    .await
    .unwrap();
    wait_leader_control(&mut ws_a, true).await;

    let (mut ws_b, _att_b, ctrl_b) = attach_leader_stream(
        &backend.address,
        &leader,
        &second_token,
        "page_b",
        "owner_b",
    )
    .await;
    assert_eq!(ctrl_b["mine"], json!(false));
    assert_eq!(ctrl_b["occupied"], json!(true));

    // 裝置 B 送給統籌：回 409 Occupied，不寫入佇列或時間線。
    let before_seq = backend.ok("GET", &format!("/teams/{team}"), None).await["lastSeq"]
        .as_i64()
        .unwrap();
    let (status, err) = call_team_api_as(
        &backend.address,
        &second_token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "无输入权设备发给统筹",
            "page": "page_b",
            "ownerKey": "owner_b",
        })),
    )
    .await;
    assert_eq!(status, 409, "{err}");
    assert_eq!(err["error"], json!("输入权属于其他设备，请先切换到这台"));
    assert!(backend.queued(&leader).await.is_empty());
    assert_eq!(
        backend.ok("GET", &format!("/teams/{team}"), None).await["lastSeq"],
        json!(before_seq)
    );

    // 同憑據另一分頁即使抄上裝置清單裡公開的 `attachmentId`，因不具備私密 `page` 與 `ownerKey`，仍被拒絕。
    let (status, err) = call_team_api_as(
        &backend.address,
        &backend.token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "同凭据另一分页冒用公开连接号",
            "attachmentId": att_a,
            "page": "page_a_other_tab",
            "ownerKey": "owner_a",
        })),
    )
    .await;
    assert_eq!(status, 409, "{err}");
    assert_eq!(err["error"], json!("输入权属于其他设备，请先切换到这台"));

    // 舊請求不帶識別，在裝置 A 持有輸入權時同樣被拒絕。
    let (status, err) = call_team_api_as(
        &backend.address,
        &second_token,
        "POST",
        &msg_path,
        Some(json!({ "text": "旧客户端在别台持有时发给统筹" })),
    )
    .await;
    assert_eq!(status, 409, "{err}");
    assert_eq!(err["error"], json!("输入权属于其他设备，请先切换到这台"));

    // 4. 裝置 A（持有者，憑私密 `page` 與 `ownerKey`）送給統籌：成功。
    let (status, sent_a) = call_team_api_as(
        &backend.address,
        &backend.token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "持有输入权设备发给统筹",
            "page": "page_a",
            "ownerKey": "owner_a",
        })),
    )
    .await;
    assert_eq!(status, 200, "{sent_a}");
    assert_eq!(backend.queued(&leader).await.len(), 1);
    clear_session_queue(&backend, &leader).await;

    // 5. 送給一般成員不在這次限制範圍：裝置 B 沒有統籌輸入權，仍可送給 `@成员`。
    let (status, to_worker) = call_team_api_as(
        &backend.address,
        &second_token,
        "POST",
        &msg_path,
        Some(json!({ "text": "@成员 请先检查构建配置" })),
    )
    .await;
    assert_eq!(status, 200, "{to_worker}");
    let worker = to_worker["targetSessionId"].as_str().unwrap().to_string();
    assert_ne!(worker, leader);
    clear_session_queue(&backend, &worker).await;

    // 6. 自動通知與評價請求不受統籌輸入權影響（此時輸入權仍在裝置 A，甚至由裝置 B 發起評價請求）。
    let base = backend.command_base();
    let t1 = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "验证自动通知", "assigneeSessionId": worker })),
        )
        .await;
    let t2 = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "验证评价请求", "assigneeSessionId": worker })),
        )
        .await;
    let worker_q = backend.session(&worker).await["queue"]
        .as_array()
        .unwrap()
        .clone();
    for item in worker_q {
        let qid = item["id"].as_str().unwrap();
        backend
            .ok(
                "POST",
                &format!("/sessions/{worker}/queue/{qid}/send"),
                None,
            )
            .await;
    }
    let (ok, out) = backend
        .run(
            &worker,
            &format!(
                "{base} team report --task {} --status blocked --summary 缺少测试凭证",
                t1["code"].as_str().unwrap()
            ),
        )
        .await;
    assert!(ok, "{out}");
    let notice_wait = Instant::now();
    while backend.notices(&leader).await.is_empty() {
        assert!(
            notice_wait.elapsed() < Duration::from_secs(20),
            "统筹未收到自动进展通知：{:?}",
            backend.queued(&leader).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    clear_session_queue(&backend, &leader).await;

    let (ok, out) = backend
        .run(
            &worker,
            &format!(
                "{base} team report --task {} --status done --commit 无 --changes 已完成构建检查 --verification 构建检查通过 --notes 无",
                t2["code"].as_str().unwrap()
            ),
        )
        .await;
    assert!(ok, "{out}");
    let (status, review_resp) = call_team_api_as(
        &backend.address,
        &second_token,
        "POST",
        &format!("/teams/{team}/reviews/request"),
        Some(json!({ "members": [worker] })),
    )
    .await;
    assert_eq!(status, 200, "{review_resp}");
    assert_eq!(review_resp["requestedMembers"], json!([worker]));
    assert!(
        backend
            .queued(&leader)
            .await
            .iter()
            .any(|t| t.contains("用户请求评价成员")),
        "统筹未收到评价请求"
    );
    clear_session_queue(&backend, &leader).await;

    // 7. 裝置 B 在串流送出 takeover 接管輸入權後：裝置 B 能送給統籌，裝置 A 改回 409。
    ws_b.send(Message::Text(
        json!({ "type": "takeover" }).to_string().into(),
    ))
    .await
    .unwrap();
    wait_leader_control(&mut ws_b, true).await;
    wait_leader_control(&mut ws_a, false).await;

    let (status, _) = call_team_api_as(
        &backend.address,
        &backend.token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "被接管后的原设备发送",
            "page": "page_a",
            "ownerKey": "owner_a",
        })),
    )
    .await;
    assert_eq!(status, 409);

    let (status, ok_b) = call_team_api_as(
        &backend.address,
        &second_token,
        "POST",
        &msg_path,
        Some(json!({
            "text": "接管输入权后的设备发送",
            "page": "page_b",
            "ownerKey": "owner_b",
        })),
    )
    .await;
    assert_eq!(status, 200, "{ok_b}");
}

#[tokio::test]
async fn task_attempt_pty_echo_without_a_native_user_is_not_pickup() {
    use std::{fs, io::Write};

    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let detail = backend.ok("POST", "/teams", Some(json!({
        "projectId":project,"name":"接手记录","autoWorktree":false,"notifyLeader":false,
        "members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"agy"}]
    }))).await;
    let team = detail["id"].as_str().unwrap();
    let leader = backend
        .wake(team, detail["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let conversation = uuid::Uuid::new_v4().to_string();
    let record = backend
        .commands
        .path()
        .join(".gemini/antigravity-cli/brain")
        .join(&conversation)
        .join(".system_generated/logs/transcript_full.jsonl");
    let dir = backend.data.path().join("statusline");
    fs::create_dir_all(&dir).unwrap();
    // 以暫存檔原子替換狀態檔，避免後端輪詢或寫前游標讀取到截斷中的空檔。
    let write_statusline = |conv_id: &str| {
        let target = dir.join(format!("{worker}.json"));
        let tmp = dir.join(format!("{worker}.json.tmp"));
        fs::write(
            &tmp,
            json!({
                "at": tap_code_server::storage::now(),
                "product": "antigravity",
                "conversation_id": conv_id,
                "agent_state": "idle"
            })
            .to_string(),
        )
        .unwrap();
        fs::rename(&tmp, &target).unwrap();
    };
    write_statusline("");
    let status_command = format!("{} team status --json", backend.command_base());
    let tasks_path = format!("/teams/{team}/tasks");
    let replay = || -> Result<String, String> {
        let root = backend.data.path().join("replay").join(&worker);
        let journal = tap_code_server::replay::Journal::closed(&root, 1024 * 1024, 8 * 1024 * 1024)
            .map_err(|error| error.to_string())?;
        Ok(String::from_utf8_lossy(
            &journal
                .after(0)
                .frames
                .into_iter()
                .flat_map(|frame| frame.data)
                .collect::<Vec<_>>(),
        )
        .into_owned())
    };
    let mut sent = Vec::new();
    for (echo, title) in [(true, "echo-task-marker"), (false, "silent-task-marker")] {
        let (ok, out) = backend
            .run(&worker, if echo { "stty echo" } else { "stty -echo" })
            .await;
        assert!(ok, "{out}");
        let task = backend
            .ok(
                "POST",
                &tasks_path,
                Some(json!({"assigneeSessionId":worker,"title":title})),
            )
            .await;
        let start = Instant::now();
        let observed = loop {
            let (ok, out) = backend.run(&leader, &status_command).await;
            assert!(ok, "{out}");
            let status: Value = serde_json::from_str(&out).unwrap();
            let saved = status["tasks"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == task["id"])
                .unwrap();
            if saved["attempt"]["writeState"] == "written" {
                break saved.clone();
            }
            assert!(start.elapsed() < Duration::from_secs(30), "{saved}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        assert_eq!(observed["status"], "running");
        assert!(observed["deliveredAt"].is_u64());
        assert!(observed["attempt"]["conversationId"].is_null());
        assert_eq!(observed["attempt"]["beforeCursor"], 0);
        assert_eq!(observed["attempt"]["pickupState"], "unconfirmed");
        if echo {
            // 保管程序將 PTY 回顯送回主程序並分三次 write 寫入磁碟分段檔，與 SQLite 寫入收據非同步；
            // 輪詢等到完整回顯落盤後，再次確認回顯不會被算成已接手。
            let echo_start = Instant::now();
            loop {
                if let Ok(text) = replay() {
                    if text.contains(title) {
                        break;
                    }
                }
                assert!(
                    echo_start.elapsed() < Duration::from_secs(30),
                    "等待终端回显写入回放超时（{title}）：{:?}",
                    replay()
                );
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            let (ok, out) = backend.run(&leader, &status_command).await;
            assert!(ok, "{out}");
            let after_echo: Value = serde_json::from_str(&out).unwrap();
            let saved = after_echo["tasks"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["id"] == task["id"])
                .unwrap();
            assert_eq!(saved["attempt"]["pickupState"], "unconfirmed");
        } else {
            let (ok, out) = backend.run(&worker, "true").await;
            assert!(ok, "{out}");
            let read_start = Instant::now();
            let text = loop {
                match replay() {
                    Ok(text) => break text,
                    Err(error) => {
                        assert!(
                            read_start.elapsed() < Duration::from_secs(30),
                            "读取回放失败：{error}"
                        );
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            };
            assert!(!text.contains(title));
        }
        sent.push(observed);
    }

    // 首次寫入時連目錄都還不存在；終端回顯只有顯示，原生紀錄建立後才有證據。
    let task = &sent[0];
    assert!(!record.exists());
    assert_eq!(task["attempt"]["beforeCursor"], 0);
    let second = task["attempt"]["writeStartedAt"].as_i64().unwrap() / 1000;
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    // 固定為該秒內的第 450 毫秒，連剛好按整秒送出的測試也能重現。
    db.execute(
        "UPDATE team_task_attempts SET write_started_at=?2 WHERE id=?1",
        rusqlite::params![
            task["attempt"]["attemptId"].as_str().unwrap(),
            second * 1000 + 450
        ],
    )
    .unwrap();
    let timestamp = |sec| jiff::Timestamp::from_second(sec).unwrap().to_string();
    let content = format!(
        "<USER_REQUEST>\n[团队任务 {}] {}\n</USER_REQUEST>",
        task["code"].as_str().unwrap(),
        task["title"].as_str().unwrap()
    );
    fs::create_dir_all(record.parent().unwrap()).unwrap();
    {
        let mut native = fs::File::create(&record).unwrap();
        let line = format!(
            "{}\n",
            json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": timestamp(second),
                "content": content
            })
        );
        native.write_all(line.as_bytes()).unwrap();
        native.sync_all().unwrap();
    }
    write_statusline(&conversation);
    let start = Instant::now();
    loop {
        let (ok, out) = backend.run(&leader, &status_command).await;
        assert!(ok, "{out}");
        let status: Value = serde_json::from_str(&out).unwrap();
        let rows = status["tasks"].as_array().unwrap();
        assert_eq!(rows[1]["attempt"]["pickupState"], "unconfirmed");
        if rows[0]["attempt"]["pickupState"] == "confirmed" {
            assert_eq!(rows[0]["attempt"]["eventAt"], second * 1000);
            assert_eq!(rows[0]["attempt"]["conversationId"], conversation);
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{rows:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(&worker).await;
    backend.end(&leader).await;
}

#[tokio::test]
async fn watchdog_actions_require_current_evidence_and_never_resend_automatically() {
    let backend = Backend::with_fake_shell();
    let (team, leader, worker) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let worker = backend.wake(&team, &worker).await;
    let path = format!("/teams/{team}");
    assert_eq!(
        backend.ok("GET", "/info", None).await["capabilities"]["teamWatchdog"],
        true
    );
    let (status, invalid) = backend
        .call("PATCH", &path, Some(json!({"watchdogProfile":null})))
        .await;
    assert_eq!(
        (status, invalid["code"].as_str()),
        (400, Some("invalid_watchdog_profile"))
    );
    let settings = backend
        .ok("PATCH", &path, Some(json!({"watchdogProfile":"relaxed"})))
        .await;
    assert_eq!(settings["watchdogProfile"], "relaxed");
    assert_eq!(settings["watchdog"]["pendingLeaderNotices"], 0);
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(
                json!({"assigneeSessionId":worker,"title":"有待确认的工作","prompt":"保留原要求"}),
            ),
        )
        .await;
    let task_id = task["id"].as_str().unwrap();
    let base = format!("{path}/tasks/{task_id}/watchdog");
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let (attempt, queue): (String, String) = db
        .query_row(
            "SELECT id,queue_id FROM team_task_attempts WHERE task_id=?1",
            [task_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    db.execute("UPDATE team_task_attempts SET write_state='partial',write_started_at=queued_at,write_finished_at=queued_at+1 WHERE id=?1",[&attempt]).unwrap();
    let start = Instant::now();
    let attention = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["tasks"][0]["attention"]["kind"] == "sendFailed" {
            assert_eq!(view["stats"]["attentionTasks"], 1);
            assert_eq!(
                view["members"][1]["attention"],
                view["tasks"][0]["attention"]
            );
            break view["tasks"][0]["attention"].clone();
        }
        assert!(start.elapsed() < Duration::from_secs(10), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(
        backend.session(&worker).await["queue"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(backend.session(&worker).await["queue"][0]["id"], queue);
    assert!(backend.queued(&leader).await.is_empty());
    let request = |request_id: &str| json!({"attemptId":attempt,"incidentId":attention["id"],"requestId":request_id});
    let missing = format!(
        "{base}/last-reply?attemptId={attempt}&incidentId={}",
        attention["id"].as_str().unwrap()
    );
    let (status, reply) = backend.call("GET", &missing, None).await;
    assert_eq!(
        (status, reply["code"].as_str()),
        (404, Some("reply_not_found"))
    );
    let now = tap_code_server::storage::now();
    let reply_text = "测".repeat(4100);
    db.execute("INSERT INTO team_watchdog_work (attempt_id,team_id,progress_at,reply_key) VALUES (?1,?2,?3,'ours')",
        rusqlite::params![attempt,team,now]).unwrap();
    for (key, text, at) in [
        ("ours", reply_text.as_str(), now),
        ("unrelated", "另一张任务的回复", now + 1),
    ] {
        db.execute("INSERT INTO team_events(team_id,kind,session_id,payload_json,created_at) VALUES(?1,'reply',?2,?3,?4)",
            rusqlite::params![team,worker,json!({"key":key,"at":at,"text":text}).to_string(),at]).unwrap();
    }
    let start = Instant::now();
    loop {
        let (status, reply) = backend.call("GET", &missing, None).await;
        if status == 200 {
            assert_eq!(reply["replyKey"], "ours");
            assert_eq!(reply["truncated"], true);
            assert_eq!(reply["text"].as_str().unwrap().chars().count(), 4000);
            break;
        }
        assert_eq!(status, 404, "{reply}");
        assert!(start.elapsed() < Duration::from_secs(10), "{reply}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let remind = backend
        .ok("POST", &format!("{base}/remind"), Some(request("remind")))
        .await;
    assert_eq!(remind["attemptId"], attempt);
    assert_eq!(
        remind,
        backend
            .ok("POST", &format!("{base}/remind"), Some(request("remind")))
            .await
    );
    let (status, pending) = backend
        .call(
            "POST",
            &format!("{base}/remind"),
            Some(request("different")),
        )
        .await;
    assert_eq!(
        (status, pending["code"].as_str()),
        (409, Some("reminder_pending"))
    );
    let mut resend = request("resend");
    resend["confirmPossibleDuplicate"] = json!(false);
    let (status, failure) = backend
        .call("POST", &format!("{base}/resend"), Some(resend.clone()))
        .await;
    assert_eq!(
        (status, failure["code"].as_str()),
        (409, Some("confirmation_required"))
    );
    resend["confirmPossibleDuplicate"] = json!(true);
    let replay = backend
        .ok("POST", &format!("{base}/resend"), Some(resend.clone()))
        .await;
    assert_ne!(replay["attemptId"], attempt);
    assert_eq!(
        replay,
        backend
            .ok("POST", &format!("{base}/resend"), Some(resend))
            .await
    );
    let (status, stale) = backend
        .call("POST", &format!("{base}/remind"), Some(request("stale")))
        .await;
    assert_eq!(
        (status, stale["code"].as_str()),
        (409, Some("stale_attempt"))
    );
    let (status, conflict) = backend
        .call("POST", &format!("{base}/remind"), Some(request("resend")))
        .await;
    assert_eq!(
        (status, conflict["code"].as_str()),
        (409, Some("request_conflict"))
    );
    let items = backend.session(&worker).await["queue"]
        .as_array()
        .unwrap()
        .clone();
    assert!(items.iter().all(|item| item["id"] != queue));
    assert!(items.iter().any(|item| item["id"] == replay["queueId"]
        && item["text"].as_str().unwrap().contains("保留原要求")));

    let new_attempt = replay["attemptId"].as_str().unwrap();
    db.execute("UPDATE team_task_attempts SET write_state='failed',write_finished_at=queued_at+1 WHERE id=?1",[new_attempt]).unwrap();
    let start = Instant::now();
    let second = loop {
        let t = backend.ok("GET", &path, None).await["tasks"][0].clone();
        if t["attention"]["attemptId"] == new_attempt {
            break t["attention"].clone();
        }
        assert!(start.elapsed() < Duration::from_secs(10), "{t}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let move_request = json!({"attemptId":new_attempt,"incidentId":second["id"],"requestId":"move","assigneeSessionId":leader,"note":"核对旧记录"});
    let moved = backend
        .ok("POST", &format!("{base}/reassign"), Some(move_request))
        .await;
    assert_eq!(moved["assigneeSessionId"], leader);
    assert_ne!(moved["attemptId"], new_attempt);
    assert!(backend.session(&worker).await["queue"]
        .as_array()
        .unwrap()
        .iter()
        .all(|item| item["id"] != replay["queueId"]));
    assert!(backend
        .queued(&leader)
        .await
        .iter()
        .any(|text| text.contains("核对旧记录")));
}

fn seed_leader_term(
    backend: &Backend,
    team: &str,
    primary: &str,
    deputy: &str,
) -> rusqlite::Connection {
    let mut db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let tx = db.transaction().unwrap();
    tx.execute(
        "UPDATE team_members SET role='acting_leader' WHERE team_id=?1 AND session_id=?2",
        rusqlite::params![team, deputy],
    )
    .unwrap();
    tx.execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at,started_at)
        VALUES(?1,?1,?2,?3,'active',?3,1,'start',?4,?4)", rusqlite::params![team,primary,deputy,tap_code_server::storage::now()]).unwrap();
    tx.commit().unwrap();
    db
}

#[tokio::test]
async fn legacy_leader_queue_and_report_still_work_after_archive() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"旧队列","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"claude"},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let messages = format!("{path}/messages");
    let first = backend
        .ok("POST", &messages, Some(json!({"text":"归档前排队"})))
        .await;
    let leader = first["targetSessionId"].as_str().unwrap();
    let review = backend
        .ok("POST", &format!("{path}/reviews/request"), None)
        .await;
    let session = backend.session(leader).await;
    let review_item = session["queue"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["teamNotice"]["payload"]["reviewRequestId"] == review["requestId"])
        .unwrap();
    assert_eq!(review_item["leaderRoute"]["epoch"], 0);
    let review_queue = review_item["id"].as_str().unwrap();
    backend.archive(team, false).await;
    backend.send_user_message(leader, "归档前排队").await;
    backend
        .ok(
            "POST",
            &format!("/sessions/{leader}/queue/{review_queue}/send"),
            None,
        )
        .await;
    let detail = backend.ok("GET", &path, None).await;
    assert!(detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .any(|event| event["sessionId"] == leader
            && event["payload"]["queueId"] == review_queue
            && event["payload"]["deliveredAt"].is_u64()));
    let report = backend
        .ok(
            "POST",
            &format!("{path}/report"),
            Some(json!({"sessionId":leader,"summary":"归档后的汇报"})),
        )
        .await;
    assert_eq!(report["sessionId"], leader);
    backend
        .ok("POST", &messages, Some(json!({"text":"歸檔後仍可入列"})))
        .await;
    backend.send_user_message(leader, "歸檔後仍可入列").await;
    backend.end(leader).await;
}

#[tokio::test]
async fn legacy_leader_queue_survives_team_deletion() {
    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"删除队列","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"claude"},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let first = backend
        .ok(
            "POST",
            &format!("{path}/messages"),
            Some(json!({"text":"删除团队后发送"})),
        )
        .await;
    let leader = first["targetSessionId"].as_str().unwrap();
    backend
        .ok("POST", &format!("{path}/reviews/request"), None)
        .await;
    let review_queue = backend.session(leader).await["queue"]
        .as_array()
        .unwrap()
        .iter()
        .find_map(|item| {
            item["teamNotice"]["payload"]["reviewRequestId"]
                .is_string()
                .then(|| item["id"].as_str().unwrap().to_string())
        })
        .unwrap();
    // 刪除專案也會結束會話；只刪測試團隊，重現仍有會話可寫的交錯。
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    db.execute("DELETE FROM teams WHERE id=?1", [team]).unwrap();
    backend.send_user_message(leader, "删除团队后发送").await;
    backend
        .ok(
            "POST",
            &format!("/sessions/{leader}/queue/{review_queue}/send"),
            None,
        )
        .await;
    assert!(backend.queued(leader).await.is_empty());
    assert!(!db.query_row("SELECT EXISTS(SELECT 1 FROM team_events WHERE team_id=?1 AND json_extract(payload_json,'$.queueId')=?2)",rusqlite::params![team,review_queue],|row|row.get::<_,bool>(0)).unwrap());
    backend.end(leader).await;
}

async fn acting_leadership_fixture() -> (
    Backend,
    String,
    String,
    String,
    String,
    rusqlite::Connection,
) {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({"projectId":project,"name":"守衛","autoWorktree":false,"notifyLeader":false,
        "members":[{"displayName":"原统筹","agent":"shell"},{"displayName":"成员","agent":"shell"},{"displayName":"临时统筹","agent":"agy"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let primary = created["members"][0]["sessionId"].as_str().unwrap();
    let worker = backend
        .wake(team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let deputy = backend
        .wake(team, created["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let db = seed_leader_term(&backend, team, primary, &deputy);
    (backend, team.into(), primary.into(), worker, deputy, db)
}

#[tokio::test]
async fn an_explicit_team_message_cannot_wake_an_off_duty_leadership_seat() {
    let (backend, team, primary, worker, deputy, db) = acting_leadership_fixture().await;
    let path = format!("/teams/{team}");
    for body in [
        json!({"text":"指定原席","targetSessionId":primary}),
        json!({"text":"@原统筹 指定原席"}),
    ] {
        let bad = backend
            .call("POST", &format!("{path}/messages"), Some(body))
            .await;
        assert_eq!(bad, (409, json!({"error":"统筹休假中"})), "{bad:?}");
    }
    let view = backend.ok("GET", &path, None).await;
    assert_eq!(view["members"][0]["sessionId"], primary);
    assert_eq!(view["members"][0]["status"], "standby");

    db.execute(
        "UPDATE team_leader_terms SET phase='returning',effective_holder_id=NULL WHERE team_id=?1",
        [&team],
    )
    .unwrap();
    let bad = backend.call("POST", &format!("{path}/messages"), Some(json!({"text":"@临时统筹 不应投递","page":"active_page","ownerKey":"active_device"}))).await;
    assert_eq!(bad, (409, json!({"error":"该统筹不在当值"})), "{bad:?}");
    backend.end(&worker).await;
    backend.end(&deputy).await;
}

#[tokio::test]
async fn acting_leadership_guards_rest_reports_and_watchdog_actions() {
    use tokio_tungstenite::tungstenite::Message;
    let (backend, team, primary, worker, deputy, db) = acting_leadership_fixture().await;
    let path = format!("/teams/{team}");
    let mut control = attach_leader_stream(
        &backend.address,
        &deputy,
        &backend.token,
        "active_page",
        "active_device",
    )
    .await
    .0;
    control
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    wait_leader_control(&mut control, true).await;
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"待核对"})),
        )
        .await;
    let task_id = task["id"].as_str().unwrap();
    let report = |session: &str, page: &str, owner: &str| json!({"sessionId":session,"taskId":task_id,"summary":"核对进度","status":"running","page":page,"ownerKey":owner});
    let report_path = format!("{path}/report");
    let bad = backend
        .call(
            "POST",
            &report_path,
            Some(report(&primary, "active_page", "active_device")),
        )
        .await;
    assert_eq!(bad.0, 400, "{bad:?}");
    let bad = backend
        .call(
            "POST",
            &report_path,
            Some(report(&deputy, "other_page", "other_device")),
        )
        .await;
    assert_eq!(bad.0, 409, "{bad:?}");
    assert_eq!(backend.tasks(&team).await[0]["status"], "pending");
    let done = backend
        .ok(
            "POST",
            &report_path,
            Some(report(&deputy, "active_page", "active_device")),
        )
        .await;
    assert_eq!(done["sessionId"], deputy);

    db.execute("UPDATE team_task_attempts SET write_state='failed',write_finished_at=queued_at+1 WHERE task_id=?1", [task_id]).unwrap();
    let incident = wait_send_failed_attention(&backend, &path, task_id).await;
    let action = |key: &str, assignee: &str| json!({"requestId":key,"incidentId":incident["id"],"attemptId":incident["attemptId"],"assigneeSessionId":assignee});
    for (key, session, code) in [
        ("primary", primary.as_str(), "assignee_unavailable"),
        ("deputy", deputy.as_str(), "invalid_assignee"),
    ] {
        let (status, outcome) = backend
            .call(
                "POST",
                &format!("{path}/tasks/{task_id}/watchdog/reassign"),
                Some(action(key, session)),
            )
            .await;
        assert_eq!(
            (status, outcome["code"].as_str()),
            (if key == "primary" { 409 } else { 400 }, Some(code)),
            "{outcome}"
        );
    }

    // 用資料庫建立代理持有的既有任務，測提醒入口的控制權，不開放把新任務轉派給代理。
    let deputy_task = "existing-deputy-task";
    db.execute("INSERT INTO team_tasks(id,team_id,code,assignee_session_id,title,status,created_at,updated_at,queue_id)
        VALUES(?1,?2,'T02',?3,'既有任务','pending',1,1,'old-queue')",rusqlite::params![deputy_task,team,deputy]).unwrap();
    db.execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,write_finished_at)
        VALUES('old-attempt',?1,?2,?3,'old-queue','assign','',1,'failed',2)",rusqlite::params![team,deputy_task,deputy]).unwrap();
    let incident = wait_send_failed_attention(&backend, &path, deputy_task).await;
    let remind = format!("{path}/tasks/{deputy_task}/watchdog/remind");
    let reminder = |page: &str, owner: &str| json!({"requestId":"remind","incidentId":incident["id"],"attemptId":incident["attemptId"],"page":page,"ownerKey":owner});
    let bad = backend
        .call(
            "POST",
            &remind,
            Some(reminder("other_page", "other_device")),
        )
        .await;
    assert_eq!(bad.0, 403, "{bad:?}");
    let reminder = backend
        .ok(
            "POST",
            &remind,
            Some(reminder("active_page", "active_device")),
        )
        .await;
    assert_eq!(reminder["attemptId"], incident["attemptId"]);

    drop(control);
    backend.end(&worker).await;
    backend.end(&deputy).await;
}

#[tokio::test]
async fn only_the_duty_deputy_contributes_to_waiting_approvals() {
    use std::fs;
    let (backend, team, _primary, worker, deputy, db) = acting_leadership_fixture().await;
    let path = format!("/teams/{team}");
    let dir = backend.data.path().join("statusline");
    fs::create_dir_all(&dir).unwrap();
    let file = dir.join(format!("{deputy}.json"));
    let staged = file.with_extension("tmp");
    fs::write(
        &staged,
        json!({"at":tap_code_server::storage::now(),"product":"antigravity",
        "conversation_id":uuid::Uuid::new_v4().to_string(),"tool_confirmation_pending":true})
        .to_string(),
    )
    .unwrap();
    fs::rename(staged, file).unwrap();
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["members"][2]["liveState"] == "waiting_approval" {
            assert_eq!(view["stats"]["waitingApprovals"], 1);
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(25), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    db.execute(
        "UPDATE team_leader_terms SET phase='returning',effective_holder_id=NULL WHERE team_id=?1",
        [&team],
    )
    .unwrap();
    assert_eq!(
        backend.ok("GET", &path, None).await["stats"]["waitingApprovals"],
        0
    );
    backend.end(&worker).await;
    backend.end(&deputy).await;
}

async fn wait_send_failed_attention(backend: &Backend, path: &str, id: &str) -> Value {
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", path, None).await;
        let task = view["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|task| task["id"] == id)
            .unwrap();
        if task["attention"]["kind"] == "sendFailed" {
            return task["attention"].clone();
        }
        assert!(start.elapsed() < Duration::from_secs(20), "{task}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn acting_leader_handles_team_commands_and_receives_team_messages() {
    use tokio_tungstenite::tungstenite::Message;

    let backend = Backend::with_fake_shell();
    backend.fake_cli("claude").await;
    git_repo(backend.project.path());
    let release = backend.commands.path().join("release-verification");
    std::fs::write(backend.project.path().join("tap-code.json"), json!({"verify":[
        {"name":"交接前验证","group":"handoff","command":format!("for i in $(seq 450); do if [ -f '{}' ]; then echo verified; exit 0; fi; sleep 0.1; done; exit 1",release.display())},
        {"name":"当值验证","group":"current","command":"echo acting-verified"}
    ]}).to_string()).unwrap();
    let project = backend.project_id().await;
    let created = backend.ok("POST", "/teams", Some(json!({
        "projectId":project,"name":"任期权限","autoWorktree":false,
        "members":[{"displayName":"原统筹","agent":"claude"},{"displayName":"成员","agent":"shell"},{"displayName":"临时统筹","agent":"claude"}]
    }))).await;
    let team = created["id"].as_str().unwrap().to_string();
    let member = |index: usize| created["members"][index]["sessionId"].as_str().unwrap();
    let leader = backend.wake(&team, member(0)).await;
    let worker = backend.wake(&team, member(1)).await;
    let deputy = backend.wake(&team, member(2)).await;
    let path = format!("/teams/{team}");
    let messages = format!("{path}/messages");
    let base = backend.command_base();

    let old = backend
        .ok("POST", &messages, Some(json!({"text":"原统筹的旧消息"})))
        .await;
    assert_eq!(old["targetSessionId"], leader);
    let stale_queue = backend.session(&leader).await["queue"][0]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title 原统筹派发"),
        )
        .await;
    assert!(ok, "{out}");
    let (ok, out) = backend
        .run(&leader, &format!("{base} team verify 交接前验证"))
        .await;
    assert!(ok, "{out}");
    let db = seed_leader_term(&backend, &team, &leader, &deputy);
    let detail = backend.ok("GET", &path, None).await;
    assert_eq!(detail["leadershipEpoch"], 1);
    assert_eq!(detail["primaryLeaderSessionId"], leader);
    assert_eq!(detail["effectiveLeaderSessionId"], deputy);
    assert_eq!(detail["leaderVacation"]["phase"], "active");
    assert_eq!(detail["actingLeader"]["termId"], team);
    assert_eq!(detail["actingLeader"]["sessionId"], deputy);
    assert!(detail["leaderHandoffDraft"].is_null());
    assert_eq!(detail["members"][0]["leadershipSeat"], "primary");
    assert_eq!(detail["members"][0]["isEffectiveLeader"], false);
    assert_eq!(detail["members"][0]["role"], "member");
    assert_eq!(detail["members"][2]["leadershipSeat"], "deputy");
    assert_eq!(detail["members"][2]["isEffectiveLeader"], true);
    assert_eq!(detail["members"][2]["role"], "leader");

    for session in [&leader, &worker] {
        for command in [
            "assign --to 成员 --title 禁止派发",
            "report --task T01 --status cancelled --summary 禁止取消",
            "review --to 成员 --score 90 --comment 禁止评价",
            "role --to 成员 --prompt 禁止更新",
        ] {
            let (ok, out) = backend
                .run(session, &format!("{base} team {command}"))
                .await;
            assert!(!ok && out.contains("只有统筹"), "{command}: {out}");
        }
    }
    let (ok, out) = backend
        .run(&leader, &format!("{base} team verify 当值验证"))
        .await;
    assert!(!ok && out.contains("当值统筹"), "{out}");
    let (ok, out) = backend
        .run(
            &deputy,
            &format!("{base} team assign --to 成员 --title 代理派发"),
        )
        .await;
    assert!(ok, "{out}");
    let (ok, out) = backend
        .run(
            &deputy,
            &format!("{base} team report --task T02 --status cancelled --summary 代理取消"),
        )
        .await;
    assert!(ok, "{out}");

    let first_stale = backend
        .call(
            "POST",
            &format!("/sessions/{leader}/queue/{stale_queue}/send"),
            None,
        )
        .await;
    assert!(
        first_stale.0 >= 400
            && first_stale.1["error"]
                .as_str()
                .unwrap()
                .contains("尚未写入"),
        "{first_stale:?}"
    );
    clear_session_queue(&backend, &leader).await;

    // 接管仍綁裝置與會話；代理會話不會接受另一個分頁冒用當值身分。
    let (mut input, _, _) = attach_leader_stream(
        &backend.address,
        &deputy,
        &backend.token,
        "deputy_page",
        "owner_a",
    )
    .await;
    input
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    wait_leader_control(&mut input, true).await;
    let denied = backend
        .call(
            "POST",
            &messages,
            Some(json!({"text":"错误设备","page":"another_page","ownerKey":"owner_b"})),
        )
        .await;
    assert_eq!(denied.0, 409, "{denied:?}");
    let new = backend
        .ok(
            "POST",
            &messages,
            Some(json!({"text":"发给当值统筹","page":"deputy_page","ownerKey":"owner_a"})),
        )
        .await;
    assert_eq!(new["targetSessionId"], deputy);
    let queued = backend.session(&deputy).await["queue"][0].clone();
    assert_eq!(queued["leaderRoute"]["epoch"], 1);
    db.execute(
        "UPDATE team_leader_terms SET epoch=2 WHERE team_id=?1",
        [&team],
    )
    .unwrap();
    let stale = backend
        .call(
            "POST",
            &format!(
                "/sessions/{deputy}/queue/{}/send",
                queued["id"].as_str().unwrap()
            ),
            None,
        )
        .await;
    assert!(
        stale.0 >= 400 && stale.1["error"].as_str().unwrap().contains("尚未写入"),
        "{stale:?}"
    );
    clear_session_queue(&backend, &deputy).await;
    drop(input);

    let review = backend
        .ok("POST", &format!("{path}/reviews/request"), None)
        .await;
    assert_eq!(review["requestedMembers"], json!([worker]));
    let queue = backend.session(&deputy).await["queue"].clone();
    let request = queue
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["teamNotice"]["payload"]["reviewRequestId"] == review["requestId"])
        .expect("代理应收到评价请求");
    let request_queue_id = request["id"].as_str().unwrap();
    backend
        .ok(
            "POST",
            &format!("/sessions/{deputy}/queue/{request_queue_id}/send"),
            None,
        )
        .await;
    let (ok, out) = backend
        .run(
            &deputy,
            &format!(
                "{base} team review --to 成员 --score 91 --comment 已核对 --request {}",
                review["requestId"].as_str().unwrap()
            ),
        )
        .await;
    assert!(ok, "{out}");
    clear_session_queue(&backend, &deputy).await;
    let (ok, out) = backend
        .run(
            &worker,
            &format!("{base} team report --task T01 --status blocked --summary 成员进展"),
        )
        .await;
    assert!(ok, "{out}");
    let (ok, out) = backend
        .run(&deputy, &format!("{base} team verify 当值验证"))
        .await;
    assert!(ok, "{out}");
    std::fs::write(&release, "").unwrap();

    let start = Instant::now();
    let result_kinds = |payload: &Value| {
        (
            payload["entries"].as_array().is_some_and(|entries| {
                entries.iter().any(|entry| entry["verifyJobId"].is_string())
            }),
            payload["entries"].as_array().is_some_and(|entries| {
                entries
                    .iter()
                    .any(|entry| entry["kind"] == "blocked" && entry["detail"] == "成员进展")
            }),
            payload["directVerification"] == true,
        )
    };
    loop {
        let detail = backend.ok("GET", &path, None).await;
        let mut seen = (false, false, false);
        for event in detail["events"].as_array().unwrap().iter().filter(|event| {
            event["sessionId"] == deputy && event["payload"]["deliveredAt"].is_u64()
        }) {
            let (verification, progress, direct) = result_kinds(&event["payload"]);
            seen.0 |= verification;
            seen.1 |= progress;
            seen.2 |= direct;
        }
        if seen == (true, true, true) {
            break;
        }
        let items = backend.session(&deputy).await["queue"].clone();
        for item in items.as_array().into_iter().flatten() {
            let (verification, progress, direct) = result_kinds(&item["teamNotice"]["payload"]);
            if (verification || progress || direct) && item["state"] == "pending" {
                let id = item["id"].as_str().unwrap();
                let (status, body) = backend
                    .call("POST", &format!("/sessions/{deputy}/queue/{id}/send"), None)
                    .await;
                assert!(matches!(status, 200 | 404 | 409), "{body}");
            }
        }
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "代理未收到合批验证、成员进展或直接验证结果：{seen:?}；{items}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(backend.queued(&leader).await.is_empty());
    let detail = backend.ok("GET", &path, None).await;
    assert!(detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .any(|event| event["seq"] == old["event"]["seq"] && event["sessionId"] == leader));
    let actors: Vec<_> = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|event| event["kind"] == "dispatch")
        .map(|event| &event["sessionId"])
        .collect();
    assert_eq!(actors, [&json!(leader), &json!(deputy)]);
    for session in [&leader, &worker, &deputy] {
        backend.end(session).await;
    }
}

#[tokio::test]
async fn a_leader_term_routes_watchdog_to_the_deputy_after_the_freeze() {
    use std::fs;
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let detail = backend.ok("POST", "/teams", Some(json!({
        "projectId":project,"name":"任期看守","autoWorktree":false,
        "members":[{"displayName":"原统筹","agent":"shell"},{"displayName":"成员","agent":"shell"},{"displayName":"临时统筹","agent":"agy"}]
    }))).await;
    let team = detail["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let leader = backend
        .wake(team, detail["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let deputy = backend
        .wake(team, detail["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let db = seed_leader_term(&backend, team, &leader, &deputy);
    db.execute(
        "UPDATE team_leader_terms SET phase='returning',effective_holder_id=NULL WHERE team_id=?1",
        [team],
    )
    .unwrap();
    let statusline = backend.data.path().join("statusline");
    fs::create_dir_all(&statusline).unwrap();
    fs::write(
        statusline.join(format!("{deputy}.json")),
        json!({"at":tap_code_server::storage::now(),"product":"antigravity",
        "conversation_id":uuid::Uuid::new_v4().to_string(),"agent_state":"idle"})
        .to_string(),
    )
    .unwrap();
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"可能只写入部分"})),
        )
        .await;
    db.execute("UPDATE team_task_attempts SET write_state='partial',write_started_at=queued_at,write_finished_at=queued_at+1 WHERE task_id=?1", [task["id"].as_str().unwrap()]).unwrap();
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["watchdog"]["pendingLeaderNotices"] == 1 {
            assert!(view["effectiveLeaderSessionId"].is_null());
            assert_eq!(view["actingLeader"]["sessionId"], deputy);
            assert_eq!(view["watchdog"]["leaderBlockReason"], "handoff");
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(20), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_ne!(
        backend
            .call(
                "POST",
                &format!("{path}/messages"),
                Some(json!({"text":"没有当值统筹时不能改投"}))
            )
            .await
            .0,
        200
    );
    assert!(backend.queued(&deputy).await.is_empty());
    assert!(backend.queued(&leader).await.is_empty());
    db.execute("UPDATE team_leader_terms SET phase='active',effective_holder_id=?2,epoch=2 WHERE team_id=?1", rusqlite::params![team,deputy]).unwrap();
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", &path, None).await;
        if let Some(event) = view["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|event| event["payload"]["watchdog"] == true)
        {
            assert_eq!(event["sessionId"], deputy);
            assert_eq!(event["payload"]["entries"][0]["taskId"], task["id"]);
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(backend.queued(&leader).await.is_empty());
    for session in [&leader, &worker, &deputy] {
        backend.end(session).await;
    }
}

#[tokio::test]
async fn public_member_routes_cannot_forge_leadership_or_fall_back_to_the_first_member() {
    let backend = Backend::with_fake_shell();
    let (team, leader, worker) = backend.shell_team().await;
    let path = format!("/teams/{team}");
    let project = backend.ok("GET", &path, None).await["projectId"].clone();
    for role in ["leader", "acting_leader"] {
        let cases = [
            (
                "POST",
                "/teams".into(),
                json!({"name":"伪造统筹","projectId":project,"members":[{"displayName":"原统筹","agent":"shell"},{"displayName":"假统筹","agent":"shell","role":role}]}),
            ),
            (
                "POST",
                format!("{path}/members"),
                json!({"displayName":"假统筹","agent":"shell","role":role}),
            ),
            (
                "PATCH",
                format!("{path}/members/{worker}"),
                json!({"rolePrompt":"成员说明","role":role}),
            ),
        ];
        for (method, route, body) in cases {
            let (code, body) = backend.call(method, &route, Some(body)).await;
            assert_eq!(code, 400, "{method} {route}: {body}");
        }
    }
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    for (first, second) in [("member", "member"), ("leader", "leader")] {
        db.execute("UPDATE team_members SET role=CASE WHEN session_id=?2 THEN ?3 ELSE ?4 END WHERE team_id=?1", rusqlite::params![team,leader,first,second]).unwrap();
        let detail = backend.ok("GET", &path, None).await;
        assert!(
            detail["primaryLeaderSessionId"].is_null()
                && detail["effectiveLeaderSessionId"].is_null()
        );
        let (status, _) = backend
            .call(
                "POST",
                &format!("{path}/messages"),
                Some(json!({"text":"不应路由到第一位"})),
            )
            .await;
        assert_eq!(status, 400);
    }
}

#[tokio::test]
async fn watchdog_real_member_activity_clears_stale_no_progress_without_native_attribution() {
    use std::fs;
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let detail=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"活动看守","autoWorktree":false,"notifyLeader":false,
        "members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"agy"}]}))).await;
    let team = detail["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"持续工作"})),
        )
        .await;
    clear_session_queue(&backend, &worker).await;
    let task_id = task["id"].as_str().unwrap();
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let old = tap_code_server::storage::now() - 16 * 60_000;
    db.execute(
        "UPDATE team_tasks SET status='running',delivered_at=?2 WHERE id=?1",
        rusqlite::params![task_id, old],
    )
    .unwrap();
    db.execute("UPDATE team_task_attempts SET write_state='written',write_started_at=?2,written_at=?2,confirmed_at=?2 WHERE task_id=?1",rusqlite::params![task_id,old]).unwrap();
    let conversation = uuid::Uuid::new_v4().to_string();
    let dir = backend.data.path().join("statusline");
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join(format!("{worker}.json")),json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":"working"}).to_string()).unwrap();
    let start = Instant::now();
    let incident = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["tasks"][0]["attention"]["kind"] == "noProgress" {
            break view["tasks"][0]["attention"]["id"].clone();
        }
        assert!(
            start.elapsed() < Duration::from_secs(25),
            "静默仍应产生事故：{view}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    // 只有工具事件，沒有相符的 User 或助理回覆。仍保持 working，不能靠忙閒切換解除。
    let record = backend
        .commands
        .path()
        .join(".gemini/antigravity-cli/brain")
        .join(&conversation)
        .join(".system_generated/logs/transcript_full.jsonl");
    fs::create_dir_all(record.parent().unwrap()).unwrap();
    let activity = jiff::Timestamp::from_second((tap_code_server::storage::now() / 1000) as i64)
        .unwrap()
        .to_string();
    fs::write(&record,format!("{}\n",json!({"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":activity,
        "tool_calls":[{"name":"read_file","args":{"Path":"\"/workspace/sample.txt\""}}]}))).unwrap();
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", &path, None).await;
        let resolved = view["events"].as_array().unwrap().iter().any(|event| {
            event["payload"]["incidentId"] == incident && event["payload"]["change"] == "resolved"
        });
        if resolved && view["tasks"][0]["attention"].is_null() {
            break;
        }
        assert!(
            start.elapsed() < Duration::from_secs(25),
            "新工具活动没有解除事故：{view}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(backend.session(&worker).await["cli"]["state"], "busy");
    backend.end(&worker).await;
}

#[tokio::test]
async fn watchdog_keeps_pending_incidents_across_restart_and_delivers_when_the_leader_is_idle() {
    use std::fs;
    let (mut backend, mut command) = Backend::configured(true, |cmd, root| {
        cmd.env("HOME", root).env("TAP_CODE_HOLD", "1");
    });
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let detail = backend.ok("POST", "/teams", Some(json!({
        "projectId":project,"name":"持久通知","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"agy"},{"displayName":"成员","agent":"shell"}]
    }))).await;
    let team = detail["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let leader = backend
        .wake(team, detail["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let conversation = uuid::Uuid::new_v4().to_string();
    let dir = backend.data.path().join("statusline");
    fs::create_dir_all(&dir).unwrap();
    let set_status = |agent_state: &str| {
        let path = dir.join(format!("{leader}.json"));
        let next = path.with_extension("tmp");
        fs::write(&next,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":agent_state}).to_string()).unwrap();
        fs::rename(next, path).unwrap();
    };
    set_status("working");
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"成员发送中断"})),
        )
        .await;
    let task = task["id"].as_str().unwrap();
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    db.execute("UPDATE team_task_attempts SET write_state='partial',write_started_at=queued_at,write_finished_at=queued_at+1 WHERE task_id=?1",[task]).unwrap();
    let start = Instant::now();
    let incident = loop {
        let view = backend.ok("GET", &path, None).await;
        // 摘要與任務明細分別讀取；看守可能在兩次讀取之間建立事故。
        // 等同一筆回應同時具備三項條件再重啟，不能只等摘要就取事故編號。
        if view["watchdog"]["pendingLeaderNotices"] == 1
            && view["watchdog"]["leaderBlockReason"] == "busy"
            && view["tasks"][0]["attention"]["deliveryState"] == "pending"
        {
            break view["tasks"][0]["attention"]["id"]
                .as_str()
                .unwrap()
                .to_string();
        }
        assert!(start.elapsed() < Duration::from_secs(20), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert_eq!(
        backend.ok("GET", &path, None).await["watchdog"]["pendingLeaderNotices"],
        1
    );
    assert!(backend.queued(&leader).await.is_empty());
    set_status("idle");
    let start = Instant::now();
    let (reserved, body): (String, String) = loop {
        let queued=db.query_row("SELECT o.queue_id,json_extract(item.value,'$.text') FROM team_watchdog_outbox o
            JOIN session_queues q ON q.id=o.leader_id,json_each(q.data) item WHERE o.incident_id=?1 AND o.phase='queued'
            AND json_extract(item.value,'$.id')=o.queue_id AND json_extract(item.value,'$.state')='pending'",[&incident],|r|Ok((r.get(0)?,r.get(1)?)));
        if let Ok(value) = queued {
            break value;
        }
        assert!(
            start.elapsed() < Duration::from_secs(25),
            "看守通知未曾进入统筹队列"
        );
        tokio::time::sleep(Duration::from_millis(35)).await;
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    set_status("working");
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert_eq!(backend.session(&leader).await["queue"][0]["id"], reserved);
    set_status("idle");
    let start = Instant::now();
    let line = loop {
        let view = backend.ok("GET", &path, None).await;
        let attention = &view["tasks"][0]["attention"];
        assert_eq!(attention["id"], incident);
        if attention["deliveryState"] == "written" {
            assert_eq!(view["watchdog"]["pendingLeaderNotices"], 1);
            let notices = view["events"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|e| e["payload"]["watchdog"] == true)
                .cloned()
                .collect::<Vec<_>>();
            assert_eq!(notices.len(), 1, "{view}");
            assert_eq!(notices[0]["payload"]["markdown"], true);
            assert!(notices[0]["payload"]["entries"][0]["detail"].is_string());
            break notices[0]["payload"]["queueId"]
                .as_str()
                .unwrap()
                .to_string();
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    assert!(backend.queued(&leader).await.is_empty());
    let receipt: (String, String) = db
        .query_row(
            "SELECT phase,queue_id FROM team_watchdog_outbox WHERE incident_id=?1",
            [&incident],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(receipt, ("written".into(), line.clone()));
    assert_eq!(line, reserved);

    let record = backend
        .commands
        .path()
        .join(".gemini/antigravity-cli/brain")
        .join(&conversation)
        .join(".system_generated/logs/transcript_full.jsonl");
    fs::create_dir_all(record.parent().unwrap()).unwrap();
    let event_at =
        jiff::Timestamp::from_second((tap_code_server::storage::now() / 1000) as i64).unwrap();
    fs::write(&record,format!("{}\n",json!({"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE",
        "created_at":event_at.to_string(),"content":format!("<USER_REQUEST>\n{body}\n</USER_REQUEST>")}))).unwrap();
    let start = Instant::now();
    loop {
        let view = backend.ok("GET", &path, None).await;
        // 詳情分別讀團隊摘要與任務：接手交易可在兩次查詢之間提交，等兩個欄位都收斂。
        if view["tasks"][0]["attention"]["deliveryState"] == "acknowledged"
            && view["watchdog"]["pendingLeaderNotices"] == 0
        {
            assert_eq!(
                view["events"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter(|event| event["kind"] == "team_watchdog"
                        && event["payload"]["incidentId"] == incident
                        && event["payload"]["change"] == "updated")
                    .count(),
                0,
                "送达阶段变化不应重复写事故卡"
            );
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(25), "{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    // 沒有 PTY 回顯時留有確定的寫入空窗，終止後端並確認原項保持部分送達、不重送。
    let (ok, out) = backend.run(&leader, "stty -echo").await;
    assert!(ok, "{out}");
    let task = backend
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"另一项异常"})),
        )
        .await;
    let task = task["id"].as_str().unwrap();
    db.execute("UPDATE team_task_attempts SET write_state='partial',write_started_at=queued_at,write_finished_at=queued_at+1 WHERE task_id=?1",[task]).unwrap();
    let start = Instant::now();
    let uncertain: String = loop {
        let seen=db.query_row("SELECT o.queue_id FROM team_watchdog_outbox o JOIN team_watchdog_incidents i ON i.id=o.incident_id
            WHERE i.task_id=?1 AND o.phase='writing'",[task],|r|r.get(0));
        if let Ok(id) = seen {
            break id;
        }
        assert!(start.elapsed() < Duration::from_secs(25), "未进入写入阶段");
        tokio::time::sleep(Duration::from_millis(35)).await;
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let restored = backend.session(&leader).await;
    assert_eq!(restored["queue"].as_array().unwrap().len(), 1);
    assert_eq!(restored["queue"][0]["id"], uncertain);
    assert_eq!(restored["queue"][0]["state"], "failed");
    assert_eq!(restored["queue"][0]["partial"], true);
    let view = backend.ok("GET", &path, None).await;
    assert_eq!(view["watchdog"]["leaderBlockReason"], "queueFailed");
    assert_eq!(
        view["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == task)
            .unwrap()["attention"]["deliveryState"],
        "unavailable"
    );
    backend.end(&leader).await;
    backend.end(&worker).await;
}

#[tokio::test]
async fn team_handoff_cli_commands_enforce_caller_identity_and_receipts() {
    let backend = Backend::launch_with_isolated_home(true, true);
    let project = backend.project_id().await;
    let created = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "交接命令验证",
                "autoWorktree": false,
                "notifyLeader": false,
                "members": [
                    {"displayName": "原统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "shell"},
                    {"displayName": "临时统筹", "agent": "shell"}
                ]
            })),
        )
        .await;
    let team = created["id"].as_str().unwrap().to_string();
    let primary = backend
        .wake(&team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(&team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let deputy = backend
        .wake(&team, created["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let mut db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(30)).unwrap();
    let now_ms = tap_code_server::storage::now();
    {
        // 背景輪詢只看得到完整的當值資料與已送達的草稿。
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .unwrap();
        tx.execute(
            "UPDATE team_members SET role='acting_leader' WHERE team_id=?1 AND session_id=?2",
            rusqlite::params![&team, &deputy],
        )
        .unwrap();
        tx.execute(
        "INSERT INTO team_leader_terms(
            term_id, team_id, primary_session_id, deputy_session_id,
            phase, effective_holder_id, epoch, start_request_id, created_at, started_at, handoff_revision
         ) VALUES ('term-it', ?1, ?2, ?3, 'active', ?3, 1, 'start-it', ?4, ?4, 1)",
        rusqlite::params![&team, &primary, &deputy, now_ms],
    )
    .unwrap();
        // 撰寫的提示已送進當值會話（`delivered_at`），跟 CLI 真的在寫草稿時一樣。沒記送達時，後端每秒一次的
        // 背景輪詢會把草稿收尾成「未能确认撰写交接说明的提示已送达」，下面的寫回就得搶在下一次輪詢之前。
        tx.execute(
        "INSERT INTO team_leader_handoff_drafts(
            draft_id, team_id, direction, term_id, author_session_id, epoch,
            state, revision, text, delivered_at, expires_at, created_at, updated_at
         ) VALUES ('draft-it', ?1, 'inbound', 'term-it', ?2, 1, 'writing', 1, '保留原文', ?4, ?3, ?4, ?4)",
        rusqlite::params![&team, &deputy, now_ms + 120_000, now_ms],
    )
    .unwrap();

        tx.commit().unwrap();
    }

    // 1. team handoff draft：只有受邀的當值會話（deputy）且版本正確才能寫回。
    let (ok, out) = backend
        .run(
            &worker,
            "printf '冒名提交' | \"$TAP_CODE_SERVER\" team handoff draft --id draft-it --revision 1 --stdin",
        )
        .await;
    assert!(!ok && out.contains("没有此项交接权限"), "{out}");

    let (ok, out) = backend
        .run(
            &primary,
            "printf '非当值提交' | \"$TAP_CODE_SERVER\" team handoff draft --id draft-it --revision 1 --stdin",
        )
        .await;
    assert!(!ok && out.contains("没有此项交接权限"), "{out}");

    let (ok, out) = backend
        .run(
            &deputy,
            "printf '错误版本' | \"$TAP_CODE_SERVER\" team handoff draft --id draft-it --revision 99 --stdin",
        )
        .await;
    assert!(!ok && out.contains("请刷新后重试"), "{out}");

    let (ok, out) = backend
        .run(
            &deputy,
            "printf '1. 进度与关键决定：全部步骤就绪。' | \"$TAP_CODE_SERVER\" team handoff draft --id draft-it --revision 1 --stdin",
        )
        .await;
    if !ok {
        let draft = backend.ok("GET", &format!("/teams/{team}"), None).await;
        panic!(
            "当值会话写回失败：{out}；草稿：{}",
            draft["leaderHandoffDraft"]
        );
    }
    assert!(out.contains("\"draftId\":\"draft-it\""), "{out}");
    assert!(out.contains("\"state\":\"ready\""), "{out}");
    assert!(out.contains("\"revision\":2"), "{out}");

    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["leaderHandoffDraft"]["id"], "draft-it");
    assert_eq!(detail["leaderHandoffDraft"]["state"], "ready");
    assert_eq!(detail["leaderHandoffDraft"]["revision"], 2);

    // 2. 切回 returning 並寫入不可變快照，驗證 show 與 accept 權限、末段收據與冪等。
    {
        // 回程狀態與不可變快照屬同一個狀態轉換，不讓輪詢看到半套交接資料。
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .unwrap();
        tx.execute(
        "UPDATE team_leader_terms SET phase='returning', effective_holder_id=NULL WHERE term_id='term-it'",
        [],
    )
    .unwrap();
        let summary_json = json!({
            "sourceSessionId": deputy,
            "sourceLabel": "临时统筹会话",
            "status": "notFound",
            "text": null,
            "at": null,
            "uncoveredTurns": null,
            "countExact": false,
            "truncated": false
        })
        .to_string();
        let inv_json = json!({
            "tasks": [],
            "completedTaskCount": 0,
            "cancelledTaskCount": 0,
            "pendingApprovals": [],
            "runningVerifications": [],
            "pendingReviews": [],
            "watchdogIncidents": [],
            "acceptedPendingDeliveries": []
        })
        .to_string();
        let segs_json = json!(["[团队交接包 | 分段：1/1]"]).to_string();
        tx.execute(
            "INSERT INTO team_leader_handoffs(
            term_id, direction, revision, team_id, as_of_seq,
            source_session_id, target_session_id, note,
            summary_json, snapshot_json, segments_json, created_at
         ) VALUES ('term-it', 'inbound', 1, ?1, 0, ?2, ?3, '回程说明', ?4, ?5, ?6, ?7)",
            rusqlite::params![
                &team,
                &deputy,
                &primary,
                summary_json,
                inv_json,
                segs_json,
                now_ms
            ],
        )
        .unwrap();

        tx.commit().unwrap();
    }

    // show：普通成員被拒；原統籌與臨時統籌皆可讀。
    let (ok, out) = backend
        .run(
            &worker,
            "\"$TAP_CODE_SERVER\" team handoff show --term term-it",
        )
        .await;
    assert!(!ok && out.contains("没有此项交接权限"), "{out}");

    let (ok, out) = backend
        .run(
            &primary,
            "\"$TAP_CODE_SERVER\" team handoff show --term term-it --json",
        )
        .await;
    assert!(ok && out.contains("\"termId\": \"term-it\""), "{out}");

    let (ok, out) = backend
        .run(
            &deputy,
            "\"$TAP_CODE_SERVER\" team handoff show --term term-it --json",
        )
        .await;
    assert!(ok && out.contains("\"direction\": \"inbound\""), "{out}");

    // accept：回程僅原統籌可確認，且須有末段送達收據；重複 accept 冪等。
    let (ok, out) = backend
        .run(
            &deputy,
            "\"$TAP_CODE_SERVER\" team handoff accept --term term-it --revision 1",
        )
        .await;
    assert!(!ok && out.contains("没有此项交接权限"), "{out}");

    let (ok, out) = backend
        .run(
            &primary,
            "\"$TAP_CODE_SERVER\" team handoff accept --term term-it --revision 1",
        )
        .await;
    assert!(!ok && out.contains("末段尚未送达"), "{out}");

    // 確認過期舊版本被拒（當前 handoff_revision=1）。
    let (ok, out) = backend
        .run(
            &primary,
            "\"$TAP_CODE_SERVER\" team handoff accept --term term-it --revision 2",
        )
        .await;
    assert!(!ok && out.contains("请刷新后重试"), "{out}");

    db.execute(
        "UPDATE team_leader_handoffs SET last_segment_delivered_at=?1, last_segment_queue_id='q-last'
         WHERE term_id='term-it' AND direction='inbound' AND revision=1",
        [now_ms],
    )
    .unwrap();
    let (ok, out) = backend
        .run(
            &primary,
            "\"$TAP_CODE_SERVER\" team handoff accept --term term-it --revision 1",
        )
        .await;
    assert!(ok && out.contains("已确认收到"), "{out}");

    let (ok, out) = backend
        .run(
            &primary,
            "\"$TAP_CODE_SERVER\" team handoff accept --term term-it --revision 1",
        )
        .await;
    assert!(ok && out.contains("未重复交割"), "{out}");

    backend.end(&primary).await;
    backend.end(&worker).await;
    backend.end(&deputy).await;
}

/// 走真實 HTTP、WS、終端寫入及程序身分 IPC；原生紀錄與狀態列由假 CLI 測資提供。
#[tokio::test]
async fn leader_leave_round_trip_preserves_the_original_conversation_and_receipts() {
    use std::fs;
    use tokio_tungstenite::tungstenite::Message;
    let (mut backend, mut command) = Backend::configured(true, |cmd, root| {
        cmd.env("HOME", root).env("TAP_CODE_HOLD", "1");
    });
    backend.fake_cli("agy").await;
    assert_eq!(
        backend.ok("GET", "/info", None).await["capabilities"]["teamLeaderLeave"],
        true
    );
    let project = backend.project_id().await;
    let created = backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"休假交接","autoWorktree":false,"members":[{"displayName":"原统筹","agent":"agy"},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let leave = format!("{path}/leader-leave");
    let primary = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let status_dir = backend.data.path().join("statusline");
    fs::create_dir_all(&status_dir).unwrap();
    let primary_conv = uuid::Uuid::new_v4().to_string();
    let deputy_conv = uuid::Uuid::new_v4().to_string();
    let set_status = |id: &str, conversation: &str, state: &str| {
        let file = status_dir.join(format!("{id}.json"));
        let staged = file.with_extension("tmp");
        fs::write(&staged,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":state}).to_string()).unwrap();
        fs::rename(staged, file).unwrap();
    };
    let transcript = backend
        .commands
        .path()
        .join(".gemini/antigravity-cli/brain")
        .join(&primary_conv)
        .join(".system_generated/logs/transcript_full.jsonl");
    fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    fs::write(&transcript,format!("{}\n",json!({"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-01T00:00:00Z","text":"prior context"}))).unwrap();
    // 關閉一般通知，讓本段只驗去程來源額度不足；接任後另驗通知路由。
    backend
        .ok("PATCH", &path, Some(json!({"notifyLeader":false})))
        .await;
    set_status(&primary, &primary_conv, "working");
    let (mut primary_ws, _, _) = attach_leader_stream(
        &backend.address,
        &primary,
        &backend.token,
        "leave-primary-page",
        "leave-primary-owner",
    )
    .await;
    primary_ws
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    wait_leader_control(&mut primary_ws, true).await;
    let start_body = json!({"requestId":"start-leave","expectedEpoch":0,"agent":"agy","until":null,"page":"leave-primary-page","ownerKey":"leave-primary-owner"});
    let mut unsupported = start_body.clone();
    unsupported["args"] = json!(["--fast-mode", "on"]);
    unsupported["speed"] = json!("fast");
    let (status, error) = backend.call("POST", &leave, Some(unsupported)).await;
    assert_eq!(
        (status, error["code"].as_str()),
        (400, Some("unsupported_launch"))
    );
    let (code, busy) = backend.call("POST", &leave, Some(start_body.clone())).await;
    assert_eq!(
        (code, busy["code"].as_str()),
        (409, Some("leader_busy")),
        "{busy}"
    );
    assert!(busy["blockers"]
        .as_array()
        .unwrap()
        .iter()
        .any(|b| b["code"] == "activeTurn"));
    set_status(&primary, &primary_conv, "idle");

    let current_draft = format!("{leave}/drafts/current");
    let (code,draft) = backend.call("POST",&format!("{leave}/drafts/generate"),Some(json!({"requestId":"generate-note","direction":"outbound","expectedEpoch":0,"expectedDraftRevision":0,"page":"leave-primary-page","ownerKey":"leave-primary-owner"}))).await;
    assert_eq!(code, 202, "{draft}");
    assert_eq!(draft["state"], "writing");
    let draft_id = draft["draftId"].as_str().unwrap();
    let draft_revision = draft["revision"].as_u64().unwrap();
    let generated = format!("printf '交接说明' | \"$TAP_CODE_SERVER\" team handoff draft --id {draft_id} --revision {draft_revision} --stdin");
    let (ok, text) = backend.run(&primary, &generated).await;
    assert!(ok, "{text}");
    let saved = backend
        .ok("GET", &format!("{current_draft}?direction=outbound"), None)
        .await;
    assert_eq!(saved["draft"]["text"], "交接说明");
    clear_session_queue(&backend, &primary).await;
    // 原席已知額度用完，仍允許用現存草稿與對話交接。
    let quota_line = status_dir.join(format!("{primary}.json"));
    let at = tap_code_server::storage::now();
    let next = quota_line.with_extension("quota-tmp");
    fs::write(&next,json!({"at":at,"product":"antigravity","conversation_id":primary_conv,"agent_state":"idle","quota":{"gemini-5h":{"remaining_fraction":0.0,"reset_time":jiff::Timestamp::from_second((at/1000+3600) as i64).unwrap().to_string()}}}).to_string()).unwrap();
    fs::rename(next, &quota_line).unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["members"][0]["quota"]["exhausted"] == true {
            break;
        }
        assert!(Instant::now() < deadline, "尚未辨识原席额度：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let mut start_body = start_body;
    start_body["draftId"] = draft["draftId"].clone();
    start_body["draftRevision"] = saved["draft"]["revision"].clone();
    let (code, started) = backend.call("POST", &leave, Some(start_body.clone())).await;
    assert_eq!(code, 202, "{started}");
    assert_eq!(started["phase"], "handingOver");
    let term = started["termId"].as_str().unwrap();
    let term_path = format!("{leave}/{term}");
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(3)).unwrap();
    let deputy = {
        let until = Instant::now() + Duration::from_secs(30);
        loop {
            let team = backend.ok("GET", &path, None).await;
            if let Some(id) = team["leaderVacation"]["deputySessionId"].as_str() {
                // 假 CLI 可能在後端登記會話前就寫了參數檔；等會話也可讀再查它的欄位。
                if backend.commands.path().join(format!("{id}.args")).is_file()
                    && backend
                        .call("GET", &format!("/sessions/{id}"), None)
                        .await
                        .0
                        == 200
                {
                    break id.to_string();
                }
            }
            assert!(Instant::now() < until, "候任尚未启动：{team}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    assert_ne!(primary, deputy);
    assert!(backend.session(&deputy).await["replaces"].is_null());
    assert!(!backend
        .launched_args(&deputy)
        .await
        .iter()
        .any(|arg| arg == "--conversation"));
    set_status(&deputy, &deputy_conv, "idle");
    let wait_delivered = |direction: &str, revision: u64| {
        db.query_row("SELECT last_segment_delivered_at FROM team_leader_handoffs WHERE term_id=?1 AND direction=?2 AND revision=?3",rusqlite::params![term,direction,revision],|r|r.get::<_,Option<u64>>(0)).ok().flatten().is_some()
    };
    let until = Instant::now() + Duration::from_secs(30);
    while !wait_delivered("outbound", 1) {
        assert!(
            Instant::now() < until,
            "去程未取得末段送达：{}",
            backend.ok("GET", &term_path, None).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // 後端重啟後從 holder 及持久送達收據接續，候任仍是同一會話。
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let detail = backend.ok("GET", &term_path, None).await;
    assert_eq!(detail["primaryLeaderSessionId"], primary);
    assert_eq!(detail["deputySessionId"], deputy);
    assert_eq!(detail["startRequestId"], "start-leave");
    assert_eq!(detail["handoff"]["revision"], detail["handoffRevision"]);
    assert_eq!(detail["handoff"]["note"], "交接说明");
    // 精確重現 IPC 已保存接受收據、尚未發布當值者的斷點；回程仍走真實 accept IPC。
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    assert_eq!(db.execute("UPDATE team_leader_handoffs SET accepted_at=?3,accepted_by=?2 WHERE term_id=?1 AND revision=1 AND last_segment_delivered_at IS NOT NULL",rusqlite::params![term,deputy,tap_code_server::storage::now()]).unwrap(),1);
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let until = Instant::now() + Duration::from_secs(30);
    let active = loop {
        let team = backend.ok("GET", &path, None).await;
        if team["effectiveLeaderSessionId"] == deputy
            && backend.session(&primary).await["status"] != "running"
        {
            break team;
        }
        assert!(Instant::now() < until, "原席未休眠：{team}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(active["leadershipEpoch"], 1);
    assert_eq!(active["leaderVacation"]["startRequestId"], "start-leave");
    let mut repeat = start_body;
    repeat["page"] = json!("another-page");
    repeat["ownerKey"] = Value::Null;
    assert_eq!(
        backend.call("POST", &leave, Some(repeat.clone())).await,
        (202, started.clone())
    );
    repeat["expectedEpoch"] = json!(5);
    let (status, rejected) = backend.call("POST", &leave, Some(repeat)).await;
    assert_eq!(
        (status, rejected["code"].as_str()),
        (409, Some("request_conflict"))
    );

    let (mut deputy_ws, _, _) = attach_leader_stream(
        &backend.address,
        &deputy,
        &backend.token,
        "leave-deputy-page",
        "leave-deputy-owner",
    )
    .await;
    deputy_ws
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    wait_leader_control(&mut deputy_ws, true).await;
    backend
        .ok("PATCH", &path, Some(json!({"notifyLeader":true})))
        .await;
    let (ok, message) = backend
        .run(
            &deputy,
            "\"$TAP_CODE_SERVER\" team assign --to 成员 --title 代理任期任务",
        )
        .await;
    assert!(ok, "{message}");
    let (ok, message) = backend
        .run(
            &worker,
            "\"$TAP_CODE_SERVER\" team report --task T01 --status blocked --summary 代理任期通知",
        )
        .await;
    assert!(ok, "{message}");
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["events"].as_array().unwrap().iter().any(|event| {
            event["sessionId"] == deputy
                && event["payload"]["deliveredAt"].is_u64()
                && event["payload"]["entries"]
                    .as_array()
                    .is_some_and(|entries| {
                        entries
                            .iter()
                            .any(|entry| entry["detail"] == "代理任期通知")
                    })
        }) {
            break;
        }
        assert!(Instant::now() < deadline, "代理未收到成员通知：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // 假 CLI 不會產生模型回合；以真實狀態列的忙→閒變化表示這次通知已被接手。
    set_status(&deputy, &deputy_conv, "working");
    let return_path = format!("{term_path}/return");
    let at = tap_code_server::storage::now();
    // 到期時上則通知也已超過佇列的接手保留時間，唯一剩下的阻擋須來自忙碌狀態。
    let patch = backend.ok("PATCH",&term_path,Some(json!({"requestId":"schedule-return","expectedRevision":active["leaderVacation"]["revision"],"until":at+9000,"page":"leave-deputy-page","ownerKey":"leave-deputy-owner"}))).await;
    let until = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &term_path, None).await;
        if view["lastResult"]["code"] == "leader_busy" {
            assert!(view["lastResult"]["blockers"]
                .as_array()
                .unwrap()
                .iter()
                .any(|b| b["code"] == "activeTurn"));
            break;
        }
        assert!(Instant::now() < until, "到期未记录拒绝：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let patch = backend.ok("PATCH",&term_path,Some(json!({"requestId":"switch-to-manual","expectedRevision":patch["leaderVacation"]["revision"],"until":null,"page":"leave-deputy-page","ownerKey":"leave-deputy-owner"}))).await;
    assert!(patch["leaderVacation"]["until"].is_null());
    set_status(&deputy, &deputy_conv, "idle");
    let wrong = json!({"requestId":"bad-return","expectedEpoch":1,"expectedRevision":0,"page":"leave-deputy-page","ownerKey":"leave-deputy-owner"});
    assert_eq!(
        backend.call("POST", &return_path, Some(wrong)).await.1["code"],
        "stale_revision"
    );
    let draft_path = format!("{leave}/drafts/current");
    let draft = backend.ok("PUT", &draft_path, Some(json!({
        "requestId":"manual-return-note","direction":"inbound","termId":term,"expectedEpoch":1,
        "expectedDraftRevision":0,"text":"手动销假沿用这份说明","page":"leave-deputy-page","ownerKey":"leave-deputy-owner"
    }))).await;
    let draft = &draft["draft"];
    let held_record = transcript.with_extension("held-for-rollback");
    fs::rename(&transcript, &held_record).unwrap();
    let cannot_resume = json!({"requestId":"return-without-record","expectedEpoch":1,"expectedRevision":patch["leaderVacation"]["revision"],"draftId":draft["id"],"draftRevision":draft["revision"],"page":"leave-deputy-page","ownerKey":"leave-deputy-owner"});
    let (status, result) = backend
        .call("POST", &return_path, Some(cannot_resume))
        .await;
    assert_eq!(status, 202, "{result}");
    let deadline = Instant::now() + Duration::from_secs(30);
    let after_rollback = loop {
        let view = backend.ok("GET", &term_path, None).await;
        if view["lastResult"]["code"] == "handoff_failed" {
            break view;
        }
        assert!(Instant::now() < deadline, "恢复原席失败后未回滚：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(after_rollback["phase"], "active");
    assert_eq!(after_rollback["effectiveLeaderSessionId"], deputy);
    assert!(after_rollback["handoff"].is_null());
    fs::rename(held_record, &transcript).unwrap();
    let req = json!({"requestId":"return-now","expectedEpoch":after_rollback["leadershipEpoch"],"expectedRevision":after_rollback["revision"],"draftId":draft["id"],"draftRevision":draft["revision"],"page":"leave-deputy-page","ownerKey":"leave-deputy-owner"});
    let (status, value) = backend.call("POST", &return_path, Some(req)).await;
    assert_eq!(status, 202, "{value}");
    let until = Instant::now() + Duration::from_secs(30);
    let restored = loop {
        let view = backend.ok("GET", &path, None).await;
        if let Some(id) = view["primaryLeaderSessionId"]
            .as_str()
            .filter(|id| *id != primary)
        {
            break id.to_string();
        }
        assert!(Instant::now() < until, "没有接回原席：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert!(backend
        .launched_args(&restored)
        .await
        .windows(2)
        .any(|arg| arg[0] == "--conversation" && arg[1] == primary_conv));
    // 回程原席已恢復、但尚未開始送包時重啟，再使用同一候任繼續工作。
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    set_status(&restored, &primary_conv, "idle");
    let until = Instant::now() + Duration::from_secs(30);
    while !wait_delivered("inbound", 3) {
        assert!(
            Instant::now() < until,
            "回程未取得末段送达：{}",
            backend.ok("GET", &term_path, None).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let handoff = backend.ok("GET", &term_path, None).await;
    assert_eq!(handoff["handoff"]["note"], draft["text"]);
    let (ok, text) = backend
        .run(
            &restored,
            &format!("\"$TAP_CODE_SERVER\" team handoff accept --term {term} --revision 3"),
        )
        .await;
    assert!(ok, "{text}");
    let until = Instant::now() + Duration::from_secs(30);
    loop {
        let team = backend.ok("GET", &path, None).await;
        let deputy_running = db
            .query_row(
                "SELECT json_extract(data,'$.status')='running' FROM sessions WHERE id=?1",
                [&deputy],
                |r| r.get::<_, bool>(0),
            )
            .unwrap();
        if team["effectiveLeaderSessionId"] == restored && !deputy_running {
            assert!(team["leaderVacation"].is_null());
            assert_eq!(team["leadershipEpoch"], 3);
            let former = team["members"]
                .as_array()
                .unwrap()
                .iter()
                .find(|m| m["sessionId"] == deputy)
                .unwrap();
            assert!(former["leadershipSeat"].is_null());
            assert_eq!(former["leadershipSeatArchived"], true);

            break;
        }
        assert!(Instant::now() < until, "代理未卸任休眠：{team}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(
        db.query_row(
            "SELECT COUNT(*) FROM team_leader_return_due WHERE term_id=?1",
            [term],
            |r| r.get::<_, u64>(0)
        )
        .unwrap(),
        1
    );
    let closed = backend.ok("GET", &term_path, None).await;
    assert_eq!(closed["phase"], "returned");
    assert_eq!(closed["termId"], term);
    assert!(closed["handoff"]["revision"].is_u64());
    assert_eq!(
        backend.ok("GET", &path, None).await["lastLeaderTermId"],
        term
    );
    backend.archive(team, false).await;
    let archived = backend.ok("GET", &path, None).await;
    assert_eq!(archived["status"], "archived");
    let reopened = backend
        .ok("PATCH", &path, Some(json!({"archived":false})))
        .await;
    assert!(reopened["summary"]["leaderVacation"].is_null());
    let reopened = backend.ok("GET", &path, None).await;
    assert_eq!(reopened["effectiveLeaderSessionId"], restored);
    backend.end(&worker).await;
    backend.end(&restored).await;
}

fn set_leave_test_status(backend: &Backend, session: &str, state: &str) {
    let dir = backend.data.path().join("statusline");
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(format!("{session}.json"));
    let tmp = file.with_extension("tmp");
    std::fs::write(&tmp,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":session,"agent_state":state}).to_string()).unwrap();
    std::fs::rename(tmp, file).unwrap();
}

async fn claim_leave_test_control(backend: &Backend, session: &str) -> LeaderControlWs {
    use tokio_tungstenite::tungstenite::Message;
    let (mut ws, _, _) = attach_leader_stream(
        &backend.address,
        session,
        &backend.token,
        "test-leave-page",
        "test-leave-owner",
    )
    .await;
    ws.send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    wait_leader_control(&mut ws, true).await;
    ws
}

#[tokio::test]
async fn leader_leave_timeout_preserves_the_draft_and_archiving_retires_a_new_candidate() {
    let (backend, _) = Backend::configured(true, |cmd, root| {
        cmd.env("HOME", root).env("TAP_CODE_HOLD", "1");
    });
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let created=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"逾期与归档","autoWorktree":false,"members":[{"displayName":"原统筹","agent":"agy"},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let leave = format!("{path}/leader-leave");
    let primary = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    set_leave_test_status(&backend, &primary, "idle");
    let before = backend.ok("GET", &path, None).await;
    assert_eq!(before["effectiveLeaderSessionId"], primary);
    assert_eq!(before["leadershipEpoch"], 0);
    assert!(before["leaderVacation"].is_null());
    assert_eq!(before["members"][0]["role"], "leader");
    assert!(before["members"][0].get("leadershipSeatArchived").is_none());
    let _ws = claim_leave_test_control(&backend, &primary).await;
    let draft_path = format!("{leave}/drafts/current");
    let (status, draft_request)=backend.call("POST",&format!("{leave}/drafts/generate"),Some(json!({"direction":"outbound","requestId":"draft-will-not-submit","expectedEpoch":0,"expectedDraftRevision":0,"page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    assert_eq!(status, 202, "{draft_request}");
    let deadline = Instant::now() + Duration::from_secs(30);
    let failed_revision = loop {
        let draft = backend
            .ok("GET", &format!("{draft_path}?direction=outbound"), None)
            .await;
        if draft["draft"]["state"] == "failed" {
            break draft["draft"]["revision"].clone();
        }
        assert!(Instant::now() < deadline, "未写回的草稿仍未收尾：{draft}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let draft=backend.ok("PUT",&draft_path,Some(json!({"direction":"outbound","requestId":"draft","expectedEpoch":0,"expectedDraftRevision":failed_revision,"text":"回滚后保留的交接说明","page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    let start = |key: &str, epoch: u64| json!({"requestId":key,"expectedEpoch":epoch,"agent":"agy","until":null,"draftId":draft["draft"]["id"],"draftRevision":draft["draft"]["revision"],"page":"test-leave-page","ownerKey":"test-leave-owner"});
    let (status, result) = backend.call("POST", &leave, Some(start("first", 0))).await;
    assert_eq!(status, 202, "{result}");
    let term = result["termId"].as_str().unwrap();
    let term_path = format!("{leave}/{term}");
    let deadline = Instant::now() + Duration::from_secs(30);
    let deputy = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["leaderVacation"]["handoffStage"] == "queued" {
            assert!(view["effectiveLeaderSessionId"].is_null());
            let detail = backend.ok("GET", &term_path, None).await;
            assert_eq!(detail["handoff"]["note"], "回滚后保留的交接说明");
            assert_eq!(
                detail["handoff"]["items"].as_array().unwrap().len() as u64,
                detail["handoff"]["totalItems"].as_u64().unwrap()
            );
            break view["leaderVacation"]["deputySessionId"]
                .as_str()
                .unwrap()
                .to_string();
        }
        assert!(Instant::now() < deadline, "候任尚未收到已入列状态：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    set_leave_test_status(&backend, &deputy, "idle");
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["leaderVacation"]["handoffStage"] == "delivered" {
            break;
        }
        assert!(Instant::now() < deadline, "末段尚未送达：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    db.execute("UPDATE team_leader_handoffs SET last_segment_delivered_at=?2 WHERE term_id=?1 AND revision=1",rusqlite::params![term,tap_code_server::storage::now()-120_000]).unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let detail = backend.ok("GET", &term_path, None).await;
        if detail["lastResult"]["code"] == "handoff_timeout" {
            assert_eq!(detail["phase"], "failed");
            break;
        }
        assert!(Instant::now() < deadline, "逾期尚未回滚：{detail}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(
        backend
            .ok("GET", &format!("{draft_path}?direction=outbound"), None)
            .await,
        draft
    );
    let (status, retry) = backend.call("POST", &leave, Some(start("second", 1))).await;
    assert_eq!(status, 202, "{retry}");
    let new_term = retry["termId"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    let new_deputy = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["leaderVacation"]["handoffStage"] == "queued" {
            let former = view["members"]
                .as_array()
                .unwrap()
                .iter()
                .find(|m| m["sessionId"] == deputy)
                .unwrap();
            assert!(former["leadershipSeat"].is_null());
            assert_eq!(former["leadershipSeatArchived"], true);
            break view["leaderVacation"]["deputySessionId"]
                .as_str()
                .unwrap()
                .to_string();
        }
        assert!(Instant::now() < deadline, "第二次尚未入列：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    backend.archive(team, false).await;
    assert_eq!(
        backend
            .ok("GET", &format!("{leave}/{new_term}"), None)
            .await["phase"],
        "archived"
    );
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let running = db
            .query_row(
                "SELECT json_extract(data,'$.status')='running' FROM sessions WHERE id=?1",
                [&new_deputy],
                |r| r.get::<_, bool>(0),
            )
            .unwrap();
        if !running {
            break;
        }
        assert!(Instant::now() < deadline, "归档后候任尚未收尾");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(&primary).await;
}

#[tokio::test]
async fn restarting_a_partial_return_releases_the_existing_primary_queue_and_rejects_accept() {
    let (mut backend, mut command) = Backend::configured(true, |cmd, root| {
        cmd.env("HOME", root).env("TAP_CODE_HOLD", "1");
    });
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let created=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"回程写入中断","autoWorktree":false,"members":[{"displayName":"原统筹","agent":"agy"},{"displayName":"临时统筹","agent":"agy"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let term_path = format!("{path}/leader-leave/{team}");
    let primary = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let deputy = backend
        .wake(team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    set_leave_test_status(&backend, &primary, "working");
    set_leave_test_status(&backend, &deputy, "idle");
    let db = seed_leader_term(&backend, team, &primary, &deputy);
    let _ws = claim_leave_test_control(&backend, &deputy).await;
    let (status,result)=backend.call("POST",&format!("{term_path}/return"),Some(json!({"requestId":"return","expectedEpoch":1,"expectedRevision":1,"page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    assert_eq!(status, 202, "{result}");
    let deadline = Instant::now() + Duration::from_secs(30);
    let (op, id) = loop {
        let queued=db.query_row("SELECT operation_id,last_queue_id FROM team_leader_leave_work WHERE team_id=?1 AND queued_at IS NOT NULL",[team],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?)));
        if let Ok(ids) = queued {
            break ids;
        }
        assert!(Instant::now() < deadline, "回程交接包尚未入列");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    // 注入發現後端在保留 Sending、已記寫入意圖、未記收據時停止的狀態。
    db.execute(
        "UPDATE session_queues SET data=json_set(data,'$[0].state','sending') WHERE id=?1",
        [&primary],
    )
    .unwrap();
    db.execute(
        "UPDATE team_leader_leave_work SET writing_queue_id=?2 WHERE operation_id=?1",
        rusqlite::params![op, id],
    )
    .unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let detail = backend.ok("GET", &term_path, None).await;
        if detail["lastResult"]["code"] == "handoff_failed"
            && backend.queued(&primary).await.is_empty()
        {
            assert_eq!(detail["phase"], "active");
            assert_eq!(detail["effectiveLeaderSessionId"], deputy);
            break;
        }
        assert!(Instant::now() < deadline, "原席仍被回程分段占用：{detail}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(backend.session(&primary).await["status"], "running");
    let (ok, text) = backend
        .run(
            &primary,
            &format!("\"$TAP_CODE_SERVER\" team handoff accept --term {team} --revision 1"),
        )
        .await;
    assert!(!ok && text.contains("无法确认"), "{text}");
    let _ws = claim_leave_test_control(&backend, &deputy).await;
    let active = backend.ok("GET", &term_path, None).await;
    let (code,retry)=backend.call("POST",&format!("{term_path}/return"),Some(json!({"requestId":"retry-before-archive","expectedEpoch":active["leadershipEpoch"],"expectedRevision":active["revision"],"page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    assert_eq!(code, 202, "{retry}");
    assert_eq!(
        backend.ok("GET", &term_path, None).await["phase"],
        "returning"
    );
    backend.archive(team, false).await;
    assert_eq!(
        backend.ok("GET", &term_path, None).await["phase"],
        "archived"
    );
    backend.end(&primary).await;
    backend.end(&deputy).await;
}

/// Claude Code 的假程式建立真實形狀的程序登記；不登入、不連線，也不碰主機上的紀錄。
async fn registered_claude_for_leave(backend: &Backend) {
    use std::os::unix::fs::PermissionsExt;
    let executable = backend.commands.path().join("leave-claude");
    let script = r#"#!/bin/sh
if [ "$1" = --version ]; then echo 2.1.321; exit; fi
printf '%s\n' "$@" > "$TEAM_TEST_COMMANDS/$TAP_CODE_SESSION.args"
want=''
conv=''
for arg in "$@"; do
  if [ -n "$want" ]; then conv="$arg"; want=''; continue; fi
  case "$arg" in --session-id|--resume) want=1 ;; esac
done
[ -n "$conv" ] || exit 1
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/test"
printf '{"pid":%s,"sessionId":"%s","status":"idle"}\n' "$$" "$conv" > "$CLAUDE_CONFIG_DIR/sessions/$$.tmp"
mv "$CLAUDE_CONFIG_DIR/sessions/$$.tmp" "$CLAUDE_CONFIG_DIR/sessions/$$.json"
printf '{"type":"user","uuid":"f8d3b369-8219-40e0-a8a4-ca83df979fe4","message":{"content":"接回原生对话"}}\n' > "$CLAUDE_CONFIG_DIR/projects/test/$conv.jsonl"
exec sh "$TEAM_TEST_COMMANDS/fake-shell.sh"
"#;
    std::fs::write(&executable, script).unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
    backend
        .ok(
            "PUT",
            "/agents/claude",
            Some(json!({"executable":executable})),
        )
        .await;
}

async fn cross_cli_leave(primary_agent: &str, deputy_agent: &str) {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("codex").await;
    registered_claude_for_leave(&backend).await;
    let project = backend.project_id().await;
    let conversation = uuid::Uuid::new_v4().to_string();
    let args = if primary_agent == "codex" {
        let folder = backend.commands.path().join("codex/sessions/2026/12/07");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join(format!("rollout-2026-12-07T00-00-00-{conversation}.jsonl")),format!("{}\n",json!({"type":"session_meta","payload":{"id":conversation,"cwd":backend.project.path()}}))).unwrap();
        json!(["resume", conversation])
    } else {
        json!(["--session-id", conversation])
    };
    let created=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"跨 CLI 交接","autoWorktree":false,"members":[{"displayName":"原统筹","agent":primary_agent,"args":args},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let leave = format!("{path}/leader-leave");
    let primary = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let _ws = claim_leave_test_control(&backend, &primary).await;
    let start = json!({"requestId":"start","expectedEpoch":0,"until":null,"agent":deputy_agent,"page":"test-leave-page","ownerKey":"test-leave-owner"});
    let deadline = Instant::now() + Duration::from_secs(30);
    let result = loop {
        let (status, result) = backend.call("POST", &leave, Some(start.clone())).await;
        if status == 202 {
            break result;
        }
        assert!(
            status == 409 && result["code"] == "leader_busy" && Instant::now() < deadline,
            "{status}: {result}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let term = result["termId"].as_str().unwrap();
    let term_path = format!("{leave}/{term}");
    let delivered = |view: &Value| view["leaderVacation"]["handoffStage"] == "delivered";
    let deadline = Instant::now() + Duration::from_secs(30);
    let deputy = loop {
        let view = backend.ok("GET", &path, None).await;
        if delivered(&view) {
            break view["leaderVacation"]["deputySessionId"]
                .as_str()
                .unwrap()
                .to_string();
        }
        assert!(Instant::now() < deadline, "去程未送达：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let (ok, text) = backend
        .run(
            &deputy,
            &format!("\"$TAP_CODE_SERVER\" team handoff accept --term {term} --revision 1"),
        )
        .await;
    assert!(ok, "{text}");
    let deadline = Instant::now() + Duration::from_secs(30);
    let active = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["effectiveLeaderSessionId"] == deputy
            && backend.session(&primary).await["status"] != "running"
        {
            break view;
        }
        assert!(Instant::now() < deadline, "代理未接任：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let _ws = claim_leave_test_control(&backend, &deputy).await;
    let draft = backend.ok("PUT", &format!("{leave}/drafts/current"), Some(json!({
        "requestId":"scheduled-return-note","direction":"inbound","termId":term,"expectedEpoch":1,
        "expectedDraftRevision":0,"text":"定时销假沿用这份说明","page":"test-leave-page","ownerKey":"test-leave-owner"
    }))).await;
    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    // 讓第一次恢復的程序成功啟動，但阻止同席改指，重現已退出、未採用的接替會話。
    db.execute_batch(
        "CREATE TRIGGER fail_handoff_adoption BEFORE UPDATE OF session_id ON team_members
         WHEN OLD.role='leader' BEGIN SELECT RAISE(ABORT, 'test: fail adoption'); END;",
    )
    .unwrap();
    let at = tap_code_server::storage::now();
    backend.ok("PATCH",&term_path,Some(json!({"requestId":"first-due","expectedRevision":active["leaderVacation"]["revision"],"until":at+9000,"page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    let deadline = Instant::now() + Duration::from_secs(30);
    let rolled_back = loop {
        let view = backend.ok("GET", &term_path, None).await;
        if view["lastResult"]["code"] == "handoff_failed" {
            break view;
        }
        assert!(Instant::now() < deadline, "改指失败后没有回滚：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_eq!(rolled_back["phase"], "active");
    assert_eq!(rolled_back["primaryLeaderSessionId"], primary);
    assert_eq!(rolled_back["effectiveLeaderSessionId"], deputy);
    let orphan: String = db
        .query_row(
            "SELECT id FROM sessions WHERE id NOT IN (?1,?2)",
            rusqlite::params![primary, deputy],
            |row| row.get(0),
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let leftover = backend
            .ok("GET", &format!("/sessions/{orphan}"), None)
            .await;
        if leftover["status"] != "running" && leftover["replaces"].is_null() {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "未采用的会话仍挡住恢复：{leftover}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    db.execute_batch("DROP TRIGGER fail_handoff_adoption;")
        .unwrap();
    let at = tap_code_server::storage::now();
    backend.ok("PATCH",&term_path,Some(json!({"requestId":"retry-due","expectedRevision":rolled_back["revision"],"until":at+1000,"page":"test-leave-page","ownerKey":"test-leave-owner"}))).await;
    let deadline = Instant::now() + Duration::from_secs(30);
    let restored = loop {
        let view = backend.ok("GET", &path, None).await;
        if view["leaderVacation"]["phase"] == "returning" && delivered(&view) {
            break view["primaryLeaderSessionId"].as_str().unwrap().to_string();
        }
        assert!(
            Instant::now() < deadline,
            "定时销假未送达回程交接包：{view}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert_ne!(restored, primary);
    assert_ne!(restored, orphan);
    let view = backend.ok("GET", &term_path, None).await;
    assert_eq!(view["handoff"]["note"], draft["draft"]["text"]);
    assert_eq!(view["handoff"]["revision"], 3);
    assert!(backend
        .launched_args(&restored)
        .await
        .windows(2)
        .any(|args| matches!(args[0].as_str(), "resume" | "--resume") && args[1] == conversation));
    let (ok, text) = backend
        .run(
            &restored,
            &format!("\"$TAP_CODE_SERVER\" team handoff accept --term {term} --revision 3"),
        )
        .await;
    assert!(ok, "{text}");
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["effectiveLeaderSessionId"] == restored {
            assert!(view["leaderVacation"].is_null());
            break;
        }
        assert!(Instant::now() < deadline, "原生会话未接任：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(&restored).await;
}

#[tokio::test]
async fn claude_primary_and_codex_deputy_can_complete_a_scheduled_return() {
    cross_cli_leave("claude", "codex").await;
}

#[tokio::test]
async fn codex_primary_and_claude_deputy_can_complete_a_scheduled_return() {
    cross_cli_leave("codex", "claude").await;
}

#[tokio::test]
async fn a_frozen_leave_without_a_started_candidate_continues_after_restart() {
    let (mut backend, mut command) = Backend::configured(true, |cmd, root| {
        cmd.env("HOME", root).env("TAP_CODE_HOLD", "1");
    });
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let created=backend.ok("POST","/teams",Some(json!({"projectId":project,"name":"冻结后重启","autoWorktree":false,"members":[{"displayName":"原统筹","agent":"agy"},{"displayName":"成员","agent":"shell"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let primary = backend
        .wake(team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    set_leave_test_status(&backend, &primary, "idle");
    let deputy = uuid::Uuid::new_v4().to_string();
    let term = uuid::Uuid::new_v4().to_string();
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    // 直接建立凍結交易完成、候任尚未啟動的磁碟狀態，避免與輪詢競速。
    let mut db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    let tx = db.transaction().unwrap();
    let now = tap_code_server::storage::now();
    tx.execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,epoch,start_request_id,created_at,handoff_revision) VALUES(?1,?2,?3,?4,'handingOver',0,'restart',?5,1)",rusqlite::params![term,team,primary,deputy,now]).unwrap();
    tx.execute("INSERT INTO team_leader_transfers VALUES('restart-op',?1,?2,'outbound',?3,0,1,0,'restart','fixture','frozen',1)",rusqlite::params![team,term,primary]).unwrap();
    tx.execute("INSERT INTO team_leader_leave_work(operation_id,team_id,launch_json,target_session_id,started_at) VALUES('restart-op',?1,'{\"agent\":\"agy\"}',?2,?3)",rusqlite::params![team,deputy,now]).unwrap();
    tx.commit().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["leaderVacation"]["handoffStage"] == "queued" {
            assert_eq!(view["leaderVacation"]["deputySessionId"], deputy);
            assert!(view["effectiveLeaderSessionId"].is_null());
            break;
        }
        assert!(
            Instant::now() < deadline,
            "重启后没有继续已冻结的交接：{view}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // 候任退出後原席恢復當值，故障不會懸掛交接。
    backend.end(&deputy).await;
    let deadline = Instant::now() + Duration::from_secs(30);
    let term_path = format!("{path}/leader-leave/{term}");
    loop {
        let view = backend.ok("GET", &path, None).await;
        if view["effectiveLeaderSessionId"] == primary {
            let detail = backend.ok("GET", &term_path, None).await;
            assert_eq!(detail["phase"], "failed");
            assert_eq!(detail["lastResult"]["code"], "handoff_failed");
            break;
        }
        assert!(Instant::now() < deadline, "候任退出后没有回滚：{view}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    backend.end(&primary).await;
}

#[tokio::test]
async fn dashboard_planning_and_review_commands_enforce_leader_and_expose_json_fields() {
    let backend = Backend::with_fake_shell();
    let (team, leader, worker) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let worker = backend.wake(&team, &worker).await;
    let base = backend.command_base();

    // 1. 舊用法分派 T01 不受影響，需求與批次為空，任務新欄位均為 null。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '基础结构' --prompt '保持兼容'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T01"), "{out}");

    let initial_detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let team_created_at = initial_detail["createdAt"].as_u64().unwrap();
    assert_eq!(initial_detail["requirements"], json!([]));
    assert_eq!(initial_detail["batches"], json!([]));
    assert_eq!(initial_detail["tasks"][0]["code"], "T01");
    assert!(initial_detail["tasks"][0]["requirementId"].is_null());
    assert!(initial_detail["tasks"][0]["batchId"].is_null());
    assert!(initial_detail["tasks"][0]["reworkOf"].is_null());
    assert!(initial_detail["tasks"][0]["latestReviewResult"].is_null());

    // 2. 成員不能執行需求、批次、任務歸類、審查結果或分派命令。
    for (cmd, expected_msg) in [
        (
            format!("{base} team requirement add --title '越权需求'"),
            "只有统筹可以管理需求",
        ),
        (
            format!("{base} team requirement set --id R1 --status done"),
            "只有统筹可以管理需求",
        ),
        (
            format!("{base} team batch open --title '越权批次'"),
            "只有统筹可以管理批次",
        ),
        (
            format!("{base} team batch set --id B1 --status merged"),
            "只有统筹可以管理批次",
        ),
        (
            format!("{base} team task set --task T01 --requirement ''"),
            "只有统筹可以更新任务归类",
        ),
        (
            format!("{base} team review-result --task T01 --must 0 --should 0 --optional 0 --verdict pass"),
            "只有统筹可以记录审查结果",
        ),
    ] {
        let (ok, err) = backend.run(&worker, &cmd).await;
        assert!(!ok && err.contains(expected_msg), "{cmd} -> {err}");
    }

    // 3. 統籌建立需求與批次（含補登指定時間成功與越界拒絕）。
    let too_early = team_created_at - 1;
    let (ok, err) = backend
        .run(
            &leader,
            &format!("{base} team requirement add --title '过早需求' --created-at {too_early}"),
        )
        .await;
    assert!(!ok && err.contains("不能早于团队创建时间"), "{err}");

    let too_late = tap_code_server::storage::now() + 3_600_000;
    let (ok, err) = backend
        .run(
            &leader,
            &format!("{base} team batch open --title '未来批次' --started-at {too_late}"),
        )
        .await;
    assert!(!ok && err.contains("不能晚于当前时间"), "{err}");

    let r1_created_iso = jiff::Timestamp::from_millisecond(team_created_at as i64)
        .unwrap()
        .to_string();
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team requirement add --title '团队面板' --quote '- 清晰看到项目的开发运转' --created-at '{r1_created_iso}'"
            ),
        )
        .await;
    assert!(ok && out.contains("已添加需求 R1：团队面板"), "{out}");

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team requirement add --title '次要需求'"),
        )
        .await;
    assert!(ok && out.contains("已添加需求 R2：次要需求"), "{out}");

    // 保留一個開放中的需求 R3（帶 quote）與進行中的批次 B3，驗證推送摘要只帶開放項且不含 quote。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team requirement add --title '持续开放需求' --quote '这段原话不应出现在摘要推送中'"),
        )
        .await;
    assert!(ok && out.contains("已添加需求 R3：持续开放需求"), "{out}");

    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team batch open --title '面板第一批' --requirement R1 --started-at {team_created_at}"
            ),
        )
        .await;
    assert!(
        ok && out.contains("已开启批次 B1（需求 R1）：面板第一批"),
        "{out}"
    );

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team batch open --title '跨需求整理'"),
        )
        .await;
    assert!(ok && out.contains("已开启批次 B2：跨需求整理"), "{out}");

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team batch open --title '进行中批次' --requirement R3"),
        )
        .await;
    assert!(
        ok && out.contains("已开启批次 B3（需求 R3）：进行中批次"),
        "{out}"
    );

    // 4. team assign 防重複判斷不含歸類欄位：重跑同一條 T01 派工只為補上 --batch B1 時，不應再派第二次！
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '基础结构' --prompt '保持兼容' --batch B1"
            ),
        )
        .await;
    assert!(
        ok && out.contains("任务 T01 已分派") && out.contains("team task set"),
        "{out}"
    );

    // 使用 team task set 補登 T01 歸類，且驗證 updated_at 不會被改動。
    let before_t01_updated = backend.ok("GET", &format!("/teams/{team}"), None).await["tasks"][0]
        ["updatedAt"]
        .as_u64()
        .unwrap();
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team task set --task T01 --requirement R1 --batch B1"),
        )
        .await;
    assert!(
        ok && out.contains("已更新任务 T01：需求 R1，批次 B1"),
        "{out}"
    );
    let after_t01_updated = backend.ok("GET", &format!("/teams/{team}"), None).await["tasks"][0]
        ["updatedAt"]
        .as_u64()
        .unwrap();
    assert_eq!(after_t01_updated, before_t01_updated);

    // 補登的審查不能早於任務建立（面板的一次通過率照審查時間取第一次）。
    let t01_created_at = initial_detail["tasks"][0]["createdAt"].as_u64().unwrap();
    if team_created_at < t01_created_at {
        let (ok, err) = backend
            .run(
                &leader,
                &format!("{base} team review-result --task T01 --must 1 --should 2 --optional 0 --verdict rework --at {team_created_at}"),
            )
            .await;
        assert!(
            !ok && err.contains("审查时间不能早于任务 T01 的创建时间"),
            "{err}"
        );
    }
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team review-result --task T01 --must 1 --should 2 --optional 0 --verdict rework --report /var/tmp/t01-v1.md --at {t01_created_at}"),
        )
        .await;
    assert!(
        ok && out.contains("已记录任务 T01 的审查结果：需返工"),
        "{out}"
    );

    // 錯誤路徑驗證：分派指向不存在的需求不會誤建任務，負數審查條數與非法批次合入參數均被攔截。
    let (ok, err) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '错误归类' --requirement R99"),
        )
        .await;
    assert!(!ok && err.contains("找不到需求 R99"), "{err}");

    let (ok, err) = backend
        .run(
            &leader,
            &format!("{base} team review-result --task T01 --must -1 --should 0 --optional 0 --verdict pass"),
        )
        .await;
    assert!(
        !ok && err.contains("必修、应修与可选条数不能为负数"),
        "{err}"
    );

    let (ok, err) = backend
        .run(
            &leader,
            &format!("{base} team batch set --id B1 --status integrating --merged 0874deff"),
        )
        .await;
    assert!(
        !ok && err.contains("只有将批次状态设为 merged 时才能指定 --merged 提交编号"),
        "{err}"
    );

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '补齐审查必修项' --prompt '修复 R-M1' --requirement R1 --batch B1 --rework-of T01 --stage develop"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T02"), "{out}");

    // 另建一筆不指定歸類的任務 T03，以及一筆經 HTTP POST /teams/{id}/tasks 帶歸類的任務 T04。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '顺手杂项'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T03"), "{out}");

    let http_task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({
                "title": "页面派发任务",
                "assigneeSessionId": worker,
                "requirementId": "R3",
                "batchId": "B3",
                "reworkOf": "T02"
            })),
        )
        .await;
    assert_eq!(http_task["code"], "T04");
    assert_eq!(http_task["requirementId"], "R3");
    assert_eq!(http_task["batchId"], "B3");
    assert_eq!(http_task["reworkOf"], "T02");

    // 第二次審查 T01 通過，並以指定時間推進 B1、B2、R1、R2 至結束狀態（保留 R3 與 B3 開放）。
    let finish_ms = tap_code_server::storage::now();
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team review-result --task T01 --must 0 --should 1 --optional 2 --verdict pass --report /var/tmp/t01-v2.md --at {finish_ms}"),
        )
        .await;
    assert!(
        ok && out.contains("已记录任务 T01 的审查结果：通过"),
        "{out}"
    );

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team batch set --id B1 --status merged --merged 0874deff --ended-at {finish_ms}"),
        )
        .await;
    assert!(
        ok && out.contains("已更新批次 B1：已合入（合并提交 0874deff）"),
        "{out}"
    );

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team batch set --id B2 --status cancelled"),
        )
        .await;
    assert!(ok && out.contains("已更新批次 B2：已取消"), "{out}");

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team requirement set --id R1 --status done --finished-at {finish_ms}"),
        )
        .await;
    assert!(ok && out.contains("已更新需求 R1：已完成"), "{out}");

    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team requirement set --id R2 --status cancelled"),
        )
        .await;
    assert!(ok && out.contains("已更新需求 R2：已取消"), "{out}");

    // 5. 驗證 team status --json：頂層帶完整清單（含原話與已結束項），summary 內不再重複帶 requirements 與 batches。
    let (ok, status_raw) = backend
        .run(&leader, &format!("{base} team status --json"))
        .await;
    assert!(ok, "{status_raw}");
    let status_json: Value = serde_json::from_str(&status_raw).unwrap();
    assert!(status_json["summary"].get("requirements").is_none());
    assert!(status_json["summary"].get("batches").is_none());

    let reqs = status_json["requirements"].as_array().unwrap();
    assert_eq!(reqs.len(), 3);
    assert_eq!(reqs[0]["id"], "R1");
    assert_eq!(reqs[0]["quote"], "- 清晰看到项目的开发运转");
    assert_eq!(reqs[0]["status"], "done");
    assert_eq!(reqs[0]["finishedAt"], finish_ms);
    assert_eq!(reqs[1]["id"], "R2");
    assert_eq!(reqs[1]["status"], "cancelled");
    assert_eq!(reqs[2]["id"], "R3");
    assert_eq!(reqs[2]["status"], "open");
    assert_eq!(reqs[2]["quote"], "这段原话不应出现在摘要推送中");

    let batches = status_json["batches"].as_array().unwrap();
    assert_eq!(batches.len(), 3);
    assert_eq!(batches[0]["id"], "B1");
    assert_eq!(batches[0]["status"], "merged");
    assert_eq!(batches[0]["mergedCommit"], "0874deff");
    assert_eq!(batches[0]["startedAt"], team_created_at);
    assert_eq!(batches[0]["endedAt"], finish_ms);
    assert_eq!(batches[1]["id"], "B2");
    assert_eq!(batches[1]["status"], "cancelled");
    assert_eq!(batches[2]["id"], "B3");
    assert_eq!(batches[2]["status"], "running");

    let tasks = status_json["tasks"].as_array().unwrap();
    assert_eq!(tasks.len(), 4);
    assert_eq!(tasks[0]["code"], "T01");
    assert!(tasks[0].get("latestReview").is_none());
    assert_eq!(tasks[0]["latestReviewResult"]["must"], 0);
    assert_eq!(tasks[0]["latestReviewResult"]["should"], 1);
    assert_eq!(tasks[0]["latestReviewResult"]["optional"], 2);
    assert_eq!(tasks[0]["latestReviewResult"]["verdict"], "pass");
    assert_eq!(
        tasks[0]["latestReviewResult"]["reportPath"],
        "/var/tmp/t01-v2.md"
    );
    assert_eq!(tasks[0]["latestReviewResult"]["createdAt"], finish_ms);
    assert!(tasks[1]["latestReviewResult"].is_null());

    // 6. 驗證推送用的團隊摘要（GET /teams）只含開放中的需求（且不含 quote）與進行中／整合中的批次；詳情接口（GET /teams/{id}）含完整清單。
    let list_view = backend.ok("GET", "/teams", None).await;
    let sum_reqs = list_view["teams"][0]["requirements"].as_array().unwrap();
    assert_eq!(sum_reqs.len(), 1);
    assert_eq!(sum_reqs[0]["id"], "R3");
    assert!(sum_reqs[0].get("quote").is_none());
    let sum_batches = list_view["teams"][0]["batches"].as_array().unwrap();
    assert_eq!(sum_batches.len(), 1);
    assert_eq!(sum_batches[0]["id"], "B3");

    let detail_view = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail_view["requirements"], status_json["requirements"]);
    assert_eq!(detail_view["batches"], status_json["batches"]);
    assert_eq!(
        detail_view["tasks"][0]["latestReviewResult"]["verdict"],
        "pass"
    );

    // 7. 驗證文字版 team status：不印「归类：未归类」，需求與批次只列開放項並寫「共 2 个已结束」。
    let (ok, text_status) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(ok, "{text_status}");
    assert!(
        text_status.contains("需求：\n- R3 持续开放需求：开放\n  共 2 个已结束"),
        "{text_status}"
    );
    assert!(!text_status.contains("R1 团队面板"), "{text_status}");
    assert!(
        text_status.contains("批次：\n- B3 进行中批次（需求 R3）：进行中\n  共 2 个已结束"),
        "{text_status}"
    );
    assert!(!text_status.contains("B1 面板第一批"), "{text_status}");
    assert!(
        text_status.contains("  归类：需求 R1，批次 B1，返工自 T01"),
        "{text_status}"
    );
    assert!(!text_status.contains("未归类"), "{text_status}");

    backend.end(&worker).await;
    backend.end(&leader).await;
}

#[tokio::test]
async fn acting_leader_can_manage_dashboard_planning_and_vacationing_primary_is_denied() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let created = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "临时统筹面板组",
                "autoWorktree": false,
                "notifyLeader": false,
                "members": [
                    {"displayName": "原统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "shell"},
                    {"displayName": "临时统筹", "agent": "shell"}
                ]
            })),
        )
        .await;
    let team = created["id"].as_str().unwrap().to_string();
    let primary = backend
        .wake(&team, created["members"][0]["sessionId"].as_str().unwrap())
        .await;
    let worker = backend
        .wake(&team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let deputy = backend
        .wake(&team, created["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let base = backend.command_base();

    let task = backend
        .ok(
            "POST",
            &format!("/teams/{team}/tasks"),
            Some(json!({ "title": "基础任务", "assigneeSessionId": worker })),
        )
        .await;
    assert_eq!(task["code"], "T01");

    let db = rusqlite::Connection::open(backend.data.path().join("tap-code.sqlite3")).unwrap();
    db.execute(
        "UPDATE team_members SET role='acting_leader' WHERE team_id=?1 AND session_id=?2",
        rusqlite::params![&team, &deputy],
    )
    .unwrap();
    let now_ms = tap_code_server::storage::now();
    db.execute(
        "INSERT INTO team_leader_terms(
            term_id, team_id, primary_session_id, deputy_session_id,
            phase, effective_holder_id, epoch, start_request_id, created_at, started_at, handoff_revision
         ) VALUES ('term-dash', ?1, ?2, ?3, 'active', ?3, 1, 'start-dash', ?4, ?4, 1)",
        rusqlite::params![&team, &primary, &deputy, now_ms],
    )
    .unwrap();
    drop(db);

    // 休假中的原統籌執行面板命令應被拒絕。
    let (ok, err) = backend
        .run(
            &primary,
            &format!("{base} team requirement add --title '休假期间尝试添加'"),
        )
        .await;
    assert!(!ok && err.contains("只有统筹可以管理需求"), "{err}");

    // 當值臨時統籌可正常執行全部面板命令與指定時間參數。
    let team_created_at = created["createdAt"].as_u64().unwrap();
    let (ok, out) = backend
        .run(
            &deputy,
            &format!(
                "{base} team requirement add --title '临时统筹新增需求' --created-at {team_created_at}"
            ),
        )
        .await;
    assert!(ok && out.contains("已添加需求 R1"), "{out}");

    let (ok, out) = backend
        .run(
            &deputy,
            &format!(
                "{base} team batch open --title '临时统筹批次' --requirement R1 --started-at {team_created_at}"
            ),
        )
        .await;
    assert!(ok && out.contains("已开启批次 B1"), "{out}");

    let (ok, out) = backend
        .run(
            &deputy,
            &format!("{base} team task set --task T01 --requirement R1 --batch B1"),
        )
        .await;
    assert!(ok && out.contains("已更新任务 T01"), "{out}");

    let t01_created_at = backend.ok("GET", &format!("/teams/{team}"), None).await["tasks"][0]
        ["createdAt"]
        .as_u64()
        .unwrap();
    let (ok, out) = backend
        .run(
            &deputy,
            &format!("{base} team review-result --task T01 --must 0 --should 0 --optional 1 --verdict pass --at {t01_created_at}"),
        )
        .await;
    assert!(
        ok && out.contains("已记录任务 T01 的审查结果：通过"),
        "{out}"
    );

    backend.end(&primary).await;
    backend.end(&worker).await;
    backend.end(&deputy).await;
}

/// 清理本測試專屬資料目錄對應的成員 slice（`tapcode-members-<hash>.slice`）。
/// 絕不對共用的上層 slice（`tapcode-members.slice`、`tapcode.slice`）呼叫 `stop` 或 `reset_failed`，
/// 以免同機其他後端（包含正式服務）底下的成員 scope 與 CLI 被連帶結束。
#[cfg(target_os = "linux")]
struct MemberSliceCleanup {
    manager: tap_code_server::system::cgroup::Manager,
    slice: Option<String>,
}

#[cfg(target_os = "linux")]
impl Drop for MemberSliceCleanup {
    fn drop(&mut self) {
        use tap_code_server::system::cgroup;
        let Some(slice) = self.slice.as_deref() else {
            return;
        };
        let _ = cgroup::stop(self.manager, slice);
        let _ = cgroup::reset_failed(self.manager, slice);
        let _ = cgroup::revert(self.manager, slice);
    }
}

/// 成員會話放進有記憶體上限的 scope：
/// 1. 統籌不包，成員包進 `tapcode-m-*.scope` 且 `memberLimit.state == "protected"`；
/// 2. 成員子程序配置超過上限被系統結束時，CLI 存活、時間線記超量事件、成員佇列收到通知訊息；
/// 3. SIGKILL 後端並重啟後，同一 scope 裡的成員會話成功接回、`oomKills` 維持原值不重複通知。
/// 只在設了 `TAP_CODE_CGROUP_TEST=1` 時執行（需要可開 systemd 暫時單元的 Linux 主機）。
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread")]
async fn member_scope_notifies_on_oom_and_reattaches_after_backend_restart() {
    use tap_code_server::system::cgroup;
    use tap_code_server::teams::member_limits;

    if std::env::var_os("TAP_CODE_CGROUP_TEST").is_none() {
        return;
    }

    let manager = cgroup::probe().expect("執行機應支援 systemd cgroup v2 記憶體上限");
    // 先宣告清理守衛，確保 backend 先 drop 結束所有會話後才收掉本測試自己的 slice 與執行期設定。
    let mut cleanup = MemberSliceCleanup {
        manager,
        slice: None,
    };

    let (mut backend, mut command) = Backend::configured(true, |command, _| {
        command.env("TAP_CODE_MEMBER_LIMITS", "on");
    });
    cleanup.slice = Some(member_limits::slice_name(backend.data.path()));

    // 等待背景 cgroup 探測完成。
    let start = Instant::now();
    loop {
        let limits = backend.ok("GET", "/system/member-limits", None).await;
        if limits["capability"] == "cgroup" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{limits}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    // 設小上限便於穩定觸發子程序 OOM（單成員 64 MiB、合計 128 MiB）。
    backend
        .ok(
            "PUT",
            "/system/member-limits",
            Some(json!({
                "memberMemoryMax": 64u64 * 1024 * 1024,
                "membersMemoryMax": 128u64 * 1024 * 1024,
                "wakeMinAvailable": 64u64 * 1024 * 1024
            })),
        )
        .await;

    let (team, leader, member) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let worker = backend.wake(&team, &member).await;

    // 1. 確認成員受保護、統籌不進成員 scope。
    let start = Instant::now();
    let snapshot = loop {
        let s = backend.session(&worker).await;
        if s["memberLimit"]["state"].is_string() {
            break s;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{s}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    };
    assert_eq!(snapshot["memberLimit"]["state"], "protected", "{snapshot}");
    assert!(
        backend.session(&leader).await["memberLimit"].is_null(),
        "统筹不应套用成员内存上限"
    );

    // 2. 觸發成員子程序配置 128 MiB 超限被核心結束，CLI 維持存活。
    let (ok, _) = backend
        .run(
            &worker,
            "x=$(head -c 134217728 /dev/zero | tr '\\000' a); echo survived",
        )
        .await;
    assert!(!ok, "超过单成员上限的子进程应被系统结束");

    // 確認團隊時間線出現超量事件。
    let start = Instant::now();
    let initial_oom_events = loop {
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        let matches: Vec<&Value> = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| {
                e["payload"]["text"]
                    .as_str()
                    .is_some_and(|t| t.contains("超过内存上限"))
            })
            .collect();
        if !matches.is_empty() {
            break matches.len();
        }
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "未出现超量时间线事件"
        );
        tokio::time::sleep(Duration::from_millis(300)).await;
    };

    // 確認成員會話佇列收到超量通知訊息且 oomKills >= 1。
    let after_oom = backend.session(&worker).await;
    let kills_before_restart = after_oom["memberLimit"]["oomKills"].as_u64().unwrap_or(0);
    assert!(kills_before_restart >= 1, "{after_oom}");
    let has_notice = after_oom["queue"].as_array().is_some_and(|items| {
        items.iter().any(|item| {
            item["teamKind"] == "notice"
                && item["text"].as_str().is_some_and(|text| {
                    text.contains("【资源提醒】") && text.contains("超过内存上限")
                })
        })
    });
    assert!(has_notice, "成员队列应收到超量通知：{after_oom}");

    // CLI 仍存活可執行命令。
    let (ok, out) = backend.run(&worker, "echo alive-before-restart").await;
    assert!(ok && out == "alive-before-restart", "{ok} {out:?}");

    // 3. SIGKILL 後端並以相同資料目錄重啟，確認同一 scope 裡的成員會話成功接回且不重複發超量通知。
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    (backend.child, backend.address) = Backend::spawn(&mut command);

    let start = Instant::now();
    let reattached = loop {
        let s = backend.session(&worker).await;
        if s["status"] == "running" && s["memberLimit"]["state"] == "protected" {
            break s;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{s}");
        tokio::time::sleep(Duration::from_millis(300)).await;
    };
    assert_eq!(
        reattached["memberLimit"]["oomKills"].as_u64(),
        Some(kills_before_restart),
        "重启接回后 oomKills 应维持原值：{reattached}"
    );
    let (ok, out) = backend.run(&worker, "echo alive").await;
    assert!(ok && out == "alive", "{ok} {out:?}");

    // 稍等一個輪詢週期，確認重啟接回不會對既有 oom_kill 重複寫入時間線通知。
    tokio::time::sleep(Duration::from_secs(6)).await;
    let detail_after = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let oom_events_after = detail_after["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| {
            e["payload"]["text"]
                .as_str()
                .is_some_and(|t| t.contains("超过内存上限"))
        })
        .count();
    assert_eq!(
        oom_events_after, initial_oom_events,
        "后端重启接回不应重复通知既有 OOM 次数"
    );

    backend.end(&leader).await;
    backend.end(&worker).await;
}

/// 成員 CLI 本身超過單成員上限被核心直接結束，且其 scope 已被 `--collect` 回收時：
/// 1. 團隊尚未喚醒受保護成員（slice 尚未建立）時，輪詢不會每秒執行 `systemctl show`；
/// 2. CLI 本身配置超限被系統結束後，時間線正確歸因為「超过内存上限（0.06 GB）」，不誤判為「所有成员合计内存已达上限」；
/// 3. CLI 結束且無其他受保護成員後，輪詢不再重複呼叫 `systemctl show`。
/// 只在設了 `TAP_CODE_CGROUP_TEST=1` 時執行。
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread")]
async fn member_cli_killed_by_member_limit_reports_member_limit_and_throttles_systemctl() {
    use tap_code_server::system::cgroup;
    use tap_code_server::teams::member_limits;

    if std::env::var_os("TAP_CODE_CGROUP_TEST").is_none() {
        return;
    }

    let manager = cgroup::probe().expect("執行機應支援 systemd cgroup v2 記憶體上限");
    let mut cleanup = MemberSliceCleanup {
        manager,
        slice: None,
    };

    let (backend, _command) = Backend::configured(false, |command, root| {
        std::fs::create_dir_all(root.join("sessions")).unwrap();
        let cli = root.join("claude");
        write_executable_script(
            &cli,
            r#"#!/bin/sh
if [ "${1:-}" = "--version" ]; then echo '2.1.152'; exit 0; fi
i=0
while [ ! -f "$CLAUDE_CONFIG_DIR/trigger-oom" ] && [ "$i" -lt 300 ]; do
  sleep 0.1
  i=$((i + 1))
done
x=$(head -c 134217728 /dev/zero | tr '\000' a)
echo survived > "$CLAUDE_CONFIG_DIR/survived"
exec sleep 60
"#,
            "--version",
        );
        let ctl = root.join("systemctl");
        write_executable_script(
            &ctl,
            r#"#!/bin/sh
if [ "${1:-}" = "--tap-probe-ready" ]; then exit 0; fi
echo "$*" >> "$CLAUDE_CONFIG_DIR/systemctl.log"
exec /usr/bin/systemctl "$@"
"#,
            "--tap-probe-ready",
        );
        command
            .env("HOME", root)
            .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
            .env("CLAUDE_CONFIG_DIR", root)
            .env("TAP_CODE_HOLD", "1")
            .env("TAP_CODE_MEMBER_LIMITS", "on")
            .env_remove("TAP_CODE_SESSION");
    });
    cleanup.slice = Some(member_limits::slice_name(backend.data.path()));

    let root = backend.commands.path().to_owned();
    let shows = || {
        std::fs::read_to_string(root.join("systemctl.log"))
            .unwrap_or_default()
            .lines()
            .filter(|line| line.starts_with("show -p ControlGroup"))
            .count()
    };

    let start = Instant::now();
    loop {
        let limits = backend.ok("GET", "/system/member-limits", None).await;
        if limits["capability"] == "cgroup" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{limits}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    backend
        .ok(
            "PUT",
            "/system/member-limits",
            Some(json!({
                "memberMemoryMax": 64u64 * 1024 * 1024,
                "membersMemoryMax": 128u64 * 1024 * 1024,
                "wakeMinAvailable": 64u64 * 1024 * 1024
            })),
        )
        .await;

    let project = backend.project_id().await;
    let detail = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "上限归因测试",
                "autoWorktree": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "claude", "useWorktree": false}
                ]
            })),
        )
        .await;
    let team = detail["id"].as_str().unwrap().to_string();
    let member_session = detail["members"][1]["sessionId"].as_str().unwrap();

    // 1. 成員尚未喚醒、slice 尚未建立時，不應每秒呼叫 systemctl show。
    let idle_before = shows();
    tokio::time::sleep(Duration::from_secs(6)).await;
    assert_eq!(
        shows() - idle_before,
        0,
        "尚无受保护成员时不应重复执行 systemctl show"
    );

    // 2. 喚醒假 claude 並等待其進入受保護 scope（同時建立 slice 基準快照）。
    let worker = backend.wake(&team, member_session).await;
    let start = Instant::now();
    loop {
        let s = backend.session(&worker).await;
        if s["memberLimit"]["state"] == "protected" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{s}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    // 觸發 CLI 本身配置 128 MiB 超過單成員 64 MiB 上限。
    std::fs::write(root.join("trigger-oom"), "go\n").unwrap();

    let start = Instant::now();
    loop {
        let s = backend.session(&worker).await;
        if s["status"] != "running" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{s}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(
        !root.join("survived").exists(),
        "超过单成员上限的 CLI 应已被系统结束"
    );

    // 確認時間線記下單成員上限事件，且絕不誤判為合計上限。
    let start = Instant::now();
    let texts = loop {
        let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
        let matches: Vec<String> = detail["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|e| e["payload"]["text"].as_str().map(str::to_string))
            .filter(|t| t.contains("上限") && t.contains("被系统结束"))
            .collect();
        if !matches.is_empty() {
            break matches;
        }
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "未出现会话因内存上限被结束的时间线事件：{detail}"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
    };
    assert!(
        texts
            .iter()
            .any(|t| t.contains("成员「成员」的会话因超过内存上限（0.06 GB）被系统结束")),
        "应归因为单成员上限，实际事件：{texts:?}"
    );
    assert!(
        texts
            .iter()
            .all(|t| !t.contains("所有成员合计内存已达上限") && !t.contains("不一定是造成超量")),
        "单成员超限不得误判为合计上限，实际事件：{texts:?}"
    );

    // 3. 受保護成員結束後不再重複查詢 slice。
    let after_end = shows();
    tokio::time::sleep(Duration::from_secs(6)).await;
    assert_eq!(
        shows() - after_end,
        0,
        "受保护成员全部结束后不应继续执行 systemctl show"
    );
}

/// PUT `/api/v1/system/member-limits` 保存前比對實際記憶體用量：
/// 1. 每人上限低於執行中成員 scope 目前用量：回 400（`limit_below_current_usage`），不寫入設定且 scope `memory.max` 不變；
/// 2. 合計上限低於成員 slice 目前用量：回 400，不寫入設定且 slice `memory.max` 不變；
/// 3. 調高至高於目前用量：回 200，執行中的成員 scope `memory.max` 立即套用新值且 CLI 維持存活。
/// 只在設了 `TAP_CODE_CGROUP_TEST=1` 時執行。
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread")]
async fn put_member_limits_rejects_below_usage_and_updates_running_scope() {
    use tap_code_server::system::cgroup;
    use tap_code_server::teams::member_limits;

    if std::env::var_os("TAP_CODE_CGROUP_TEST").is_none() {
        return;
    }

    const MIB: u64 = 1024 * 1024;
    let manager = cgroup::probe().expect("執行機應支援 systemd cgroup v2 記憶體上限");
    let mut cleanup = MemberSliceCleanup {
        manager,
        slice: None,
    };
    let (backend, _command) = Backend::configured(true, |command, _| {
        command.env("TAP_CODE_MEMBER_LIMITS", "on");
    });
    let slice = member_limits::slice_name(backend.data.path());
    cleanup.slice = Some(slice.clone());

    let start = Instant::now();
    loop {
        let limits = backend.ok("GET", "/system/member-limits", None).await;
        if limits["capability"] == "cgroup" {
            assert_eq!(limits["wakeCheck"], true, "{limits}");
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{limits}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    backend
        .ok(
            "PUT",
            "/system/member-limits",
            Some(json!({
                "memberMemoryMax": 512 * MIB,
                "membersMemoryMax": 1024 * MIB,
                "wakeMinAvailable": 64 * MIB
            })),
        )
        .await;

    let (team, leader, member) = backend.shell_team().await;
    let leader = backend.wake(&team, &leader).await;
    let worker = backend.wake(&team, &member).await;
    let start = Instant::now();
    loop {
        let s = backend.session(&worker).await;
        if s["memberLimit"]["state"] == "protected" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(30), "{s}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    // 在成員 scope 裡常駐一個佔約 150 MiB 的背景程序，供比對保存前用量與驗證即時套用。
    let marker = backend.commands.path().join("held-memory");
    let (ok, out) = backend
        .run(
            &worker,
            &format!(
                "sh -c 'x=$(head -c 157286400 /dev/zero | tr \"\\000\" a); echo held > {}; sleep 600' >/dev/null 2>&1 & echo started",
                marker.display()
            ),
        )
        .await;
    assert!(ok, "{out}");
    let start = Instant::now();
    while !marker.exists() {
        assert!(start.elapsed() < Duration::from_secs(30), "未能配置内存");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    let slice_dir = cgroup::control_group(manager, &slice)
        .unwrap()
        .expect("找不到本测试成员 slice 群组目录");
    let scope_dir = std::fs::read_dir(&slice_dir)
        .unwrap()
        .flatten()
        .map(|entry| entry.path())
        .find(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("tapcode-m-") && name.ends_with(".scope"))
        })
        .expect("找不到成员 scope 目录");
    let read = |dir: &Path, name: &str| {
        std::fs::read_to_string(dir.join(name))
            .unwrap()
            .trim()
            .to_string()
    };
    let scope_current: u64 = read(&scope_dir, "memory.current").parse().unwrap();
    let slice_current: u64 = read(&slice_dir, "memory.current").parse().unwrap();
    assert!(
        scope_current >= 100 * MIB,
        "scope 用量过低：{scope_current}"
    );

    // 1. 每人上限低於目前用量：回 400、不寫入資料庫，scope 的 memory.max 維持原值。
    let low_member = (scope_current / 2 / MIB).max(64) * MIB;
    let (status, body) = backend
        .call(
            "PUT",
            "/system/member-limits",
            Some(json!({ "memberMemoryMax": low_member })),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    assert_eq!(body["code"], "limit_below_current_usage", "{body}");
    let get = backend.ok("GET", "/system/member-limits", None).await;
    assert_eq!(get["settings"]["memberMemoryMax"], 512 * MIB, "{get}");
    assert_eq!(read(&scope_dir, "memory.max"), (512 * MIB).to_string());

    // 2. 合計上限低於 slice 目前用量：回 400、不寫入資料庫，slice 的 memory.max 維持原值。
    let low_total = (slice_current / 2 / MIB).max(64) * MIB;
    let (status, body) = backend
        .call(
            "PUT",
            "/system/member-limits",
            Some(json!({
                "memberMemoryMax": low_total,
                "membersMemoryMax": low_total
            })),
        )
        .await;
    assert_eq!(status, 400, "{body}");
    assert_eq!(body["code"], "limit_below_current_usage", "{body}");
    let get = backend.ok("GET", "/system/member-limits", None).await;
    assert_eq!(get["settings"]["membersMemoryMax"], 1024 * MIB, "{get}");
    assert_eq!(read(&slice_dir, "memory.max"), (1024 * MIB).to_string());

    // 3. 調整為高於目前用量：回 200，執行中的 scope 立即生效且 CLI 仍可正常回應。
    let high_member = (scope_current / MIB + 128) * MIB;
    let (status, body) = backend
        .call(
            "PUT",
            "/system/member-limits",
            Some(json!({ "memberMemoryMax": high_member })),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(read(&scope_dir, "memory.max"), high_member.to_string());
    let (ok, out) = backend.run(&worker, "echo alive").await;
    assert!(ok && out == "alive", "{ok} {out:?}");

    backend.end(&leader).await;
    backend.end(&worker).await;
}

#[tokio::test]
async fn leader_reviews_and_private_interviews_follow_the_selected_seat() {
    let backend = Backend::with_fake_shell();
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "评价访谈",
            false,
            &[("原统筹", false), ("评价成员甲", false), ("代理乙", false)],
        )
        .await;
    let path = format!("/teams/{team}");
    assert!(backend.ok("GET", &path, None).await["lastLeaderTermId"].is_null());
    let leader = backend.wake(&team, &members[0]).await;
    let deputy = backend.wake(&team, &members[2]).await;
    let db = seed_leader_term(&backend, &team, &leader, &deputy);
    let request = format!("{path}/reviews/request-leader");
    let interview = format!("{path}/reviews/interview");
    let ask = |reviewer: &str, target: &str| {
        Some(json!({"reviewerSessionId":reviewer,"targetSessionId":target}))
    };
    assert_eq!(
        backend
            .call("POST", &request, ask(&leader, &deputy))
            .await
            .0,
        400
    );
    db.execute(
        "UPDATE team_members SET vacation_since=?1 WHERE team_id=?2 AND session_id=?3",
        rusqlite::params![tap_code_server::storage::now(), team, members[1]],
    )
    .unwrap();
    db.execute_batch("CREATE TRIGGER reject_private_request BEFORE INSERT ON team_leader_review_requests BEGIN SELECT RAISE(ABORT,'fixture'); END;").unwrap();
    assert_eq!(
        backend
            .call("POST", &request, ask(&members[1], &leader))
            .await
            .0,
        500
    );
    let awakened = backend.ok("GET", &path, None).await;
    let awakened = awakened["members"][1]["sessionId"].as_str().unwrap();
    assert!(backend.queued(awakened).await.is_empty());
    db.execute_batch("DROP TRIGGER reject_private_request")
        .unwrap();
    let r = backend
        .ok("POST", &request, ask(&members[1], &leader))
        .await;
    let worker = r["reviewerSessionId"].as_str().unwrap();
    assert_ne!(worker, members[1]);
    assert_eq!(backend.ok("POST", &request, ask(worker, &leader)).await, r);
    assert_eq!(
        backend
            .ok("POST", &request, ask(&members[1], &leader))
            .await,
        r
    );
    let d = backend.ok("POST", &request, ask(worker, &deputy)).await;
    assert_eq!(d["termId"], team);
    assert_eq!(d["targetRole"], "acting_leader");
    let base = backend.command_base();
    let command = |sid: &str, req: &str, score: u8| {
        format!("{base} team review --to '{sid}' --request '{req}' --score {score} --comment '独立评语{score}'")
    };
    let (ok, _) = backend
        .run(
            worker,
            &command(&deputy, r["requestId"].as_str().unwrap(), 72),
        )
        .await;
    assert!(!ok);
    let pending = backend.ok("GET", &path, None).await;
    let row = |v: &Value, sid: &str| {
        v["members"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["sessionId"] == sid)
            .unwrap()
            .clone()
    };
    assert_eq!(
        row(&pending, worker)["pendingLeaderReviews"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert!(row(&pending, worker)["vacation"]["since"].is_u64());
    assert_eq!(row(&pending, &leader)["pendingReview"], true);
    for (sid, req, score) in [(&leader, &r, 72), (&deputy, &d, 83)] {
        let cmd = command(sid, req["requestId"].as_str().unwrap(), score);
        let (ok, text) = backend.run(worker, &cmd).await;
        assert!(ok, "{text}");
        assert!(!backend.run(worker, &cmd).await.0);
    }
    for sid in [worker, &leader, &deputy] {
        let (ok, text) = backend
            .run(sid, &format!("{base} team status --json"))
            .await;
        assert!(ok, "{text}");
        let status: Value = serde_json::from_str(&text).unwrap();
        for seat in [&leader, &deputy] {
            let m = row(&status["summary"], seat);
            for field in [
                "latestReview",
                "averageScore",
                "reviewCount",
                "pendingReview",
                "pendingReviewAt",
            ] {
                assert!(m.get(field).is_none(), "{field}");
            }
        }
        let (ok, text) = backend.run(sid, &format!("{base} team status")).await;
        assert!(ok && !text.contains("最近评价："));
    }
    let view = backend.ok("GET", &path, None).await;
    assert_eq!(view["lastLeaderTermId"], team);
    assert_eq!(view["reviewableLeaders"].as_array().unwrap().len(), 2);
    assert_eq!(
        row(&view, &leader)["latestReview"]["reviewerName"],
        "评价成员甲"
    );
    assert_eq!(
        row(&view, &deputy)["latestReview"]["reviewerSessionId"],
        worker
    );
    assert_eq!(row(&view, &leader)["averageScore"], 72.0);
    assert_eq!(row(&view, &deputy)["reviewCount"], 1);
    let (code, err) = backend
        .call("POST", &interview, Some(json!({"targetSessionId":leader})))
        .await;
    assert_eq!(code, 409, "{err}");
    assert!(err.to_string().contains("原统筹休假中"));
    for (phase, sid) in [("handingOver", &leader), ("returning", &deputy)] {
        db.execute(
            "UPDATE team_leader_terms SET phase=?2 WHERE team_id=?1",
            rusqlite::params![team, phase],
        )
        .unwrap();
        let (code, err) = backend
            .call("POST", &interview, Some(json!({"targetSessionId":sid})))
            .await;
        assert_eq!(code, 409, "{err}");
        assert!(err.to_string().contains("交接"));
    }
    for (suffix, body) in [
        (
            "request-leader",
            json!({"reviewerSessionId":worker,"targetSessionId":leader}),
        ),
        ("interview", json!({"targetSessionId":leader})),
    ] {
        assert_eq!(
            backend
                .call(
                    "POST",
                    &format!("/teams/absent/reviews/{suffix}"),
                    Some(body)
                )
                .await
                .0,
            404
        );
    }
    db.execute(
        "UPDATE team_leader_terms SET ended_at=?2 WHERE team_id=?1",
        rusqlite::params![team, tap_code_server::storage::now()],
    )
    .unwrap();
    let ended = backend
        .ok("GET", &format!("{path}/leader-leave/{team}"), None)
        .await;
    assert_eq!(ended["phase"], "returned");
    let second = backend.ok("POST", &request, ask(worker, &deputy)).await;
    assert_eq!(second["termId"], team);
    assert!(
        backend
            .run(
                worker,
                &command(&deputy, second["requestId"].as_str().unwrap(), 95)
            )
            .await
            .0
    );
    let history = format!("{path}/reviews?member={deputy}");
    let reviews = backend.ok("GET", &history, None).await["reviews"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(reviews[0]["score"], 95);
    assert_eq!(reviews[1]["termId"], team);
    let latest = backend
        .ok("POST", &interview, Some(json!({"targetSessionId":deputy})))
        .await;
    assert_eq!(latest["reviewIds"], json!([reviews[0]["id"]]));
    let ask=backend.ok("POST",&interview,Some(json!({"targetSessionId":deputy,"reviewIds":[reviews[1]["id"],reviews[0]["id"]],"question":"下次如何改进？"}))).await;
    let q = backend.queued(&deputy).await.join("\n");
    assert!(
        q.contains("团队成员评价")
            && q.contains("独立评语95")
            && q.contains("独立评语83")
            && q.contains("下次如何改进？")
            && !q.contains("评价成员甲")
    );
    let reflect = format!(
        "{base} team review-reflect --interview {} --summary '具体改进计划'",
        ask["id"].as_str().unwrap()
    );
    assert!(!backend.run(worker, &reflect).await.0);
    assert!(backend.run(&deputy, &reflect).await.0);
    let events = backend.ok("GET", &path, None).await["events"].to_string();
    assert!(!events.contains(ask["id"].as_str().unwrap()) && !events.contains("已收到反思结论"));
    let history = backend.ok("GET", &history, None).await;
    assert_eq!(history["interviews"][0]["status"], "replied");
    assert_eq!(history["interviews"][0]["replyText"], "具体改进计划");
    assert!(history["interviews"][0]["repliedAt"].is_u64());
    let member_review = backend
        .run(
            &leader,
            &format!("{base} team review --to {worker} --score 88 --comment '成员工作评价'"),
        )
        .await;
    assert!(member_review.0, "{}", member_review.1);
    let invalid = backend
        .call(
            "POST",
            &interview,
            Some(json!({"targetSessionId":worker,"reviewIds":[reviews[0]["id"]]})),
        )
        .await;
    assert_eq!(invalid.0, 400);
    let session = backend
        .ok(
            "POST",
            &interview,
            Some(json!({"targetSessionId":worker,"reviewIds":[]})),
        )
        .await;
    assert_eq!(session["targetRole"], "member");
    assert!(backend
        .queued(worker)
        .await
        .iter()
        .any(|t| t.contains("成员工作评价") && t.contains("请针对评价指出的优点与不足分析原因")));
    db.execute("INSERT INTO team_members(team_id,session_id,display_name,role) VALUES(?1,'missing-session','已删除会话','member')",[&team]).unwrap();
    db.execute("INSERT INTO team_reviews(id,team_id,member_session_id,reviewer_session_id,score,comment,created_at) VALUES('missing-review',?1,'missing-session',?2,60,'历史评价',10)",rusqlite::params![team,leader]).unwrap();
    let (code, err) = backend
        .call(
            "POST",
            &interview,
            Some(json!({"targetSessionId":"missing-session"})),
        )
        .await;
    assert_eq!(code, 400);
    assert!(err.to_string().contains("目标会话已删除，无法启动"));
    let info = backend.ok("GET", "/info", None).await;
    assert_eq!(info["capabilities"]["teamLeaderReviews"], true);
    assert_eq!(info["capabilities"]["teamReviewInterviews"], true);
    assert!(backend.tasks(&team).await.is_empty());
}

#[tokio::test]
async fn blocked_tasks_continue_in_place_and_followup_assignments_clear_alerts() {
    let b = Backend::with_fake_shell();
    let project = b.project_id().await;
    let (team, ids) = b
        .team_of(
            &project,
            "续派组",
            false,
            &[("Lead", false), ("A", false), ("B", false)],
        )
        .await;
    let lead = b.wake(&team, &ids[0]).await;
    let worker = b.wake(&team, &ids[1]).await;
    let base = b.command_base();
    let run = async |sid: &str, args: &str| {
        let (ok, text) = b.run(sid, &format!("{base} team {args}")).await;
        assert!(ok, "{text}");
    };
    run(&lead, "assign --to A --title 原任务").await;
    let first = b.tasks(&team).await.remove(0);
    let pause = "report --task T01 --status blocked --summary 等待裁示";
    let url = format!("/teams/{team}/tasks");
    let (status, _) = b
        .call(
            "POST",
            &url,
            Some(json!({"task":"T01","reworkOf":"T01","prompt":"继续"})),
        )
        .await;
    assert_eq!(status, 400);
    let (status, error) = b
        .call(
            "POST",
            &url,
            Some(json!({"task":"T01","assigneeSessionId":"不存在的成员"})),
        )
        .await;
    assert_eq!(status, 400);
    assert!(error.to_string().contains("不在团队中") && !error.to_string().contains("team status"));
    for body in [json!({"task":"T01"}), json!({"now":true})] {
        assert_eq!(
            b.call("POST", "/teams/missing/tasks", Some(body)).await.0,
            404
        );
    }
    // 尚未送達的原單續派仍是 pending；同席恢復測試則使用已送達的任務。
    let pending = b
        .ok("POST", &url, Some(json!({"task":"T01","prompt":"补充"})))
        .await;
    assert_eq!(pending["status"], "pending");
    assert!(pending["deliveredAt"].is_null());
    let db = rusqlite::Connection::open(b.data.path().join("tap-code.sqlite3")).unwrap();
    db.execute(
        "UPDATE team_tasks SET delivered_at=200,status='running' WHERE team_id=?1 AND code='T01'",
        [&team],
    )
    .unwrap();
    db.execute("INSERT INTO team_requirements(team_id,id,title,created_at,updated_at) VALUES(?1,'R1','需求',1,1)",[&team]).unwrap();
    db.execute("INSERT INTO team_batches(team_id,id,title,started_at,updated_at) VALUES(?1,'B1','批次',1,1)",[&team]).unwrap();
    run(&worker, pause).await;
    run(
        &lead,
        "assign --task T01 --prompt 继续执行 --requirement R1 --batch B1",
    )
    .await;
    let tasks = b.tasks(&team).await;
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0]["id"], first["id"]);
    assert_eq!(tasks[0]["title"], "原任务");
    assert_eq!(tasks[0]["status"], "running");
    assert_eq!(tasks[0]["requirementId"], "R1");
    assert_eq!(tasks[0]["batchId"], "B1");
    assert!(b
        .queued(&worker)
        .await
        .iter()
        .any(|t| t.contains("继续执行")));
    run(&worker, pause).await;
    let (code, resumed) = b
        .call(
            "POST",
            &url,
            Some(json!({"task":"T01","prompt":"页面继续"})),
        )
        .await;
    assert_eq!(code, 200, "{resumed}");
    assert_eq!(resumed["id"], first["id"]);
    assert_eq!(resumed["status"], "running");
    run(&worker, pause).await;
    run(
        &lead,
        "assign --to B --title 返工 --rework-of T01 --stage develop",
    )
    .await;
    assert_eq!(
        b.tasks(&team)
            .await
            .iter()
            .find(|t| t["code"] == "T01")
            .unwrap()["status"],
        "running"
    );
    run(&worker, pause).await;
    run(&lead, "assign --to A --title 接续").await;
    assert_eq!(
        b.tasks(&team)
            .await
            .iter()
            .find(|t| t["code"] == "T01")
            .unwrap()["status"],
        "running"
    );
    db.execute(
        "UPDATE team_tasks SET delivered_at=100,status='running' WHERE team_id=?1 AND code='T02'",
        [&team],
    )
    .unwrap();
    run(&lead, "assign --task T01 --to B --prompt 转交").await;
    let tasks = b.tasks(&team).await;
    assert_eq!(tasks.len(), 3);
    let moved = tasks.iter().find(|t| t["code"] == "T01").unwrap();
    assert_eq!(moved["status"], "pending");
    assert!(moved["deliveredAt"].is_null());
    assert_eq!(moved["batchId"], "B1");
    assert_eq!(moved["requirementId"], "R1");
    let sid = moved["assigneeSessionId"].as_str().unwrap();
    let report = b
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({"sessionId":sid,"summary":"原在执行的工作"})),
        )
        .await;
    assert_eq!(
        report["taskId"],
        tasks.iter().find(|t| t["code"] == "T02").unwrap()["id"]
    );
    assert_ne!(
        tasks.iter().find(|t| t["code"] == "T01").unwrap()["assigneeSessionId"],
        worker
    );
    run(&lead,"report --task T01 --status done --summary 完成 --commit 无 --changes 已核对 --verification 已核对 --notes 无").await;
    let (ok, msg) = b
        .run(
            &lead,
            &format!("{base} team assign --task T01 --prompt 继续"),
        )
        .await;
    assert!(!ok && msg.contains("已完成"), "{msg}");
    for args in ["assign --task T01 --rework-of T01", "assign --to A"] {
        assert!(!b.run(&lead, &format!("{base} team {args}")).await.0);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn continuation_is_attributed_to_new_seat_only_after_actual_delivery() {
    use std::fs;
    let b = Backend::launch_with_isolated_home(true, true);
    b.fake_cli("agy").await;
    let project = b.project_id().await;
    let created=b.ok("POST","/teams",Some(json!({"projectId":project,"name":"续派归属","autoWorktree":false,
        "members":[{"displayName":"统筹","agent":"shell"},{"displayName":"A","agent":"agy"},{"displayName":"B","agent":"agy"}]}))).await;
    let team = created["id"].as_str().unwrap();
    let url = format!("/teams/{team}/tasks");
    let a = b
        .wake(team, created["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let target = b
        .wake(team, created["members"][2]["sessionId"].as_str().unwrap())
        .await;
    let issue = async |sid: &str, title: &str| {
        b.ok(
            "POST",
            &url,
            Some(json!({"assigneeSessionId":sid,"title":title})),
        )
        .await
    };
    let send = async |task: &Value, sid: &str| {
        let (_, _, _, queue) = b.latest_attempt(task);
        b.ok("POST", &format!("/sessions/{sid}/queue/{queue}/send"), None)
            .await;
    };
    let old = issue(&target, "B 的在手任务").await;
    send(&old, &target).await;
    let transfer = issue(&a, "A 的在手任务").await;
    send(&transfer, &a).await;
    let dir = b.data.path().join("statusline");
    fs::create_dir_all(&dir).unwrap();
    let conversation = uuid::Uuid::new_v4().to_string();
    let cli = |state: &str| {
        let temp = dir.join("status.tmp");
        fs::write(&temp,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":state}).to_string()).unwrap();
        fs::rename(temp, dir.join(format!("{target}.json"))).unwrap();
    };
    cli("working");
    let deadline = Instant::now() + Duration::from_secs(30);
    while b.session(&target).await["cli"]["state"] != "busy" {
        assert!(Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let task = b
        .ok(
            "POST",
            &url,
            Some(json!({"task":transfer["code"],"assigneeSessionId":target})),
        )
        .await;
    assert_eq!(task["status"], "pending");
    assert!(task["deliveredAt"].is_null());
    let report = b
        .ok(
            "POST",
            &format!("/teams/{team}/report"),
            Some(json!({"sessionId":target,"summary":"原任务的回合结论"})),
        )
        .await;
    assert_eq!(report["taskId"], old["id"]);
    cli("idle");
    // 自動派送成功後才更新歸屬；等待原生 CLI 的空閒與排隊防抖。
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let tasks = b.tasks(team).await;
        let moved = tasks.iter().find(|v| v["id"] == transfer["id"]).unwrap();
        if moved["status"] == "running" {
            assert!(moved["deliveredAt"].is_u64());
            break;
        }
        assert!(Instant::now() < deadline, "{tasks:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn watchdog_progress_awaits_instruction_until_a_new_reminder() {
    let b = Backend::launch_with_isolated_home(true, true);
    b.fake_cli("agy").await;
    let project = b.project_id().await;
    let detail=b.ok("POST","/teams",Some(json!({"projectId":project,"name":"进度看守","autoWorktree":false,"members":[{"displayName":"统筹","agent":"shell"},{"displayName":"成员","agent":"agy"}]}))).await;
    let team = detail["id"].as_str().unwrap();
    let path = format!("/teams/{team}");
    let worker = b
        .wake(team, detail["members"][1]["sessionId"].as_str().unwrap())
        .await;
    let row = b
        .ok(
            "POST",
            &format!("{path}/tasks"),
            Some(json!({"assigneeSessionId":worker,"title":"等待裁示"})),
        )
        .await;
    let task = row["id"].as_str().unwrap();
    let (attempt, _, _, qid) = b.latest_attempt(&row);
    b.ok(
        "POST",
        &format!("/sessions/{worker}/queue/{qid}/send"),
        None,
    )
    .await;
    let db = rusqlite::Connection::open(b.data.path().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    db.execute(
        "UPDATE team_task_attempts SET confirmed_at=written_at WHERE id=?1",
        [&attempt],
    )
    .unwrap();
    let dir = b.data.path().join("statusline");
    std::fs::create_dir_all(&dir).unwrap();
    let conversation = uuid::Uuid::new_v4().to_string();
    let cli = |state: &str| {
        let tmp = dir.join("status.tmp");
        std::fs::write(&tmp,json!({"at":tap_code_server::storage::now(),"product":"antigravity","conversation_id":conversation,"agent_state":state}).to_string()).unwrap();
        std::fs::rename(tmp, dir.join(format!("{worker}.json"))).unwrap();
    };
    let wait = async |kind: &str| {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let view = b.ok("GET", &path, None).await;
            let a = &view["tasks"][0]["attention"];
            if a["kind"] == kind {
                break a.clone();
            }
            assert!(Instant::now() < deadline, "expected {kind}: {a}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let remind = async |incident: &Value, key: &str| {
        b.ok(
            "POST",
            &format!("{path}/tasks/{task}/watchdog/remind"),
            Some(json!({"attemptId":attempt,"incidentId":incident["id"],"requestId":key})),
        )
        .await;
    };
    cli("idle");
    let first = wait("noConclusion").await;
    remind(&first, "first").await;
    let pending = || {
        db.query_row(
            "SELECT COUNT(*) FROM team_watchdog_reminders WHERE attempt_id=?1",
            [&attempt],
            |r| r.get::<_, usize>(0),
        )
        .unwrap()
    };
    assert_eq!(pending(), 1);
    let (ok, out) = b
        .run(
            &worker,
            &format!(
                "{} team report --task T01 --status running --summary 已完成第一步",
                b.command_base()
            ),
        )
        .await;
    assert!(ok, "{out}");
    assert_eq!(pending(), 0);
    let attention = wait("awaitingInstruction").await;
    assert_eq!(b.ok("GET", &path, None).await["stats"]["attentionTasks"], 0);
    assert_eq!(attention["evidenceLevel"], "confirmed");
    assert_eq!(
        attention["reason"],
        "任务 T01：成员已汇报进度，正在等待统筹指示"
    );
    assert!(attention["actions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|v| v == "remind"));
    assert!(db
        .query_row(
            "SELECT resolved_at IS NOT NULL FROM team_watchdog_incidents WHERE id=?1",
            [first["id"].as_str().unwrap()],
            |r| r.get::<_, bool>(0)
        )
        .unwrap());
    assert_eq!(
        db.query_row(
            "SELECT COUNT(*) FROM team_watchdog_outbox WHERE incident_id=?1",
            [attention["id"].as_str().unwrap()],
            |r| r.get::<_, usize>(0)
        )
        .unwrap(),
        0
    );
    db.execute("UPDATE team_watchdog_work SET conclusion_key='native-end',concluded_at=?2 WHERE attempt_id=?1",rusqlite::params![attempt,tap_code_server::storage::now()]).unwrap();
    remind(&attention, "again").await;
    assert!(db.query_row("SELECT report_kind IS NULL AND conclusion_key IS NULL AND concluded_at IS NULL FROM team_watchdog_work WHERE attempt_id=?1",[&attempt],|r|r.get::<_,bool>(0)).unwrap());
    let reminder: String = db
        .query_row(
            "SELECT queue_id FROM team_watchdog_reminders WHERE attempt_id=?1",
            [&attempt],
            |r| r.get(0),
        )
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let session = b.session(&worker).await;
        assert_ne!(
            b.ok("GET", &path, None).await["tasks"][0]["attention"]["kind"],
            "noConclusion"
        );
        if !session["queue"]
            .as_array()
            .is_some_and(|items| items.iter().any(|item| item["id"] == reminder))
        {
            break;
        }
        assert!(Instant::now() < deadline, "提醒尚未送达");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    cli("working");
    let deadline = Instant::now() + Duration::from_secs(20);
    while b.session(&worker).await["cli"]["state"] != "busy" {
        assert!(Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    cli("idle");
    assert_eq!(pending(), 1);
    let again = wait("noConclusion").await;
    assert_ne!(first["id"], again["id"]);
}

#[tokio::test]
async fn session_context_window_round_trips_and_validates_before_launch() {
    let b = Backend::launch_with_isolated_home(true, true);
    b.fake_cli("codex").await;
    let (code, body) = b
        .call(
            "PUT",
            "/sessions/missing/context-window",
            Some(json!({"contextWindow":null})),
        )
        .await;
    assert_eq!(code, 404);
    assert_eq!(body["error"], "会话不存在");
    let project = b.project_id().await;
    let create = serde_json::json!({"projectId":project,"agent":"codex","args":["-c","model_context_window=500000"]});
    let mut invalid = create.clone();
    invalid["contextWindow"] = 1.into();
    assert_eq!(b.call("POST", "/sessions", Some(invalid)).await.0, 400);
    let s = b.ok("POST", "/sessions", Some(create)).await;
    assert_eq!(s["contextWindow"], 500000);
    let path = format!("/sessions/{}", s["id"].as_str().unwrap());
    let update = format!("{path}/context-window");
    for n in [Some(32000u64), None] {
        let body = json!({"contextWindow":n,"applyCli":false});
        let response = b.ok("PUT", &update, Some(body)).await;
        assert_eq!(response["reconnected"], false);
        assert_eq!(response["session"]["id"], s["id"]);
        let saved = b.ok("GET", &path, None).await;
        assert_eq!(saved["contextWindow"], json!(n));
        assert_eq!(saved["args"], s["args"]);
    }
    assert_eq!(
        b.call("PUT", &update, Some(json!({"contextWindow":10000001})))
            .await
            .0,
        400
    );

    // 團隊成員（特別是以環境變數套用上限的 Antigravity）在待啟動摘要與首次喚醒後皆保留 contextWindow。
    b.fake_cli("agy").await;
    assert_eq!(
        b.call(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "非法上限组",
                "autoWorktree": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "agy", "contextWindow": 1}
                ]
            })),
        )
        .await
        .0,
        400
    );
    let team = b
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "成员上限组",
                "autoWorktree": false,
                "notifyLeader": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员甲", "agent": "agy", "contextWindow": 500000}
                ]
            })),
        )
        .await;
    let team_id = team["id"].as_str().unwrap();
    assert_eq!(team["members"][1]["contextWindow"], 500000);
    let slot_a = team["members"][1]["sessionId"].as_str().unwrap();
    let woken_a = b.wake(team_id, slot_a).await;
    assert_eq!(
        b.ok("GET", &format!("/sessions/{woken_a}"), None).await["contextWindow"],
        500000
    );

    let added = b
        .ok(
            "POST",
            &format!("/teams/{team_id}/members"),
            Some(json!({"displayName": "成员乙", "agent": "agy", "contextWindow": 200000})),
        )
        .await;
    assert_eq!(added["members"][2]["contextWindow"], 200000);
    let slot_b = added["members"][2]["sessionId"].as_str().unwrap();
    let woken_b = b.wake(team_id, slot_b).await;
    assert_eq!(
        b.ok("GET", &format!("/sessions/{woken_b}"), None).await["contextWindow"],
        200000
    );
}

#[tokio::test]
async fn rework_assign_attaches_report_auto_records_review_and_checks_queue_capacity() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let team = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "返工附报告",
                "autoWorktree": false,
                "notifyLeader": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "agy"}
                ]
            })),
        )
        .await;
    let team_id = team["id"].as_str().unwrap().to_string();
    let leader_slot = team["members"][0]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let worker_slot = team["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let leader = backend.wake(&team_id, &leader_slot).await;
    let worker = backend.wake(&team_id, &worker_slot).await;
    let base = backend.command_base();

    let report_dir = tempfile::tempdir().unwrap();
    let db_path = backend.data.path().join("tap-code.sqlite3");
    let count_reviews = |task_code: &str| -> usize {
        let db = rusqlite::Connection::open(&db_path).unwrap();
        db.query_row(
            "SELECT COUNT(*) FROM team_task_reviews r
             JOIN team_tasks t ON t.id = r.task_id
             WHERE r.team_id = ?1 AND t.code = ?2",
            rusqlite::params![&team_id, task_code],
            |r| r.get::<_, usize>(0),
        )
        .unwrap()
    };
    let clear_worker_queue = || async {
        let items = backend.session(&worker).await["queue"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        for item in items {
            let id = item["id"].as_str().unwrap();
            let _ = backend
                .call("DELETE", &format!("/sessions/{worker}/queue/{id}"), None)
                .await;
        }
    };

    // 先派初始任務 T01 與 T02。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '初始任务一' --prompt '实现功能一'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T01"), "{out}");
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title '初始任务二' --prompt '实现功能二'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T02"), "{out}");
    clear_worker_queue().await;

    // 1. team review-result 只給 --report，從結論行自動讀取並登記成功；命令列覆蓋優先；無結論行報錯。
    let r_pass = report_dir.path().join("t01-pass.md");
    std::fs::write(
        &r_pass,
        "# T01 审查报告\n\n結論：通過；必修 0 條，應修 1 條，可選 2 條\n\n细节无误。\n",
    )
    .unwrap();
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team review-result --task T01 --report '{}'",
                r_pass.display()
            ),
        )
        .await;
    assert!(
        ok && out.contains("已记录任务 T01 的审查结果：通过（必修 0，应修 1，可选 2）"),
        "{out}"
    );
    assert_eq!(count_reviews("T01"), 1);

    let r_plain = report_dir.path().join("plain.md");
    std::fs::write(&r_plain, "# 审查报告\n\n未包含固定结论行。\n").unwrap();
    let (ok, err) = backend
        .run(
            &leader,
            &format!(
                "{base} team review-result --task T01 --report '{}'",
                r_plain.display()
            ),
        )
        .await;
    assert!(
        !ok && err.contains("结论：通过；必修 0，应修 0，可选 0"),
        "{err}"
    );

    // 2. 明確給 --report 但檔案不存在或超過 64 KB：報錯、不派工。
    let missing_path = report_dir.path().join("not-found.md");
    let before_tasks = backend.tasks(&team_id).await.len();
    let (ok, err) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '缺失报告返工' --rework-of T02 --report '{}'",
                missing_path.display()
            ),
        )
        .await;
    assert!(!ok && err.contains("找不到审查报告"), "{err}");
    assert_eq!(backend.tasks(&team_id).await.len(), before_tasks);

    let oversize_path = report_dir.path().join("oversize.md");
    std::fs::write(&oversize_path, "x".repeat(64 * 1024 + 1)).unwrap();
    let (ok, err) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '超大报告返工' --rework-of T02 --report '{}'",
                oversize_path.display()
            ),
        )
        .await;
    assert!(!ok && err.contains("超过 64 KB 上限"), "{err}");
    assert_eq!(backend.tasks(&team_id).await.len(), before_tasks);

    // 3. 返工帶 --report（含返工結論行）：自動附上報告原文且內容完全一致，並自動登記審查結果一次。
    let r_rework = report_dir.path().join("t02-rework.md");
    let rework_content = "# T02 审查报告\n\n结论：返工；必修 2，应修 1，可选 0\n\n## 必修\n1. 修复边界判断\n2. 补齐单元测试\n";
    std::fs::write(&r_rework, rework_content).unwrap();
    assert_eq!(count_reviews("T02"), 0);
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '修复 T02 必修项' --prompt '按报告处理' --rework-of T02 --report '{}'",
                r_rework.display()
            ),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T03"), "{out}");
    assert!(
        out.contains(&format!("已附审查报告原文（{}）", r_rework.display())),
        "应印出已附报告原文：{out}"
    );
    assert!(
        out.contains("已自动登记任务 T02 的审查结果：需返工（必修 2，应修 1，可选 0）"),
        "应印出自动登记结果：{out}"
    );
    assert_eq!(count_reviews("T02"), 1);

    let q_items = backend.session(&worker).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert_eq!(q_items.len(), 1, "{q_items:?}");
    let delivered_text = q_items[0]["text"].as_str().unwrap();
    let expected_suffix = format!("审查报告原文（{}）\n\n{rework_content}", r_rework.display());
    assert!(
        delivered_text.contains(&expected_suffix),
        "实际收到：{delivered_text}"
    );
    clear_worker_queue().await;

    // 4. 不給 --report 的返工：自動沿用 T02 最近一筆審查記錄的報告附原文，且已登記過不重複登記。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title 'T02 第二次返工' --rework-of T02"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T04"), "{out}");
    assert_eq!(count_reviews("T02"), 1, "同一份报告不应重复登记审查结果");
    let q_items = backend.session(&worker).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert_eq!(q_items.len(), 1);
    assert!(
        q_items[0]["text"]
            .as_str()
            .unwrap()
            .contains(&expected_suffix),
        "{:?}",
        q_items[0]["text"]
    );
    clear_worker_queue().await;

    // 5. 自動找到的報告已被刪除：照常派工但不附原文，輸出提醒統籌。
    std::fs::remove_file(&r_rework).unwrap();
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员 --title 'T02 第三次返工' --rework-of T02"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T05"), "{out}");
    assert!(
        out.contains("无法读取，未附原文"),
        "缺少报告无法读取提醒：{out}"
    );
    let q_items = backend.session(&worker).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert_eq!(q_items.len(), 1);
    assert!(!q_items[0]["text"]
        .as_str()
        .unwrap()
        .contains("审查报告原文"));
    clear_worker_queue().await;

    // 6. 結論為「通过」的報告用於返工：不自動登記審查結果，照常附原文派工並提醒。
    let r_pass_rework = report_dir.path().join("t01-pass-2.md");
    let pass_rework_content =
        "# 复查通过\n\n结论：通过；必修 0，应修 0，可选 1\n\n可选建议：整理注释。\n";
    std::fs::write(&r_pass_rework, pass_rework_content).unwrap();
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '补做可选项' --rework-of T01 --report '{}'",
                r_pass_rework.display()
            ),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T06"), "{out}");
    assert!(
        out.contains("结论为「通过」，未自动登记返工审查结果"),
        "缺少通过结论提醒：{out}"
    );
    assert_eq!(count_reviews("T01"), 1, "结论为通过不应自动登记返工结果");
    clear_worker_queue().await;

    // 7. 長報告分段與佇列容量檢查：
    //    先製作約 18000 字的報告（切分為 3 段），當成員佇列已有 8 條（剩 2 格）時，
    //    報錯、不派工、佇列不變、且不自動登記；清空佇列後重跑成功，3 段完整保留原文並登記 1 次。
    let r_long = report_dir.path().join("t01-long-rework.md");
    let mut long_content = String::from("# 长报告\n\n结论：返工；必修 1，应修 3，可选 2\n\n");
    for i in 0..700 {
        long_content.push_str(&format!(
            "条目 {i:03}：详细说明需要修复的问题和对应文件位置。\n"
        ));
    }
    assert!(long_content.chars().count() > 16_000);
    std::fs::write(&r_long, &long_content).unwrap();

    for i in 0..8 {
        backend
            .ok(
                "POST",
                &format!("/sessions/{worker}/queue"),
                Some(json!({"text": format!("占位消息 {i}")})),
            )
            .await;
    }
    let queue_before = backend.session(&worker).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert_eq!(queue_before.len(), 8);
    let tasks_before_full = backend.tasks(&team_id).await.len();

    let (ok, err) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '长报告返工' --rework-of T01 --report '{}'",
                r_long.display()
            ),
        )
        .await;
    assert!(!ok && err.contains("最多排队 10 条消息"), "{err}");
    assert_eq!(
        backend.tasks(&team_id).await.len(),
        tasks_before_full,
        "队列放不下时不得建立任务"
    );
    assert_eq!(
        backend.session(&worker).await["queue"]
            .as_array()
            .cloned()
            .unwrap(),
        queue_before,
        "队列放不下时成员队列应保持不变"
    );
    assert_eq!(
        count_reviews("T01"),
        1,
        "队列放不下派工失败时不得提前自动登记审查结果"
    );

    // 清空佇列後重派：應切段成功，重新拼回後與原文完全一致，且審查結果自動登記為 2 筆。
    clear_worker_queue().await;
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '长报告返工' --rework-of T01 --report '{}'",
                r_long.display()
            ),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T07"), "{out}");
    assert_eq!(count_reviews("T01"), 2);

    let q_parts = backend.session(&worker).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert!(
        q_parts.len() >= 3,
        "长报告应切为至少 3 段：{:?}",
        q_parts.len()
    );
    let cont_prefix = "【附加内容（续）】\n";
    let mut rebuilt = String::new();
    for (idx, part) in q_parts.iter().enumerate() {
        let text = part["text"].as_str().unwrap();
        assert!(text.chars().count() <= 8000);
        if idx == 0 {
            rebuilt.push_str(text);
        } else {
            rebuilt.push_str(text.strip_prefix(cont_prefix).expect("续段应带续段标题"));
        }
    }
    let expected_long_suffix = format!("审查报告原文（{}）\n\n{long_content}", r_long.display());
    assert!(
        rebuilt.contains(&expected_long_suffix),
        "长报告分段拼接后应与原文完全一致"
    );
    clear_worker_queue().await;

    // 8. 報告沒有結論行（含多條矛盾結論行）用於返工：不自動登記並輸出提醒。
    let r_conflict = report_dir.path().join("t01-conflict.md");
    std::fs::write(
        &r_conflict,
        "# 审查报告\n\n结论：返工；必修 2，应修 0，可选 0\n结论：通过；必修 0，应修 0，可选 1\n",
    )
    .unwrap();
    let (ok, out) = backend
        .run(
            &leader,
            &format!(
                "{base} team assign --to 成员 --title '矛盾报告返工' --rework-of T01 --report '{}'",
                r_conflict.display()
            ),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T08"), "{out}");
    assert!(
        out.contains("中没有结论行，未自动登记审查结果"),
        "报告无唯一一致结论行时应提醒统筹：{out}"
    );
    assert_eq!(count_reviews("T01"), 2, "矛盾结论行不应自动登记");

    backend.end(&worker).await;
    backend.end(&leader).await;
}

#[tokio::test]
async fn heartbeat_progress_overwrite_handoff_preview_and_reassign_attachment() {
    let backend = Backend::launch_with_isolated_home(true, true);
    backend.fake_cli("agy").await;
    let project = backend.project_id().await;
    let team = backend
        .ok(
            "POST",
            "/teams",
            Some(json!({
                "projectId": project,
                "name": "心跳与交接",
                "autoWorktree": false,
                "notifyLeader": true,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员甲", "agent": "shell"},
                    {"displayName": "成员乙", "agent": "agy"}
                ]
            })),
        )
        .await;
    let team_id = team["id"].as_str().unwrap().to_string();
    let leader_slot = team["members"][0]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let worker_a_slot = team["members"][1]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let worker_b_slot = team["members"][2]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let leader = backend.wake(&team_id, &leader_slot).await;
    let worker_a = backend.wake(&team_id, &worker_a_slot).await;
    let worker_b = backend.wake(&team_id, &worker_b_slot).await;
    let base = backend.command_base();

    // 不含 {task} 佔位符的 handoffPath 應在規則驗證即被拒絕。
    let (status, err) = backend
        .call(
            "PATCH",
            &format!("/teams/{team_id}"),
            Some(json!({
                "rules": {
                    "heartbeat": {
                        "handoffPath": ".tap-code/handoff.md"
                    }
                }
            })),
        )
        .await;
    assert_eq!(status, 400, "缺少 {{task}} 应被拒绝：{err}");
    assert!(
        err["error"]
            .as_str()
            .unwrap_or("")
            .contains("交接档路径必须包含 {task}"),
        "{err}"
    );

    // 開啟心跳與交接檔規則。
    backend
        .ok(
            "PATCH",
            &format!("/teams/{team_id}"),
            Some(json!({
                "rules": {
                    "heartbeat": {
                        "progressMinutes": 10,
                        "handoffPath": ".tap-code/handoff/{task}.md"
                    }
                }
            })),
        )
        .await;

    // 派兩個任務給成員甲。
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员甲 --title '实现心跳模块' --prompt '先写解析'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T01"), "{out}");
    let (ok, out) = backend
        .run(
            &leader,
            &format!("{base} team assign --to 成员甲 --title '核对符号链接安全'"),
        )
        .await;
    assert!(ok && out.contains("已分派任务 T02"), "{out}");

    let tasks = backend.tasks(&team_id).await;
    let t01_id = tasks.iter().find(|t| t["code"] == "T01").unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    // 1. 成員甲兩次執行 team report --status running：時間線上同一任務只保留最新一筆進度，不通知統籌。
    let (ok, out) = backend
        .run(
            &worker_a,
            &format!(
                "{base} team report --task T01 --status running --summary '第一步：已写完解析'"
            ),
        )
        .await;
    assert!(ok, "{out}");
    let (ok, out) = backend
        .run(
            &worker_a,
            &format!(
                "{base} team report --task T01 --status running --summary '第二步：正在补测试'"
            ),
        )
        .await;
    assert!(ok, "{out}");

    let detail = backend.ok("GET", &format!("/teams/{team_id}"), None).await;
    let progress_events: Vec<&Value> = detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "task_progress" && e["taskId"] == t01_id)
        .collect();
    assert_eq!(
        progress_events.len(),
        1,
        "同一任务在时间线上只应保留最新一笔进度：{progress_events:?}"
    );
    assert_eq!(progress_events[0]["payload"]["text"], "第二步：正在补测试");

    // 確認沒有發團隊通知給統籌。
    let leader_queue = backend.session(&leader).await["queue"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    assert!(
        !leader_queue.iter().any(|item| item["text"]
            .as_str()
            .unwrap_or("")
            .contains("第二步：正在补测试")),
        "进度回报不应通知统筹：{leader_queue:?}"
    );

    // 2. 任務 JSON 帶最新進度（含 sessionId 與 attemptId），尚未建交接檔時 handoff 為 null；
    //    team status 文字版與 --json 亦顯示最新進度。
    let t01_view = detail["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["code"] == "T01")
        .unwrap();
    assert_eq!(t01_view["latestProgress"]["text"], "第二步：正在补测试");
    assert!(t01_view["latestProgress"]["at"].as_u64().is_some());
    assert_eq!(t01_view["latestProgress"]["sessionId"], worker_a);
    assert!(t01_view["latestProgress"]["attemptId"].as_str().is_some());
    assert!(t01_view["handoff"].is_null());
    assert!(progress_events[0]["payload"]["replacesSeq"]
        .as_i64()
        .is_some());

    let (ok, status_out) = backend.run(&leader, &format!("{base} team status")).await;
    assert!(ok, "{status_out}");
    assert!(
        status_out.contains("最新进度：第二步：正在补测试"),
        "team status 文字版应显示最新进度：{status_out}"
    );
    let (ok, status_json_out) = backend
        .run(&leader, &format!("{base} team status --json"))
        .await;
    assert!(ok, "{status_json_out}");
    let status_json: Value = serde_json::from_str(&status_json_out).unwrap();
    let status_t01 = status_json["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["code"] == "T01")
        .unwrap();
    assert_eq!(status_t01["latestProgress"]["text"], "第二步：正在补测试");
    assert_eq!(status_t01["latestProgress"]["sessionId"], worker_a);

    // 3. 寫入 T01 交接檔（75 行）與 T02 符號連結指向外部檔案：
    //    T01 帶第一行與修改時間，T02 不跟隨符號連結回 null。
    let handoff_dir = backend.project.path().join(".tap-code/handoff");
    std::fs::create_dir_all(&handoff_dir).unwrap();
    let mut handoff_content = String::from("# T01 交接：接口与单元已完成\n");
    for i in 2..=75 {
        handoff_content.push_str(&format!("交接记录第 {i} 行\n"));
    }
    std::fs::write(handoff_dir.join("T01.md"), &handoff_content).unwrap();

    let outside_dir = tempfile::tempdir().unwrap();
    let outside_secret = outside_dir.path().join("outside.md");
    std::fs::write(&outside_secret, "外部机密第一行\n").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(&outside_secret, handoff_dir.join("T02.md")).unwrap();

    let detail = backend.ok("GET", &format!("/teams/{team_id}"), None).await;
    let t01_view = detail["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["code"] == "T01")
        .unwrap();
    assert_eq!(
        t01_view["handoff"]["firstLine"],
        "# T01 交接：接口与单元已完成"
    );
    assert!(t01_view["handoff"]["modifiedAt"].as_u64().unwrap_or(0) > 0);

    let t02_view = detail["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["code"] == "T02")
        .unwrap();
    assert!(
        t02_view["handoff"].is_null(),
        "交接档不应跟随符号链接：{t02_view}"
    );

    // 4. 先把 T01 標記為暫停（模擬成員結束或中斷後交接），先測目標成員佇列已滿時改派失敗且不動佇列，
    //    再清空佇列改派給成員乙，確認附上前 60 行（不含第 61 行）。
    let (ok, out) = backend
        .run(
            &worker_a,
            &format!("{base} team report --task T01 --status blocked --summary '先暂停交接'"),
        )
        .await;
    assert!(ok, "{out}");

    for i in 0..10 {
        backend
            .ok(
                "POST",
                &format!("/sessions/{worker_b}/queue"),
                Some(json!({"text": format!("占满消息 {i}")})),
            )
            .await;
    }
    let full_queue = backend.session(&worker_b).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    assert_eq!(full_queue.len(), 10);

    let (status, err) = backend
        .call(
            "POST",
            &format!("/teams/{team_id}/tasks/{t01_id}/reassign"),
            Some(json!({"assigneeSessionId": worker_b, "note": "接手继续"})),
        )
        .await;
    assert_eq!(status, 400, "队列已满时改派应失败：{err}");
    assert_eq!(
        backend.session(&worker_b).await["queue"]
            .as_array()
            .cloned()
            .unwrap(),
        full_queue,
        "改派失败时目标成员队列应保持不变"
    );

    // 清空成員乙佇列後改派成功，並驗證附有交接檔前 60 行。
    for item in full_queue {
        let id = item["id"].as_str().unwrap();
        let _ = backend
            .call("DELETE", &format!("/sessions/{worker_b}/queue/{id}"), None)
            .await;
    }
    backend
        .ok(
            "POST",
            &format!("/teams/{team_id}/tasks/{t01_id}/reassign"),
            Some(json!({"assigneeSessionId": worker_b, "note": "接手继续"})),
        )
        .await;
    let reassigned_queue = backend.session(&worker_b).await["queue"]
        .as_array()
        .cloned()
        .unwrap();
    let combined: String = reassigned_queue
        .iter()
        .filter_map(|item| item["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        combined.contains("交接文件（.tap-code/handoff/T01.md，仅附前 60 行）："),
        "改派消息应附交接档标题：{combined}"
    );
    assert!(combined.contains("# T01 交接：接口与单元已完成"));
    assert!(combined.contains("交接记录第 60 行"));
    assert!(
        !combined.contains("交接记录第 61 行"),
        "只应附前 60 行：{combined}"
    );

    backend.end(&worker_b).await;
    backend.end(&worker_a).await;
    backend.end(&leader).await;
}

#[tokio::test]
async fn team_progress_and_allow_dirty_cli_work_end_to_end() {
    use std::fs;
    let backend = Backend::with_fake_shell();
    let root = backend.project.path();
    git_repo(root);
    fs::write(root.join("app.txt"), "v1\n").unwrap();
    git(root, &["add", "app.txt"]);
    git(root, &["commit", "-qm", "init"]);
    let project = backend.project_id().await;
    let (team, members) = backend
        .team_of(
            &project,
            "沟通优化组",
            true,
            &[("统筹", false), ("后端", true)],
        )
        .await;
    let leader = backend.wake(&team, &members[0]).await;
    let worker = backend.wake(&team, &members[1]).await;
    let wt_path = PathBuf::from(
        backend.session(&worker).await["worktree"]["path"]
            .as_str()
            .unwrap(),
    );

    // 1. 統籌以 --notify-progress 派工，續派不帶旗標時仍沿用。
    let (ok, out) = backend
        .run(
            &leader,
            r#""$TAP_CODE_SERVER" team assign --to 后端 --title 核对进度与工作树 --prompt 实现接口 --notify-progress"#,
        )
        .await;
    assert!(ok && out.contains("T01"), "{out}");
    let (ok, out) = backend
        .run(
            &leader,
            r#""$TAP_CODE_SERVER" team assign --task T01 --prompt 继续补测试"#,
        )
        .await;
    assert!(ok && out.contains("T01"), "{out}");
    let detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    assert_eq!(detail["tasks"][0]["notifyProgress"], json!(true));

    // 2. 成員回報 running 並在工作樹建立提交與一筆未提交暫存檔；非統籌執行 team progress 被拒，統籌可查全局與單人。
    fs::write(wt_path.join("app.txt"), "v2\n").unwrap();
    git(&wt_path, &["commit", "-qam", "update app"]);
    let head = git(&wt_path, &["rev-parse", "--short", "HEAD"])
        .trim()
        .to_string();
    fs::write(wt_path.join("scratch.tmp"), "local benchmark\n").unwrap();

    let (ok, rep_running) = backend
        .run(
            &worker,
            r#""$TAP_CODE_SERVER" team report --task T01 --status running --summary "已完成核心修改，正在核对基准""#,
        )
        .await;
    assert!(ok, "{rep_running}");

    let (member_ok, member_prog) = backend
        .run(&worker, r#""$TAP_CODE_SERVER" team progress"#)
        .await;
    assert!(
        !member_ok && member_prog.contains("只有当值统筹可以查看成员进度"),
        "{member_prog}"
    );

    let (lead_ok, all_prog) = backend
        .run(&leader, r#""$TAP_CODE_SERVER" team progress"#)
        .await;
    assert!(lead_ok, "{all_prog}");
    assert!(all_prog.lines().count() <= 6, "{all_prog}");
    assert!(
        all_prog.contains("[T01] 核对进度与工作树")
            && all_prog.contains("成员：后端")
            && all_prog.contains("未提交文件：1 个")
            && all_prog.contains("已完成核心修改，正在核对基准"),
        "{all_prog}"
    );

    let (single_ok, single_prog) = backend
        .run(&leader, r#""$TAP_CODE_SERVER" team progress --task T01"#)
        .await;
    assert!(
        single_ok && single_prog.contains(&head) && single_prog.contains("最近 3 笔进度："),
        "{single_prog}"
    );

    // 3. 工作樹仍有 scratch.tmp 時，不帶 --allow-dirty 回報 done 被退回；帶 --allow-dirty 放行並寫入結論。
    let (dirty_ok, dirty_err) = backend
        .run(
            &worker,
            &format!(
                r#""$TAP_CODE_SERVER" team report --task T01 --status done --commit {head} --changes "更新 app.txt" --verification "测试通过" --notes "无""#
            ),
        )
        .await;
    assert!(
        !dirty_ok && dirty_err.contains("scratch.tmp") && dirty_err.contains("--allow-dirty"),
        "{dirty_err}"
    );

    let (allow_ok, allow_out) = backend
        .run(
            &worker,
            &format!(
                r#""$TAP_CODE_SERVER" team report --task T01 --status done --commit {head} --changes "更新 app.txt" --verification "测试通过" --notes "无" --allow-dirty "保留基准样本供统筹复核""#
            ),
        )
        .await;
    assert!(allow_ok, "{allow_out}");

    let after_detail = backend.ok("GET", &format!("/teams/{team}"), None).await;
    let done_text = after_detail["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["kind"] == "task_done" && e["payload"]["taskCode"] == "T01")
        .unwrap()["payload"]["text"]
        .as_str()
        .unwrap();
    assert!(
        done_text.contains("工作树保留未提交文件说明：保留基准样本供统筹复核"),
        "{done_text}"
    );

    backend.end(&worker).await;
    backend.end(&leader).await;
}
