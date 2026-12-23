use serde_json::{json, Value};
use std::{fs, io::Write};
use tap_code_server::{
    history,
    native::{encode_cwd, Native},
    storage::{SessionInfo, Store},
};

const FIRST: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
const SECOND: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";
const COMMANDS_ONLY: &str = "11111111-2222-4333-8444-555555555555";
const ELSEWHERE: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

fn lines(values: &[Value]) -> String {
    values.iter().map(|value| format!("{value}\n")).collect()
}

fn bound(id: &str, agent_session_id: &str, created_at: u64) -> SessionInfo {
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
        agent: "claude".into(),
        executable: "claude".into(),
        args: vec!["--resume".into(), agent_session_id.into()],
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
fn history_lists_native_conversations_with_bindings() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    let cwd = project.path.clone();
    let folder = native.projects_dir().join(encode_cwd(&cwd));
    // 子代理的逐字稿在子目錄中，不列入歷史。
    fs::create_dir_all(folder.join(FIRST).join("subagents")).unwrap();
    fs::write(
        folder.join(FIRST).join("subagents").join(format!("{SECOND}.jsonl")),
        lines(&[json!({"type":"user","timestamp":"2026-03-01T00:00:00Z","cwd":cwd,"message":{"content":"子代理"}})]),
    )
    .unwrap();
    let first = folder.join(format!("{FIRST}.jsonl"));
    let mut content = lines(&[
        json!({"type":"mode","mode":"default"}),
        json!({"type":"queue-operation","operation":"enqueue","timestamp":"2026-01-01T00:00:01Z"}),
        json!({"type":"user","isMeta":true,"uuid":"m","timestamp":"2026-01-01T00:00:02Z","cwd":cwd,"message":{"content":"<local-command-caveat>internal</local-command-caveat>"}}),
        json!({"type":"user","uuid":"c","timestamp":"2026-01-01T00:00:03Z","cwd":cwd,"message":{"content":"<command-name>/model</command-name>"}}),
        json!({"type":"user","uuid":"p","timestamp":"2026-01-01T00:00:04Z","cwd":cwd,"message":{"content":[{"type":"text","text":"<system-reminder>skip</system-reminder>"},{"type":"text","text":"修复登录页面"}]}}),
        json!({"type":"ai-title","aiTitle":"旧标题","sessionId":FIRST}),
        json!({"type":"assistant","uuid":"a","timestamp":"2026-01-01T00:05:00Z","cwd":cwd,"message":{"content":[{"type":"text","text":"好"}]}}),
        json!({"type":"ai-title","aiTitle":"修复登录","sessionId":FIRST}),
    ]);
    content.push_str("{\"type\":\"assistant\",\"timest");
    fs::write(&first, &content).unwrap();
    fs::write(
        folder.join(format!("{SECOND}.jsonl")),
        lines(&[
            json!({"type":"user","uuid":"p","timestamp":"2026-01-02T00:00:00Z","cwd":cwd,"message":{"content":"长".repeat(300)}}),
            json!({"type":"assistant","uuid":"a","timestamp":"2026-01-02T01:00:00Z","cwd":cwd,"message":{"content":[{"type":"text","text":"好"}]}}),
        ]),
    )
    .unwrap();
    fs::write(
        folder.join(format!("{COMMANDS_ONLY}.jsonl")),
        lines(&[json!({"type":"user","uuid":"c","timestamp":"2026-01-03T00:00:00Z","cwd":cwd,"message":{"content":"<command-name>/clear</command-name>"}})]),
    )
    .unwrap();
    fs::write(folder.join("notes.jsonl"), lines(&[json!({"type":"user"})])).unwrap();
    let other = native.projects_dir().join("-srv-other");
    fs::create_dir_all(&other).unwrap();
    fs::write(
        other.join(format!("{ELSEWHERE}.jsonl")),
        lines(&[json!({"type":"user","uuid":"p","timestamp":"2025-12-31T00:00:00Z","cwd":"/srv/other","message":{"content":"别的项目"}})]),
    )
    .unwrap();
    store.save_session(&bound("older", FIRST, 10)).unwrap();
    store.save_session(&bound("newer", FIRST, 20)).unwrap();

    let all = history::list(&native, &store, "claude", None)
        .unwrap()
        .unwrap();
    assert!(!all.truncated);
    let ids = all
        .items
        .iter()
        .map(|item| item.agent_session_id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(ids, [SECOND, FIRST, ELSEWHERE]);
    assert_eq!(
        serde_json::to_value(&all.items[1]).unwrap(),
        json!({
            "agentSessionId":FIRST,"cwd":cwd,"title":"修复登录","prompt":"修复登录页面",
            "createdAt":1_767_225_601_000u64,"updatedAt":1_767_225_900_000u64,
            "size":content.len(),"projectId":project.id,"tapSessionId":"newer"
        })
    );
    assert_eq!(
        serde_json::to_value(&all.items[0]).unwrap(),
        json!({
            "agentSessionId":SECOND,"cwd":cwd,"prompt":format!("{}…", "长".repeat(200)),
            "createdAt":1_767_312_000_000u64,"updatedAt":1_767_315_600_000u64,
            "size":fs::metadata(folder.join(format!("{SECOND}.jsonl"))).unwrap().len(),
            "projectId":project.id
        })
    );
    assert_eq!(all.items[2].cwd, "/srv/other");
    assert_eq!(all.items[2].project_id, None);

    let scoped = history::list(&native, &store, "claude", Some(&project.id))
        .unwrap()
        .unwrap();
    assert_eq!(
        scoped
            .items
            .iter()
            .map(|item| item.agent_session_id.as_str())
            .collect::<Vec<_>>(),
        [SECOND, FIRST]
    );
    assert!(history::list(&native, &store, "claude", Some("missing"))
        .unwrap()
        .is_none());

    // 檔案變動後快取失效：寫完的最後一行與新的標題都被讀到。
    let mut file = fs::OpenOptions::new().append(true).open(&first).unwrap();
    file.write_all(b"amp\":\"2026-01-04T00:00:00Z\"}\n")
        .unwrap();
    file.write_all(format!("{}\n", json!({"type":"ai-title","aiTitle":"第三个标题"})).as_bytes())
        .unwrap();
    let again = history::list(&native, &store, "claude", None)
        .unwrap()
        .unwrap();
    let item = &again.items[0];
    assert_eq!(item.agent_session_id, FIRST);
    assert_eq!(item.title.as_deref(), Some("第三个标题"));
    assert_eq!(item.updated_at, 1_767_484_800_000);
    assert_eq!(item.prompt.as_deref(), Some("修复登录页面"));
}

#[test]
fn conversations_in_a_projects_worktrees_belong_to_that_project() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    // 一段在主工作目錄、一段在 worktree 裡（Claude Code 依 CLI 啟動的目錄存放紀錄）。
    let write = |cwd: &str, id: &str, prompt: &str, at: &str| {
        let folder = native.projects_dir().join(encode_cwd(cwd));
        fs::create_dir_all(&folder).unwrap();
        fs::write(
            folder.join(format!("{id}.jsonl")),
            lines(&[json!({"type":"user","uuid":"p","timestamp":at,"cwd":cwd,"message":{"content":prompt}})]),
        )
        .unwrap();
    };
    let worktree = format!("{}/.tap-code/worktrees/wt-1", project.path);
    write(&project.path, FIRST, "主目录", "2026-01-01T00:00:00Z");
    write(&worktree, SECOND, "在 worktree 里", "2026-01-02T00:00:00Z");
    write("/srv/other", ELSEWHERE, "别的项目", "2026-01-03T00:00:00Z");
    let listed = history::list(&native, &store, "claude", Some(&project.id))
        .unwrap()
        .unwrap();
    let shown = listed
        .items
        .iter()
        .map(|item| (item.agent_session_id.as_str(), item.project_id.as_deref()))
        .collect::<Vec<_>>();
    // worktree 裡的對話也在專案底下，恢復時不會把 worktree 當成新的項目。
    assert_eq!(
        shown,
        [
            (SECOND, Some(project.id.as_str())),
            (FIRST, Some(project.id.as_str()))
        ]
    );
    assert_eq!(listed.items[0].cwd, worktree);
    let all = history::list(&native, &store, "claude", None)
        .unwrap()
        .unwrap();
    assert_eq!(all.items.len(), 3);
    assert_eq!(
        all.items
            .iter()
            .find(|item| item.agent_session_id == SECOND)
            .unwrap()
            .project_id
            .as_deref(),
        Some(project.id.as_str())
    );
}

#[test]
fn history_includes_team_fields_from_bound_sessions() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    let folder = native.projects_dir().join(encode_cwd(&project.path));
    fs::create_dir_all(&folder).unwrap();
    fs::write(
        folder.join(format!("{FIRST}.jsonl")),
        lines(&[json!({"type":"user","uuid":"p1","timestamp":"2026-01-01T00:00:00Z","cwd":project.path,"message":{"content":"团队任务"}})]),
    )
    .unwrap();
    fs::write(
        folder.join(format!("{SECOND}.jsonl")),
        lines(&[json!({"type":"user","uuid":"p2","timestamp":"2026-01-02T00:00:00Z","cwd":project.path,"message":{"content":"普通对话"}})]),
    )
    .unwrap();

    let mut team_session = bound("s-team-1", FIRST, 100);
    team_session.team_id = Some("team-1".into());
    team_session.team_name = Some("核心组".into());
    team_session.member_name = Some("后端开发".into());
    store.save_session(&team_session).unwrap();
    // 即使後來使用者用一般會話接續過同一原生對話，歷史紀錄仍保留團隊標籤。
    store
        .save_session(&bound("s-normal-follow", FIRST, 200))
        .unwrap();
    store.save_session(&bound("s-plain", SECOND, 150)).unwrap();

    let listed = history::list(&native, &store, "claude", Some(&project.id))
        .unwrap()
        .unwrap();
    let first_item = listed
        .items
        .iter()
        .find(|item| item.agent_session_id == FIRST)
        .unwrap();
    assert_eq!(
        first_item.tap_session_id.as_deref(),
        Some("s-normal-follow")
    );
    assert_eq!(first_item.team_id.as_deref(), Some("team-1"));
    assert_eq!(first_item.team_name.as_deref(), Some("核心组"));
    assert_eq!(first_item.member_name.as_deref(), Some("后端开发"));

    let second_item = listed
        .items
        .iter()
        .find(|item| item.agent_session_id == SECOND)
        .unwrap();
    let second_json = serde_json::to_value(second_item).unwrap();
    assert!(second_json.get("teamId").is_none());
    assert!(second_json.get("teamName").is_none());
    assert!(second_json.get("memberName").is_none());
}

#[test]
fn history_tolerates_malformed_session_field_types_in_database() {
    let directory = tempfile::tempdir().unwrap();
    let store = Store::open(&directory.path().join("data")).unwrap();
    let app = directory.path().join("app");
    fs::create_dir_all(&app).unwrap();
    let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
    let native = Native::new(
        directory.path().join("claude"),
        directory.path().join("codex"),
    );
    let folder = native.projects_dir().join(encode_cwd(&project.path));
    fs::create_dir_all(&folder).unwrap();
    fs::write(
        folder.join(format!("{FIRST}.jsonl")),
        lines(&[json!({"type":"user","uuid":"p1","timestamp":"2026-01-01T00:00:00Z","cwd":project.path,"message":{"content":"第一段历史"}})]),
    )
    .unwrap();
    fs::write(
        folder.join(format!("{SECOND}.jsonl")),
        lines(&[json!({"type":"user","uuid":"p2","timestamp":"2026-01-02T00:00:00Z","cwd":project.path,"message":{"content":"第二段历史"}})]),
    )
    .unwrap();

    // 正常紀錄搭配多筆欄位型別不符或壞 JSON 的舊紀錄。
    let mut valid_team = bound("s-valid-team", FIRST, 100);
    valid_team.team_id = Some("team-ok".into());
    valid_team.team_name = Some("稳定组".into());
    valid_team.member_name = Some("后端".into());
    store.save_session(&valid_team).unwrap();

    store
        .0
        .lock()
        .unwrap()
        .execute_batch(&format!(
            r#"INSERT INTO sessions (id, data) VALUES
               ('s-corrupt-json', '{{not-valid-json'),
               ('s-int-agent', '{{"agent":123,"agentSessionId":"{FIRST}","createdAt":500}}'),
               ('s-int-conv', '{{"agent":"claude","agentSessionId":98765,"createdAt":500}}'),
               ('s-float-and-bad-team', '{{"agent":"claude","agentSessionId":"{FIRST}","createdAt":250.9,"teamId":42,"teamName":["数组"],"memberName":{{"k":1}}}}'),
               ('s-str-created-good-team', '{{"agent":"claude","agentSessionId":"{SECOND}","createdAt":"yesterday","teamId":"team-2","teamName":"客户端组","memberName":"前端主力"}}');"#,
        ))
        .unwrap();

    let listed = history::list(&native, &store, "claude", Some(&project.id))
        .expect("舊資料欄位型別不符時歷史查詢不應失敗")
        .unwrap();
    assert_eq!(listed.items.len(), 2);

    let first_item = listed
        .items
        .iter()
        .find(|item| item.agent_session_id == FIRST)
        .unwrap();
    // 浮點數 createdAt (250.9 -> 250 > 100) 取整後生效，非字串的 teamId/teamName/memberName 忽略後保留有效團隊資訊。
    assert_eq!(
        first_item.tap_session_id.as_deref(),
        Some("s-float-and-bad-team")
    );
    assert_eq!(first_item.team_id.as_deref(), Some("team-ok"));
    assert_eq!(first_item.team_name.as_deref(), Some("稳定组"));
    assert_eq!(first_item.member_name.as_deref(), Some("后端"));

    let second_item = listed
        .items
        .iter()
        .find(|item| item.agent_session_id == SECOND)
        .unwrap();
    // 非數字字串 createdAt 按預設值 0 處理，其餘正常的字串團隊欄位照常返回。
    assert_eq!(
        second_item.tap_session_id.as_deref(),
        Some("s-str-created-good-team")
    );
    assert_eq!(second_item.team_id.as_deref(), Some("team-2"));
    assert_eq!(second_item.team_name.as_deref(), Some("客户端组"));
    assert_eq!(second_item.member_name.as_deref(), Some("前端主力"));
}
