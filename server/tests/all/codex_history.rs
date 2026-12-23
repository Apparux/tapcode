// Codex 歷史對話的列出、範圍、綁定與合併；全部使用合成的 rollout。
use serde_json::{json, Value};
use std::{fs, io::Write, path::Path};
use tap_code_server::{
    history,
    native::{encode_cwd, Native},
    storage::{SessionInfo, Store},
};

const LEGACY: &str = "0199e3a1-5d55-7c1d-9a39-2f1f0e3b7a11";
const CURRENT: &str = "0199e3a2-8b7a-7c69-9e58-1d2c3b4a5f60";
const SUBAGENT: &str = "0199e3a3-1111-7222-8333-444455556666";
const ELSEWHERE: &str = "0199e3a4-aaaa-7bbb-8ccc-dddddddddddd";
const CONTEXT_ONLY: &str = "0199e3a5-1234-7123-8123-123456789abc";
const ARCHIVED: &str = "0199e3a6-9999-7888-8777-666655554444";
const CLAUDE: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";

fn lines(values: &[Value]) -> String {
    values.iter().map(|value| format!("{value}\n")).collect()
}

fn meta(id: &str, at: &str, cwd: &str, source: Value) -> Value {
    json!({"timestamp":at,"type":"session_meta","payload":{"id":id,"session_id":id,"timestamp":at,"cwd":cwd,"originator":"codex-tui","cli_version":"0.150.0","source":source}})
}

fn event(at: &str, payload: Value) -> Value {
    json!({"timestamp":at,"type":"event_msg","payload":payload})
}

fn rollout(home: &Path, day: &str, id: &str, content: &str) -> std::path::PathBuf {
    let directory = home.join("sessions").join(day);
    fs::create_dir_all(&directory).unwrap();
    let path = directory.join(format!("rollout-2026-10-15T07-15-26-{id}.jsonl"));
    fs::write(&path, content).unwrap();
    path
}

fn bound(id: &str, agent: &str, agent_session_id: &str, created_at: u64) -> SessionInfo {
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
        project_id: "p".into(),
        title: "恢复".into(),
        agent: agent.into(),
        executable: agent.into(),
        args: vec!["resume".into(), agent_session_id.into()],
        created_at,
        status: "exited".into(),
        exit_code: Some(0),
        terminal_title: None,
        agent_session_id: Some(agent_session_id.into()),
        replaces: None,
        worktree: None,
        parent: None,
        compare: None,
        profile: None,
        interrupted_at: None,
    }
}

#[test]
fn codex_history_lists_user_threads_with_prompts_and_bindings() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let cwd = project.path.clone();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    let home = native.codex_dir.clone();

    // 舊版格式：注入的上下文不是提示詞，提示詞取自 user_message。
    let legacy = rollout(
        &home,
        "2026/10/14",
        LEGACY,
        &lines(&[
            meta(LEGACY, "2026-10-14T01:00:00.000Z", &cwd, json!("cli")),
            json!({"timestamp":"2026-10-14T01:00:00.100Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\n</environment_context>"}]}}),
            json!({"timestamp":"2026-10-14T01:00:00.200Z","type":"turn_context","payload":{"cwd":cwd,"model":"gpt-5-codex","approval_policy":"on-request"}}),
            event(
                "2026-10-14T01:00:01.000Z",
                json!({"type":"user_message","message":"修复登录页面","images":[]}),
            ),
            event(
                "2026-10-14T01:05:00.000Z",
                json!({"type":"agent_message","message":"好"}),
            ),
        ]),
    );
    // 新版格式：提示詞取自 item_completed 的 UserMessage，超過 200 字截斷。
    rollout(
        &home,
        "2026/10/15",
        CURRENT,
        &lines(&[
            meta(CURRENT, "2026-10-15T02:00:00.000Z", &cwd, json!("vscode")),
            json!({"timestamp":"2026-10-15T02:00:00.100Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /app\n\n规则"}]}}),
            event(
                "2026-10-15T02:00:01.000Z",
                json!({"type":"item_completed","thread_id":CURRENT,"turn_id":"t1","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"长".repeat(300),"text_elements":[]}]}}),
            ),
            event(
                "2026-10-15T03:00:00.000Z",
                json!({"type":"task_complete","turn_id":"t1","duration_ms":1000}),
            ),
        ]),
    );
    // 子代理、只有注入內容、封存與非 rollout 的檔案都不列出。
    rollout(
        &home,
        "2026/10/15",
        SUBAGENT,
        &lines(&[
            meta(
                SUBAGENT,
                "2026-10-15T04:00:00.000Z",
                &cwd,
                json!({"subagent":{"thread_spawn":{"depth":1}}}),
            ),
            event(
                "2026-10-15T04:00:01.000Z",
                json!({"type":"user_message","message":"子代理任务"}),
            ),
        ]),
    );
    rollout(
        &home,
        "2026/10/15",
        CONTEXT_ONLY,
        &lines(&[
            meta(CONTEXT_ONLY, "2026-10-15T05:00:00.000Z", &cwd, json!("cli")),
            event(
                "2026-10-15T05:00:01.000Z",
                json!({"type":"user_message","message":"<environment_context>\n</environment_context>"}),
            ),
        ]),
    );
    rollout(
        &home,
        "2026/10/13",
        ELSEWHERE,
        &lines(&[
            meta(
                ELSEWHERE,
                "2026-10-13T00:00:00.000Z",
                "/srv/other",
                json!("exec"),
            ),
            event(
                "2026-10-13T00:00:01.000Z",
                json!({"type":"user_message","message":"别的项目"}),
            ),
        ]),
    );
    fs::write(home.join("sessions/2026/10/15/notes.jsonl"), "{}\n").unwrap();
    fs::create_dir_all(home.join("archived_sessions")).unwrap();
    fs::write(
        home.join("archived_sessions")
            .join(format!("rollout-2026-10-01T00-00-00-{ARCHIVED}.jsonl")),
        lines(&[
            meta(ARCHIVED, "2026-10-01T00:00:00.000Z", &cwd, json!("cli")),
            event(
                "2026-10-01T00:00:01.000Z",
                json!({"type":"user_message","message":"已封存"}),
            ),
        ]),
    )
    .unwrap();

    // 只綁定同一個 CLI 的會話，取最近建立的一個。
    store
        .save_session(&bound("older", "codex", LEGACY, 10))
        .unwrap();
    store
        .save_session(&bound("newer", "codex", LEGACY, 20))
        .unwrap();
    store
        .save_session(&bound("claude-run", "claude", CURRENT, 30))
        .unwrap();

    let all = history::list(&native, &store, "codex", None)
        .unwrap()
        .unwrap();
    assert!(!all.truncated);
    let ids = all
        .items
        .iter()
        .map(|item| item.agent_session_id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(ids, [CURRENT, LEGACY, ELSEWHERE]);
    assert_eq!(
        serde_json::to_value(&all.items[1]).unwrap(),
        json!({
            "agentSessionId":LEGACY,"cwd":cwd,"prompt":"修复登录页面",
            "createdAt":1_791_939_600_000u64,"updatedAt":1_791_939_900_000u64,
            "size":fs::metadata(&legacy).unwrap().len(),"projectId":project.id,"tapSessionId":"newer"
        })
    );
    assert_eq!(
        all.items[0].prompt.as_deref(),
        Some(format!("{}…", "长".repeat(200)).as_str())
    );
    assert_eq!(all.items[0].tap_session_id, None);
    assert_eq!(all.items[0].title, None);
    assert_eq!(all.items[2].cwd, "/srv/other");
    assert_eq!(all.items[2].project_id, None);

    let scoped = history::list(&native, &store, "codex", Some(&project.id))
        .unwrap()
        .unwrap();
    assert_eq!(
        scoped
            .items
            .iter()
            .map(|item| item.agent_session_id.as_str())
            .collect::<Vec<_>>(),
        [CURRENT, LEGACY]
    );
    assert!(history::list(&native, &store, "codex", Some("missing"))
        .unwrap()
        .is_none());

    // 檔案變動後快取失效，更新時間取最後一行。
    let mut file = fs::OpenOptions::new().append(true).open(&legacy).unwrap();
    file.write_all(
        format!(
            "{}\n",
            event(
                "2026-10-16T00:00:00.000Z",
                json!({"type":"agent_message","message":"再见"})
            )
        )
        .as_bytes(),
    )
    .unwrap();
    let again = history::list(&native, &store, "codex", None)
        .unwrap()
        .unwrap();
    assert_eq!(again.items[0].agent_session_id, LEGACY);
    assert_eq!(again.items[0].updated_at, 1_792_108_800_000);
    assert_eq!(again.items[0].prompt.as_deref(), Some("修复登录页面"));
}

#[test]
fn agent_listing_tags_and_merges_both_clis() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let cwd = project.path.clone();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    let folder = native.projects_dir().join(encode_cwd(&cwd));
    fs::create_dir_all(&folder).unwrap();
    fs::write(
        folder.join(format!("{CLAUDE}.jsonl")),
        lines(&[
            json!({"type":"user","uuid":"p","timestamp":"2026-10-14T00:00:00Z","cwd":cwd,"message":{"content":"Claude 的对话"}}),
        ]),
    )
    .unwrap();
    rollout(
        &native.codex_dir,
        "2026/10/15",
        CURRENT,
        &lines(&[
            meta(CURRENT, "2026-10-15T00:00:00.000Z", &cwd, json!("cli")),
            event(
                "2026-10-15T00:00:01.000Z",
                json!({"type":"user_message","message":"Codex 的对话"}),
            ),
        ]),
    );

    let merged = history::list_agents(&native, &store, Some(&project.id), None)
        .unwrap()
        .unwrap();
    let value = serde_json::to_value(&merged.items).unwrap();
    assert_eq!(value[0]["agent"], "codex");
    assert_eq!(value[0]["agentSessionId"], CURRENT);
    assert_eq!(value[0]["prompt"], "Codex 的对话");
    assert_eq!(value[1]["agent"], "claude");
    assert_eq!(value[1]["agentSessionId"], CLAUDE);
    assert_eq!(merged.items.len(), 2);

    let only = |agent: &str| {
        history::list_agents(&native, &store, None, Some(agent))
            .unwrap()
            .unwrap()
            .items
            .iter()
            .map(|item| (item.agent, item.item.agent_session_id.clone()))
            .collect::<Vec<_>>()
    };
    assert_eq!(only("codex"), [("codex", CURRENT.to_string())]);
    assert_eq!(only("claude"), [("claude", CLAUDE.to_string())]);
    assert!(history::list_agents(&native, &store, None, Some("gemini")).is_err());
    assert!(history::list_agents(&native, &store, Some("missing"), None)
        .unwrap()
        .is_none());
}
