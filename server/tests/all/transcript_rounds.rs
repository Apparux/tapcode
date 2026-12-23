//! 照游標往後讀對話（頁面跟著 CLI 寫進來的內容讀）時，沒寫一輪結束的那一輪也要收尾：codeg 這類 SDK 跑的
//! 對話、預覽用的假 Claude Code 不寫 turn_duration，後端讀到下一則提問才補上一輪的結束。頁面先讀第一輪，
//! 之後從第二則提問那一行接著讀時，補上的結束要在這一次裡（避免增量讀取時比整段讀取少一個收尾事件）。用真的後端：暫時的資料目錄與 Claude 設定目錄，會話事先存在資料庫裡、已結束。

use crate::common;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use tap_code_server::{
    native::encode_cwd,
    storage::{SessionInfo, Store},
};
use tokio_tungstenite::tungstenite::Message;

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");
const CONVERSATION: &str = "3f2a1b4c-5d6e-4f70-8a91-b2c3d4e5f607";

/// 一台測試用的後端；結束時收掉。
struct Backend {
    child: Child,
    address: String,
    token: String,
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn start(data: &std::path::Path, claude: &std::path::Path, codex: &std::path::Path) -> Backend {
    let dir = data.to_str().unwrap();
    let created = Command::new(SERVER)
        .args(["--data-dir", dir, "token", "create"])
        .output()
        .unwrap();
    let token: Value = serde_json::from_slice(&created.stdout).unwrap();
    let token = token["token"].as_str().unwrap().to_string();
    let mut child = Command::new(SERVER)
        .args(["--data-dir", dir, "serve", "--listen", "127.0.0.1:0"])
        .env("CLAUDE_CONFIG_DIR", claude)
        .env("CODEX_HOME", codex)
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    let address = loop {
        let line = lines.next().expect("server exited").unwrap();
        if let Some(at) = line.find("http://127.0.0.1:") {
            break line[at + "http://".len()..].trim().to_string();
        }
    };
    // 之後印的幾行在背景讀掉，管線滿時後端會卡住。
    std::thread::spawn(move || lines.for_each(drop));
    Backend {
        child,
        address,
        token,
    }
}

fn session(id: &str, project: &str) -> SessionInfo {
    SessionInfo {
        context_window: None,
        directory: None,
        origin: None,
        review_of: None,
        automation: None,
        aside: false,
        hibernated: false,
        team_id: None,
        team_name: None,
        member_name: None,
        owner_backend_id: None,
        owner_project_id: None,
        pool_share_id: None,
        pool_replica_id: None,
        id: id.into(),
        project_id: project.into(),
        title: "配图".into(),
        agent: "claude".into(),
        executable: "claude".into(),
        args: vec!["--session-id".into(), CONVERSATION.into()],
        created_at: 1,
        status: "exited".into(),
        exit_code: Some(0),
        terminal_title: None,
        agent_session_id: Some(CONVERSATION.into()),
        replaces: None,
        worktree: None,
        parent: None,
        compare: None,
        profile: None,
        interrupted_at: None,
    }
}

/// 一行紀錄（照假的 Claude Code 的寫法：不寫 turn_duration）。
fn line(
    kind: &str,
    uuid: &str,
    parent: Option<&str>,
    at: &str,
    cwd: &str,
    message: Value,
) -> String {
    format!(
        "{}\n",
        json!({"type":kind,"uuid":uuid,"parentUuid":parent,"isSidechain":false,"sessionId":CONVERSATION,
            "cwd":cwd,"timestamp":at,"message":message})
    )
}

fn kinds(page: &Value) -> Vec<String> {
    page["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|event| event["kind"].as_str().unwrap().to_string())
        .filter(|kind| kind != "status")
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reading_on_from_the_next_prompt_ends_the_previous_round() {
    let root = tempfile::tempdir().unwrap();
    let (data, claude, codex, work) = (
        root.path().join("data"),
        root.path().join("claude"),
        root.path().join("codex"),
        root.path().join("app"),
    );
    for dir in [&data, &claude, &codex, &work] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let cwd = work.to_str().unwrap().to_string();
    let id = "6d1c8f0e-2b3a-4c5d-8e9f-0a1b2c3d4e5f";
    {
        let store = Store::open(&data).unwrap();
        let project = store.add_project("应用", &cwd).unwrap();
        store.save_session(&session(id, &project.id)).unwrap();
    }
    let folder = claude.join("projects").join(encode_cwd(&cwd));
    std::fs::create_dir_all(&folder).unwrap();
    let path = folder.join(format!("{CONVERSATION}.jsonl"));
    let reply = |text: &str| {
        json!({"role":"assistant","id":format!("m-{text}"),"model":"claude-opus-5-5",
        "content":[{"type":"text","text":text}],"usage":{"input_tokens":900,"output_tokens":40}})
    };
    std::fs::write(
        &path,
        [
            line(
                "user",
                "u1",
                None,
                "2026-11-24T01:00:00Z",
                &cwd,
                json!({"role":"user","content":"画一张流程图"}),
            ),
            line(
                "assistant",
                "a1",
                Some("u1"),
                "2026-11-24T01:00:20Z",
                &cwd,
                reply("流程图已完成"),
            ),
        ]
        .concat(),
    )
    .unwrap();

    let backend = start(&data, &claude, &codex);
    let client = reqwest::Client::new();
    let get = |query: String| {
        let request = client
            .get(format!(
                "http://{}/api/v1/sessions/{id}/transcript{query}",
                backend.address
            ))
            .bearer_auth(&backend.token);
        async move {
            let response = request.send().await.unwrap();
            assert_eq!(response.status().as_u16(), 200);
            serde_json::from_slice::<Value>(&response.bytes().await.unwrap()).unwrap()
        }
    };

    // 頁面在第一輪做完時打開：那一輪還沒有結束（要等下一則提問才知道它已答完）。
    let first = get(String::new()).await;
    assert!(first["available"].as_bool().unwrap());
    assert_eq!(kinds(&first), ["user", "assistant"]);
    let cursor = first["cursor"].as_u64().unwrap();

    // 第二輪的提問寫進來，頁面照游標接著讀：上一輪的結束補在這一則提問前面。
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .unwrap();
    file.write_all(
        line(
            "user",
            "u2",
            Some("a1"),
            "2026-11-24T01:01:00Z",
            &cwd,
            json!({"role":"user","content":"配图说明一下"}),
        )
        .as_bytes(),
    )
    .unwrap();
    let next = get(format!("?cursor={cursor}")).await;
    assert_eq!(next["start"].as_u64(), Some(cursor));
    assert!(!next["reset"].as_bool().unwrap_or(false));
    assert_eq!(kinds(&next), ["turn", "user"]);
    let turn = &next["events"]
        .as_array()
        .unwrap()
        .iter()
        .find(|event| event["kind"] == "turn")
        .unwrap();
    assert_eq!(turn["ms"], 20_000);
    assert!(turn["cost"].as_f64().is_some());

    // 第二輪也已答完、第三則提問寫進來：再接著讀一次，同樣補上第二輪的結束；整段讀的結果跟一段一段接起來的一樣。
    let cursor = next["cursor"].as_u64().unwrap();
    file.write_all(
        [
            line(
                "assistant",
                "a2",
                Some("u2"),
                "2026-11-24T01:01:30Z",
                &cwd,
                reply("这是说明"),
            ),
            line(
                "user",
                "u3",
                Some("a2"),
                "2026-11-24T01:02:00Z",
                &cwd,
                json!({"role":"user","content":"谢谢"}),
            ),
        ]
        .concat()
        .as_bytes(),
    )
    .unwrap();
    let last = get(format!("?cursor={cursor}")).await;
    assert_eq!(kinds(&last), ["assistant", "turn", "user"]);
    let whole = get(String::new()).await;
    let pieces: Vec<String> = [kinds(&first), kinds(&next), kinds(&last)].concat();
    assert_eq!(kinds(&whole), pieces);
}

#[tokio::test]
async fn http_transcript_returns_message_origin_and_survives_backend_restart() {
    let data = tempfile::tempdir().unwrap();
    let claude = tempfile::tempdir().unwrap();
    let codex = tempfile::tempdir().unwrap();
    let project_dir = tempfile::tempdir().unwrap();
    let cwd = project_dir.path().to_str().unwrap().to_string();
    let session_id = "22222222-2222-4222-8222-222222222222";

    let sec_briefing = "【团队说明】统筹说明";
    let sec_rules = "【团队规则】提交前运行测试";
    let preface = format!("{sec_briefing}\n\n{sec_rules}\n\n以下是用户的消息：");
    let body = "请检查消息来源";
    let combined = format!("{preface}\n{body}");
    let dispatch_text = "[团队任务 T01] 检查接口";

    let record_dir = claude.path().join("projects").join(encode_cwd(&cwd));
    std::fs::create_dir_all(&record_dir).unwrap();
    let record_path = record_dir.join(format!("{CONVERSATION}.jsonl"));
    std::fs::write(
        &record_path,
        [
            line(
                "user",
                "u-prefaced",
                None,
                "2026-11-24T01:00:00Z",
                &cwd,
                json!({"role":"user","content": combined}),
            ),
            line(
                "user",
                "u-dispatch",
                Some("u-prefaced"),
                "2026-11-24T01:00:10Z",
                &cwd,
                json!({"role":"user","content": dispatch_text}),
            ),
            line(
                "user",
                "u-terminal",
                Some("u-dispatch"),
                "2026-11-24T01:00:20Z",
                &cwd,
                json!({"role":"user","content": "终端直接输入"}),
            ),
        ]
        .concat(),
    )
    .unwrap();

    {
        let store = Store::open(data.path()).unwrap();
        let project = store.add_project("来源测试", &cwd).unwrap();
        store
            .save_session(&session(session_id, &project.id))
            .unwrap();
        let db = store.0.lock().unwrap();
        let preface_json = json!({
            "kinds": ["briefing", "rules"],
            "preface": preface,
            "body": body,
        })
        .to_string();
        let sections_user_json = json!({
            "parts": [
                {"kind": "briefing", "text": sec_briefing},
                {"kind": "rules", "text": sec_rules}
            ]
        })
        .to_string();
        let sections_dispatch_json = json!({"whole": "dispatch"}).to_string();
        db.execute(
            "INSERT INTO session_message_origins (
                id, session_id, conversation_id, source, kind, dispatch_kind,
                preface_json, sections_json, digest, write_started_at, write_state, confirmed_at, event_at, event_key
            ) VALUES
                ('m1', ?1, ?2, 'user', NULL, NULL, ?3, ?4, 'd1', 1000, 'written', 1010, 1005, 'user:u-prefaced'),
                ('m2', ?1, ?2, 'tapcode', 'dispatch', 'assign', NULL, ?5, 'd2', 2000, 'written', 2010, 2005, 'user:u-dispatch')",
            rusqlite::params![
                session_id,
                CONVERSATION,
                preface_json,
                sections_user_json,
                sections_dispatch_json
            ],
        )
        .unwrap();
    }

    let client = reqwest::Client::new();
    for round in 0..2 {
        // 兩次啟動不同後端程序，確認配對、來源標記與分段範圍跨真實重啟完整保留。
        let backend = start(data.path(), claude.path(), codex.path());
        let info: Value = serde_json::from_slice(
            &client
                .get(format!("http://{}/api/v1/info", backend.address))
                .bearer_auth(&backend.token)
                .send()
                .await
                .unwrap()
                .bytes()
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            info["capabilities"]["messageOrigin"],
            json!(true),
            "round {round}"
        );
        assert_eq!(
            info["capabilities"]["messageSections"],
            json!(true),
            "round {round}"
        );

        let page: Value = serde_json::from_slice(
            &client
                .get(format!(
                    "http://{}/api/v1/sessions/{session_id}/transcript",
                    backend.address
                ))
                .bearer_auth(&backend.token)
                .send()
                .await
                .unwrap()
                .bytes()
                .await
                .unwrap(),
        )
        .unwrap();
        let events = page["events"].as_array().unwrap();
        assert_eq!(events.len(), 3, "round {round}");

        assert_eq!(events[0]["origin"]["source"], "user");
        assert!(events[0]["origin"].get("kind").is_none());
        assert_eq!(
            events[0]["origin"]["preface"]["kinds"],
            json!(["briefing", "rules"])
        );
        assert_eq!(events[0]["origin"]["preface"]["body"], body);
        assert!(events[0]["origin"]["preface"]["bodyStart"]
            .as_u64()
            .is_some());
        let secs0 = events[0]["origin"]["sections"].as_array().unwrap();
        assert_eq!(secs0.len(), 2, "round {round}: {secs0:?}");
        let ev0_utf16: Vec<u16> = events[0]["text"].as_str().unwrap().encode_utf16().collect();
        let slice_sec = |units: &[u16], sec: &Value| {
            let s = sec["start"].as_u64().unwrap() as usize;
            let e = sec["end"].as_u64().unwrap() as usize;
            String::from_utf16(&units[s..e]).unwrap()
        };
        assert_eq!(secs0[0]["kind"], "briefing");
        assert_eq!(slice_sec(&ev0_utf16, &secs0[0]), sec_briefing);
        assert_eq!(secs0[1]["kind"], "rules");
        assert_eq!(slice_sec(&ev0_utf16, &secs0[1]), sec_rules);

        assert_eq!(events[1]["origin"]["source"], "tapcode");
        assert_eq!(events[1]["origin"]["kind"], "dispatch");
        assert_eq!(events[1]["origin"]["dispatchKind"], "assign");
        assert!(events[1]["origin"].get("preface").is_none());
        let secs1 = events[1]["origin"]["sections"].as_array().unwrap();
        assert_eq!(secs1.len(), 1, "round {round}: {secs1:?}");
        assert_eq!(secs1[0]["kind"], "dispatch");
        assert_eq!(secs1[0]["start"], 0);
        assert_eq!(secs1[0]["end"], json!(dispatch_text.encode_utf16().count()));

        assert!(events[2].get("origin").is_none(), "终端手打不应带 origin");
    }
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_submit_queue_deliver_and_terminal_keys_produce_expected_origins() {
    use std::os::unix::fs::PermissionsExt;

    let conv = "4e5f6a7b-8c9d-4e0f-9a1b-2c3d4e5f6a7b";
    let backend = common::TestBackend::start_with(|cmd, data_dir| {
        let home = data_dir.join(".test-home");
        let claude = data_dir.join(".test-claude");
        let bin = data_dir.join(".test-bin");
        let work = data_dir.join(".test-work");
        for dir in [&home, &claude, &bin, &work] {
            std::fs::create_dir_all(dir).unwrap();
        }
        let work_canon = std::fs::canonicalize(&work).unwrap_or(work.clone());
        let project_dir = claude
            .join("projects")
            .join(encode_cwd(work_canon.to_str().unwrap()));
        std::fs::create_dir_all(&project_dir).unwrap();
        let jsonl_path = project_dir.join(format!("{conv}.jsonl"));

        // 假 Claude Code：回應 --version；啟動後登記 idle 狀態並逐行讀取 PTY 輸入寫入原生 JSONL。
        let script = bin.join("claude");
        let py_script = r#"#!/usr/bin/env python3
import datetime, json, os, select, signal, sys, termios, time, tty

if "--version" in sys.argv:
    print("2.1.347 (Claude Code)")
    sys.exit(0)

signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
signal.signal(signal.SIGHUP, lambda *_: sys.exit(0))
signal.signal(signal.SIGINT, lambda *_: sys.exit(0))

conv = os.environ["TEST_CONV"]
jsonl_path = os.environ["TEST_JSONL"]
claude_dir = os.environ["CLAUDE_CONFIG_DIR"]
cwd = os.getcwd()

sess_dir = os.path.join(claude_dir, "sessions")
os.makedirs(sess_dir, exist_ok=True)
now_ms = int(time.time() * 1000)
with open(os.path.join(sess_dir, f"{os.getpid()}.json"), "w", encoding="utf-8") as f:
    json.dump({
        "pid": os.getpid(),
        "sessionId": conv,
        "startedAt": now_ms,
        "status": "idle",
        "statusUpdatedAt": now_ms,
    }, f)

os.makedirs(os.path.dirname(jsonl_path), exist_ok=True)
open(jsonl_path, "a", encoding="utf-8").close()

fd = sys.stdin.fileno()
if os.isatty(fd):
    attrs = termios.tcgetattr(fd)
    attrs[3] = attrs[3] & ~(termios.ECHO | termios.ICANON)
    termios.tcsetattr(fd, termios.TCSANOW, attrs)

sys.stdout.write("FAKE_CLAUDE_READY\r\n")
sys.stdout.flush()

buf = bytearray()
seq = 0
while True:
    r, _, _ = select.select([fd], [], [], 0.2)
    if not r:
        continue
    chunk = os.read(fd, 4096)
    if not chunk:
        break
    # 回顯輸出讓 send_message 的回顯偵測立即確認，不必等到逾時才補送 Enter。
    sys.stdout.write(".")
    sys.stdout.flush()
    buf.extend(chunk)
    while True:
        cr = buf.find(b"\r")
        lf = buf.find(b"\n")
        cuts = [p for p in (cr, lf) if p >= 0]
        if not cuts:
            break
        cut = min(cuts)
        raw = bytes(buf[:cut])
        del buf[:cut + 1]
        text = raw.decode("utf-8", errors="ignore")
        text = text.replace("\x1b[200~", "").replace("\x1b[201~", "").strip()
        if not text:
            continue
        seq += 1
        ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        rec = {
            "type": "user",
            "uuid": f"u-live-{seq}",
            "parentUuid": None if seq == 1 else f"u-live-{seq - 1}",
            "isSidechain": False,
            "sessionId": conv,
            "cwd": cwd,
            "timestamp": ts,
            "message": {"role": "user", "content": text},
        }
        with open(jsonl_path, "a", encoding="utf-8") as jf:
            jf.write(json.dumps(rec, ensure_ascii=False) + "\n")
            jf.flush()
"#;
        std::fs::write(&script, py_script).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();

        let path_env = format!(
            "{}:{}",
            bin.display(),
            std::env::var("PATH").unwrap_or_default()
        );
        cmd.env("HOME", &home)
            .env("CLAUDE_CONFIG_DIR", &claude)
            .env("PATH", path_env)
            .env("TAP_CODE_HOLD", "0")
            .env("TEST_CONV", conv)
            .env("TEST_JSONL", &jsonl_path);
    });

    let work = backend.data_dir().join(".test-work");
    let work_canon = std::fs::canonicalize(&work).unwrap_or(work);
    let client = reqwest::Client::new();

    let post_json = |path: String, body: Value| {
        let client = client.clone();
        let url = backend.api(&path);
        let token = backend.token.clone();
        async move {
            let resp = client
                .post(&url)
                .bearer_auth(&token)
                .header("content-type", "application/json")
                .body(body.to_string())
                .send()
                .await
                .unwrap();
            let status = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap();
            let val = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
            (status, val)
        }
    };
    let get_json = |path: String| {
        let client = client.clone();
        let url = backend.api(&path);
        let token = backend.token.clone();
        async move {
            let resp = client.get(&url).bearer_auth(&token).send().await.unwrap();
            let status = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap();
            let val = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
            (status, val)
        }
    };

    // 1. 建立專案與會話（走真實啟動流程）。
    let (code, project) = post_json(
        "/projects".into(),
        json!({"name": "origin-e2e", "path": work_canon.to_str().unwrap()}),
    )
    .await;
    assert_eq!(code, 201, "create project: {project}");

    let (code, sess) = post_json(
        "/sessions".into(),
        json!({
            "projectId": project["id"],
            "agent": "claude",
            "args": ["--session-id", conv],
        }),
    )
    .await;
    assert_eq!(code, 201, "create session: {sess}");
    let session_id = sess["id"].as_str().unwrap().to_string();

    // 2. 連上會話串流 WebSocket 取得輸入權，並等待假 CLI 進入 idle 狀態。
    let (mut ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{session_id}/stream",
        backend.address
    ))
    .await
    .unwrap();
    ws.send(Message::Text(
        json!({
            "type": "auth",
            "token": backend.token,
            "page": "e2e-page-1",
            "ownerKey": "e2e-owner-1",
        })
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    ws.send(Message::Text(json!({"type": "acquire"}).to_string().into()))
        .await
        .unwrap();

    let deadline = Instant::now() + Duration::from_secs(30);
    let mut ready_seen = false;
    let mut control_seen = false;
    while Instant::now() < deadline {
        while let Ok(Some(Ok(msg))) =
            tokio::time::timeout(Duration::from_millis(50), ws.next()).await
        {
            match msg {
                Message::Text(t) => {
                    if t.contains("FAKE_CLAUDE_READY") {
                        ready_seen = true;
                    }
                    if let Ok(v) = serde_json::from_str::<Value>(&t) {
                        if v["type"] == "control" && v["mine"] == json!(true) {
                            control_seen = true;
                        }
                    }
                }
                Message::Binary(b) => {
                    if String::from_utf8_lossy(&b).contains("FAKE_CLAUDE_READY") {
                        ready_seen = true;
                    }
                }
                _ => {}
            }
        }
        let (_, list) = get_json("/sessions".into()).await;
        let is_idle = list
            .as_array()
            .into_iter()
            .flatten()
            .find(|s| s["id"].as_str() == Some(session_id.as_str()))
            .and_then(|s| s["cli"]["state"].as_str())
            == Some("idle");
        if ready_seen && control_seen && is_idle {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(ready_seen && control_seen, "假 CLI 未就緒或未取得控制權");

    // 輔助：輪詢 transcript 直到出現包含指定文字的事件並回傳該事件 JSON。
    let wait_event = |needle: &'static str| {
        let client = client.clone();
        let url = backend.api(&format!("/sessions/{session_id}/transcript"));
        let token = backend.token.clone();
        async move {
            let deadline = Instant::now() + Duration::from_secs(30);
            let mut last_page = Value::Null;
            while Instant::now() < deadline {
                let resp = client.get(&url).bearer_auth(&token).send().await.unwrap();
                let bytes = resp.bytes().await.unwrap();
                let page: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
                if let Some(ev) = page["events"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|ev| ev["kind"] == "user" && ev["text"].as_str() == Some(needle))
                {
                    return ev.clone();
                }
                last_page = page;
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            panic!("超時未在 transcript 讀到事件：{needle}；最後回應：{last_page}");
        }
    };

    // 3. 路徑 A：真正走 stream.rs 的 submit（enter: true，即使開頭像新版自動標頭）→ 應帶 origin.source = "user" 且無 sections。
    let direct_text = "【团队通知】页面直发测试";
    ws.send(Message::Text(
        json!({"type": "submit", "id": 1, "text": direct_text, "enter": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    // 等候 stream 回覆（input_ack 或 error），確保 submit 確實已寫入 PTY。
    let ack_deadline = Instant::now() + Duration::from_secs(15);
    let mut ack_seen = false;
    // 確認帶回送出記錄的 ID：記錄裡那一則的 origin.id 相同，頁面照它收起「已发送」的暫時氣泡。
    let mut ack_origin = Value::Null;
    while Instant::now() < ack_deadline {
        if let Ok(Some(Ok(Message::Text(t)))) =
            tokio::time::timeout(Duration::from_millis(100), ws.next()).await
        {
            if let Ok(v) = serde_json::from_str::<Value>(&t) {
                if v["type"] == "input_ack" && v["id"] == 1 {
                    ack_seen = true;
                    ack_origin = v["origin"].clone();
                    break;
                }
                if v["type"] == "error" {
                    panic!("stream submit 回傳錯誤：{v}");
                }
            }
        }
    }
    assert!(ack_seen, "stream submit 未收到 ack");
    assert!(ack_origin.is_string(), "ack 應帶送出記錄 ID");
    let ev_direct = wait_event(direct_text).await;
    assert_eq!(
        ev_direct["origin"],
        json!({"id": ack_origin, "source": "user"}),
        "stream submit 應標為 user，並帶著 ack 的送出記錄 ID：{ev_direct}"
    );

    // 4. 路徑 B：真正走 queue.rs 的 deliver_item（HTTP POST /queue 由背景 flush 送出）→ 應帶 origin.source = "user" 且無 sections。
    let queued_text = "【团队通知】队列送达测试";
    let (code, q_val) = post_json(
        format!("/sessions/{session_id}/queue"),
        json!({
            "text": queued_text,
            "page": "e2e-page-1",
            "ownerKey": "e2e-owner-1",
        }),
    )
    .await;
    assert_eq!(code, 200, "queue add: {q_val}");
    let ev_queued = wait_event(queued_text).await;
    assert!(
        ev_queued["origin"]["id"].is_string(),
        "queue deliver_item 應帶送出記錄 ID：{ev_queued}"
    );
    assert_eq!(
        ev_queued["origin"],
        json!({"id": ev_queued["origin"]["id"], "source": "user"}),
        "queue deliver_item 應標為 user：{ev_queued}"
    );

    // 5. 路徑 C：終端原始按鍵輸入（二進位訊框 0x01 + id + bytes，走 Input::Keys）→ 不登記來源，應省略 origin。
    let keys_text = "终端原始按键输入";
    let mut keys_frame = Vec::with_capacity(5 + keys_text.len() + 1);
    keys_frame.push(1u8);
    keys_frame.extend_from_slice(&2u32.to_be_bytes());
    keys_frame.extend_from_slice(keys_text.as_bytes());
    keys_frame.push(b'\r');
    ws.send(Message::Binary(keys_frame.into())).await.unwrap();
    let ev_keys = wait_event(keys_text).await;
    assert!(
        ev_keys.get("origin").is_none(),
        "終端原始按鍵不應帶 origin：{ev_keys}"
    );

    // 6. 乾淨結束會話。
    let _ = ws.close(None).await;
    let term_resp = client
        .post(backend.api(&format!("/sessions/{session_id}/terminate")))
        .bearer_auth(&backend.token)
        .send()
        .await
        .unwrap();
    assert!(term_resp.status().is_success());
}
