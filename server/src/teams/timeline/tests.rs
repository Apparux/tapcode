use super::*;
use crate::approvals::{Approval, Choice, Decision, Outcome, Question};

const BASE_NOW: u64 = 100_000_000;

fn sample_team(id: &str) -> TeamRecord {
    TeamRecord {
        id: id.into(),
        name: "测试团队".into(),
        project_id: "proj-1".into(),
        auto_worktree: false,
        idle_sleep_minutes: 10,
        notify_leader: true,
        require_plan_approval: false,
        rework_limit: DEFAULT_REWORK_LIMIT,
        watchdog_profile: Default::default(),
        status: "active".into(),
        created_at: 1_000,
        updated_at: 1_000,
    }
}

fn sample_member_rec(
    team_id: &str,
    session_id: &str,
    name: &str,
    role: &str,
    sort_order: i64,
    agent: &str,
) -> TeamMemberRecord {
    TeamMemberRecord {
        team_id: team_id.into(),
        session_id: session_id.into(),
        display_name: name.into(),
        role: role.into(),
        use_worktree: false,
        sort_order,
        agent: agent.into(),
        args: Vec::new(),
        profile: None,
        context_window: None,
        role_prompt: None,
        sleeping_at: None,
        vacation_since: None,
        vacation_until: None,
        color_index: None,
    }
}

fn base_input() -> TimelineInput {
    TimelineInput {
        team_id: "team-1".into(),
        revision: 9,
        last_seq: 42,
        earliest_event_at: Some(1_000),
        primary_leader: Some("lead".into()),
        effective_leader: Some("lead".into()),
        leader_sessions: HashSet::from(["lead".to_string()]),
        members: vec![
            TimelineMemberInput {
                session_id: "lead".into(),
                name: "统筹".into(),
                role: "leader".into(),
                agent: "claude".into(),
                color_index: None,
            },
            TimelineMemberInput {
                session_id: "m1".into(),
                name: "前端主力".into(),
                role: "member".into(),
                agent: "agy".into(),
                color_index: Some(0),
            },
            TimelineMemberInput {
                session_id: "m2".into(),
                name: "后端主力".into(),
                role: "member".into(),
                agent: "codex".into(),
                color_index: Some(1),
            },
        ],
        ..Default::default()
    }
}

fn make_task(
    id: &str,
    code: &str,
    status: &str,
    assignee: Option<&str>,
    finished_at: Option<u64>,
) -> TimelineTaskRow {
    TimelineTaskRow {
        id: id.into(),
        code: code.into(),
        title: format!("任务{code}"),
        status: status.into(),
        assignee: assignee.map(str::to_string),
        rework_of: None,
        finished_at,
        stage: Some("develop".into()),
        review_of: None,
    }
}

fn make_attempt(
    id: &str,
    task_id: &str,
    session_id: &str,
    written_at: Option<u64>,
    confirmed_at: Option<u64>,
    concluded_at: Option<u64>,
) -> TimelineAttemptRow {
    TimelineAttemptRow {
        id: id.into(),
        task_id: task_id.into(),
        session_id: session_id.into(),
        written_at,
        confirmed_at,
        concluded_at,
    }
}

#[test]
fn color_index_allocation_preserves_existing_slots_across_remove_reconnect_and_overflow() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    insert_team(&store, &sample_team("t-color")).unwrap();

    // 統籌與臨時統籌不佔號，回 None。
    insert_member(
        &store,
        &sample_member_rec("t-color", "lead", "统筹", "leader", 0, "claude"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec(
            "t-color",
            "deputy",
            "临时统筹",
            "acting_leader",
            0,
            "claude",
        ),
    )
    .unwrap();

    // 依序加入 8 位成員，編號 0..=7。
    for idx in 0..8 {
        insert_member(
            &store,
            &sample_member_rec(
                "t-color",
                &format!("s-{idx}"),
                &format!("成员{idx}"),
                "member",
                idx + 1,
                "codex",
            ),
        )
        .unwrap();
    }
    let loaded = load_members(&store, "t-color").unwrap();
    let by_sid: HashMap<&str, Option<u8>> = loaded
        .iter()
        .map(|m| (m.session_id.as_str(), m.color_index))
        .collect();
    assert_eq!(by_sid["lead"], None);
    assert_eq!(by_sid["deputy"], None);
    for idx in 0..8u8 {
        assert_eq!(by_sid[format!("s-{idx}").as_str()], Some(idx));
    }

    // 滿 8 個時：第 9 位取使用人數最少、號碼最小的 0 號；第 10 位取 1 號。
    insert_member(
        &store,
        &sample_member_rec("t-color", "s-8", "成员8", "member", 9, "agy"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-color", "s-9", "成员9", "member", 10, "agy"),
    )
    .unwrap();
    let loaded = load_members(&store, "t-color").unwrap();
    let by_sid: HashMap<&str, Option<u8>> = loaded
        .iter()
        .map(|m| (m.session_id.as_str(), m.color_index))
        .collect();
    assert_eq!(by_sid["s-8"], Some(0));
    assert_eq!(by_sid["s-9"], Some(1));

    // 移出唯一的 3 號成員：其他人編號不變；再加入新成員時補進空出的最小號 3 號。
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "DELETE FROM team_members WHERE team_id = 't-color' AND session_id = 's-3'",
            [],
        )
        .unwrap();
    let after_remove = load_members(&store, "t-color").unwrap();
    for m in &after_remove {
        if let Some(expected) = by_sid.get(m.session_id.as_str()) {
            assert_eq!(&m.color_index, expected, "{} 的編號不應變動", m.session_id);
        }
    }
    insert_member(
        &store,
        &sample_member_rec("t-color", "s-fill", "补位成员", "member", 11, "claude"),
    )
    .unwrap();
    let after_fill = load_members(&store, "t-color").unwrap();
    let fill_member = after_fill
        .iter()
        .find(|m| m.session_id == "s-fill")
        .unwrap();
    assert_eq!(fill_member.color_index, Some(3));

    // 恢復會話換掉 session_id、休假、改排序與名稱都不改號。
    replace_member_session(&store, "t-color", "s-fill", "s-fill-resumed").unwrap();
    set_member_vacation_db(
        &store,
        "t-color",
        "s-fill-resumed",
        Some(5_000),
        Some(9_000),
    )
    .unwrap();
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE team_members SET display_name = '改名后', sort_order = 99, agent = 'agy'
             WHERE team_id = 't-color' AND session_id = 's-fill-resumed'",
            [],
        )
        .unwrap();
    let after_ops = load_members(&store, "t-color").unwrap();
    let resumed = after_ops
        .iter()
        .find(|m| m.session_id == "s-fill-resumed")
        .unwrap();
    assert_eq!(resumed.color_index, Some(3));
}

#[test]
fn segments_cover_four_end_sources_continuation_steer_reassign_open_and_cross_range() {
    let mut input = base_input();

    // 1. T1：續派（att-1 有 concluded_at，優先於下一次起點；att-2 無 concluded_at，被插入的 att-3 起點截束；att-3 仍在進行中）。
    let mut t1 = make_task("id-t1", "T1", "running", Some("m1"), None);
    t1.rework_of = Some("T0".into());
    input.tasks.push(t1);
    input.attempts.extend([
        // 未送達（written_at 與 confirmed_at 皆空）：不列。
        make_attempt("att-queued", "id-t1", "m1", None, None, None),
        // 來源 1：concluded_at = 1_500（早於下一次送達 2_000）。
        make_attempt("att-1", "id-t1", "m1", Some(950), Some(1_000), Some(1_500)),
        // 來源 2：無 concluded_at，取同一任務下一次送達的起點 2_600（只有 written_at 無 confirmed_at 時退回 written_at）。
        make_attempt("att-2", "id-t1", "m1", Some(2_000), None, None),
        // 來源 4：最後一次且任務仍在進行 → end: None, open: true。
        make_attempt("att-3", "id-t1", "m1", Some(2_550), Some(2_600), None),
    ]);

    // 2. T2：中途轉派（m1 → m2），m1 段終點取 m2 送達起點 4_000，m2 段終點取任務 finished_at = 5_500（來源 3）。
    let mut t2 = make_task("id-t2", "T2", "done", Some("m2"), Some(5_500));
    t2.stage = None;
    t2.review_of = Some("T1".into());
    input.tasks.push(t2);
    input.attempts.extend([
        make_attempt("att-t2-m1", "id-t2", "m1", Some(3_000), Some(3_100), None),
        make_attempt("att-t2-m2", "id-t2", "m2", Some(3_900), Some(4_000), None),
    ]);

    // 3. T3：跨範圍（在 from=1_800 前開始、在範圍內 1_900 結束），應原樣回傳不裁切。
    input
        .tasks
        .push(make_task("id-t3", "T3", "done", Some("m2"), Some(1_900)));
    input.attempts.push(make_attempt(
        "att-t3",
        "id-t3",
        "m2",
        Some(500),
        Some(600),
        Some(1_900),
    ));

    // 4. T4：完全落在 from=1_800 之前，不應出現。
    input
        .tasks
        .push(make_task("id-t4", "T4", "done", Some("m2"), Some(1_700)));
    input.attempts.push(make_attempt(
        "att-t4",
        "id-t4",
        "m2",
        Some(400),
        Some(500),
        Some(1_700),
    ));

    let snap = project(&input, 1_800, 5_000, BASE_NOW);
    let summary: Vec<(&str, &str, Option<&str>, u64, Option<u64>, bool)> = snap
        .segments
        .iter()
        .map(|s| {
            (
                s.id.as_str(),
                s.session_id.as_str(),
                s.stage,
                s.start,
                s.end,
                s.open,
            )
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            // T3 跨起點邊界不裁切（start 維持 600）。
            ("att-t3", "m2", Some("develop"), 600, Some(1_900), false),
            // T1 att-1 結束於 1_500 < 1_800 不在範圍內；att-2 與 att-3 在範圍內。
            ("att-2", "m1", Some("develop"), 2_000, Some(2_600), false),
            ("att-3", "m1", Some("develop"), 2_600, None, true),
            // T2 轉派兩段各歸 m1、m2，且 m2 段跨終點邊界（5_500 > 5_000）不裁切；review_of 推得 stage="review"。
            ("att-t2-m1", "m1", Some("review"), 3_100, Some(4_000), false),
            ("att-t2-m2", "m2", Some("review"), 4_000, Some(5_500), false),
        ]
    );
    assert_eq!(snap.segments[1].rework_of.as_deref(), Some("T0"));
}

#[test]
fn approvals_record_resolved_at_and_preserve_legacy_null_end_without_leaking_detail() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    let team = sample_team("t-ap");
    insert_team(&store, &team).unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-ap", "lead", "统筹", "leader", 0, "claude"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-ap", "m1", "成员甲", "member", 1, "claude"),
    )
    .unwrap();

    // 1. 新審批：到達後經 record_approval_resolved 寫入 resolvedAt，且 detail 含敏感長命令。
    let approval = Approval {
        id: "ap-new".into(),
        tool: "Bash".into(),
        summary: "执行构建检查".into(),
        detail: Some("SECRET_TOKEN=xyz123456 cargo test --all".into()),
        detail_kind: None,
        fields: Vec::new(),
        session_rule: None,
        questions: Vec::new(),
        options: Vec::new(),
        drive: false,
        screen_fingerprint: None,
        supports_amend: false,
        skippable: false,
        command_warning: None,
        truncated: false,
        sandbox_bypass: false,
        lead: None,
        tool_use_id: None,
        at: 1_000,
    };
    let created = append_event(
        &store,
        "t-ap",
        "approval",
        Some("m1"),
        None,
        approval_payload(&approval, None),
    )
    .unwrap();
    assert!(record_approval_resolved(
        &store,
        "ap-new",
        &Outcome::Decided {
            decision: Decision::Allow,
            message: None,
        }
    )
    .unwrap());

    // 2. 舊版已處理審批：resolved=true 但無 resolvedAt。
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('t-ap', 'approval', 'm1', NULL, ?1, ?2)",
            params![
                json!({
                    "approvalId": "ap-legacy",
                    "tool": "Edit",
                    "summary": "修改配置文件",
                    "detail": "SENSITIVE_FILE_BODY",
                    "resolved": true,
                    "decision": "allow"
                })
                .to_string(),
                created.created_at as i64,
            ],
        )
        .unwrap();
    }

    // 3. 尚未處理的提問卡：open=true, end=None, kind="question"。
    let question_ap = Approval {
        id: "ap-open-q".into(),
        tool: "AskUserQuestion".into(),
        summary: String::new(),
        detail: None,
        detail_kind: None,
        fields: Vec::new(),
        session_rule: None,
        questions: vec![Question {
            other: None,
            header: "方案".into(),
            question: "是否启用新缓存？\n第二行补充".into(),
            multi_select: false,
            options: vec![Choice {
                label: "启用".into(),
                description: None,
            }],
        }],
        options: Vec::new(),
        drive: false,
        screen_fingerprint: None,
        supports_amend: false,
        skippable: false,
        command_warning: None,
        truncated: false,
        sandbox_bypass: false,
        lead: None,
        tool_use_id: None,
        at: 1_000,
    };
    append_event(
        &store,
        "t-ap",
        "approval",
        Some("lead"),
        None,
        approval_payload(&question_ap, None),
    )
    .unwrap();

    // 4. 共同等待（decision）。
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_waits (team_id, id, kind, question, detail, options_json, source_session_id, state, revision, created_at, updated_at)
             VALUES ('t-ap', 'D1', 'decision', '保留兼容接口吗？', 'PRIVATE_DETAIL_BODY', '[]', 'lead', 'open', 1, ?1, ?1)",
            params![created.created_at as i64 + 10],
        )
        .unwrap();
    }

    let now_ts = now() + 5_000;
    let from = created.created_at.saturating_sub(1_000);
    let input = {
        let conn = store.0.lock().unwrap();
        load_timeline_input(&conn, "t-ap", "测试团队", from, now_ts, now_ts, 0).unwrap()
    };
    let snap = project(&input, from, now_ts, now_ts);

    let by_id: HashMap<&str, &TimelineWait> =
        snap.waits.iter().map(|w| (w.id.as_str(), w)).collect();
    let new_wait = by_id["approval:ap-new"];
    assert_eq!(new_wait.kind, "approval");
    assert!(!new_wait.open);
    assert!(new_wait.end.is_some_and(|end| end >= new_wait.start));

    let legacy_wait = by_id["approval:ap-legacy"];
    assert_eq!(legacy_wait.kind, "approval");
    assert!(!legacy_wait.open);
    assert_eq!(legacy_wait.end, None);

    let open_q = by_id["approval:ap-open-q"];
    assert_eq!(open_q.kind, "question");
    assert!(open_q.open);
    assert_eq!(open_q.end, None);
    assert_eq!(open_q.summary, "是否启用新缓存？ 第二行补充");

    let shared = by_id["wait:D1"];
    assert_eq!(shared.kind, "decision");
    assert!(shared.open);
    assert_eq!(shared.end, None);

    let serialized = serde_json::to_string(&snap).unwrap();
    assert!(!serialized.contains("SECRET_TOKEN"));
    assert!(!serialized.contains("SENSITIVE_FILE_BODY"));
    assert!(!serialized.contains("PRIVATE_DETAIL_BODY"));
}

#[test]
fn links_include_dispatch_user_and_deduplicated_reports_while_ignoring_replies() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    insert_team(&store, &sample_team("t-links")).unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-links", "lead", "统筹", "leader", 0, "claude"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-links", "m1", "前端", "member", 1, "agy"),
    )
    .unwrap();

    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at)
             VALUES ('tk-1', 't-links', 'T1', 'm1', '导航改造', 'FULL_TASK_PROMPT_NEVER_RETURNED', 'done', 1000, 5000)",
            [],
        )
        .unwrap();
        let insert_ev = |kind: &str,
                         sid: Option<&str>,
                         tid: Option<&str>,
                         at: i64,
                         payload: Value| {
            conn.execute(
                "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                 VALUES ('t-links', ?1, ?2, ?3, ?4, ?5)",
                params![kind, sid, tid, payload.to_string(), at],
            )
            .unwrap();
        };

        // 1. 使用者發給統籌。
        insert_ev(
            "user_msg",
            Some("lead"),
            None,
            1_100,
            json!({"text": "请开始导航改造", "targetSessionId": "lead", "targetName": "统筹"}),
        );
        // 2. 派工、續派、插入。
        insert_ev(
            "dispatch",
            Some("lead"),
            Some("tk-1"),
            1_200,
            json!({"text": "派发 T1", "assignments": [{"code": "T1", "sessionId": "m1", "memberName": "前端"}]}),
        );
        insert_ev(
            "dispatch",
            Some("lead"),
            Some("tk-1"),
            1_500,
            json!({"text": "续派 T1", "taskAction": "resume", "assignments": [{"code": "T1", "sessionId": "m1", "memberName": "前端"}]}),
        );
        insert_ev(
            "dispatch",
            Some("lead"),
            Some("tk-1"),
            1_600,
            json!({"text": "插入补充说明", "assignments": [{"code": "T1", "sessionId": "m1", "memberName": "前端"}]}),
        );
        // 3. 一般 reply 與無結論的 member_update：不得列入 links。
        insert_ev(
            "reply",
            Some("m1"),
            Some("tk-1"),
            1_700,
            json!({"key": "rep-1", "text": "FULL_TRANSCRIPT_REPLY_BODY"}),
        );
        insert_ev(
            "member_update",
            Some("m1"),
            Some("tk-1"),
            1_750,
            json!({"text": "中间回合无结论", "workKind": "progress"}),
        );
        // 4. 進度回報與受阻回報。
        insert_ev(
            "task_progress",
            Some("m1"),
            Some("tk-1"),
            1_800,
            json!({"taskCode": "T1", "summary": "已完成一半", "text": "已完成一半"}),
        );
        insert_ev(
            "task_blocked",
            Some("m1"),
            Some("tk-1"),
            1_900,
            json!({"taskCode": "T1", "summary": "等待接口确认", "incidentId": "inc-1"}),
        );
        // 同 incidentId 重複受阻事件只留一筆。
        insert_ev(
            "task_blocked",
            Some("m1"),
            Some("tk-1"),
            1_910,
            json!({"taskCode": "T1", "summary": "等待接口确认", "incidentId": "inc-1"}),
        );
        // 5. 完成回報 + 同 conclusionKey 的自動投影 member_update → 只留一筆。
        insert_ev(
            "task_done",
            Some("m1"),
            Some("tk-1"),
            2_200,
            json!({"taskCode": "T1", "summary": "导航改造已完成", "workKind": "conclusion", "attemptId": "att-1", "conclusionKey": "ck-1"}),
        );
        insert_ev(
            "member_update",
            Some("m1"),
            Some("tk-1"),
            2_205,
            json!({"taskCode": "T1", "summary": "自动投影的重复结论", "autoProjected": true, "workKind": "conclusion", "attemptId": "att-1", "conclusionKey": "ck-1"}),
        );
        // 6. 單獨帶結論的 member_update（無顯式 task_done）→ 保留一筆。
        insert_ev(
            "member_update",
            Some("m1"),
            Some("tk-1"),
            2_600,
            json!({"taskCode": "T1", "summary": "补充说明已验证", "autoProjected": true, "workKind": "conclusion", "conclusionKey": "ck-2"}),
        );
    }

    let input = {
        let conn = store.0.lock().unwrap();
        load_timeline_input(&conn, "t-links", "测试团队", 1_000, 3_000, 3_000, 0).unwrap()
    };
    let snap = project(&input, 1_000, 3_000, 3_000);
    let summary: Vec<(&str, &str, &str, u64, &str)> = snap
        .links
        .iter()
        .map(|l| {
            (
                l.kind,
                l.from.as_str(),
                l.to.as_str(),
                l.at,
                l.text.as_str(),
            )
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            ("user", "user", "lead", 1_100, "请开始导航改造"),
            ("dispatch", "lead", "m1", 1_200, "派发 T1"),
            ("dispatch", "lead", "m1", 1_500, "续派 T1"),
            ("dispatch", "lead", "m1", 1_600, "插入补充说明"),
            ("report", "m1", "lead", 1_800, "已完成一半"),
            ("report", "m1", "lead", 1_900, "等待接口确认"),
            ("report", "m1", "lead", 2_200, "导航改造已完成"),
            ("report", "m1", "lead", 2_600, "补充说明已验证"),
        ]
    );
    let serialized = serde_json::to_string(&snap).unwrap();
    assert!(!serialized.contains("FULL_TRANSCRIPT_REPLY_BODY"));
    assert!(!serialized.contains("FULL_TASK_PROMPT_NEVER_RETURNED"));
}

#[test]
fn removed_members_and_reconnected_aliases_resolve_cleanly() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    insert_team(&store, &sample_team("t-left")).unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-left", "lead", "统筹", "leader", 0, "claude"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-left", "m-old", "留任成员", "member", 1, "codex"),
    )
    .unwrap();

    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at, finished_at)
             VALUES
               ('tk-stay', 't-left', 'T1', 'm-old', '留任任务', 'done', 1000, 1500, 1500),
               ('tk-known', 't-left', 'T2', 'left-known', '已知离队任务', 'done', 1000, 1600, 1600),
               ('tk-anon', 't-left', 'T3', 'left-anon', '未知离队任务', 'done', 1000, 1700, 1700)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, confirmed_at, write_state)
             VALUES
               ('a-stay', 't-left', 'tk-stay', 'm-old', 'q1', 'assign', 'd1', 1000, 1050, 1100, 'written'),
               ('a-known', 't-left', 'tk-known', 'left-known', 'q2', 'assign', 'd2', 1000, 1150, 1200, 'written'),
               ('a-anon', 't-left', 'tk-anon', 'left-anon', 'q3', 'assign', 'd3', 1000, 1250, 1300, 'written')",
            [],
        )
        .unwrap();
        // left-known 有移出事件記錄名稱；left-anon 完全無名稱紀錄。
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('t-left', 'system', 'left-known', NULL, ?1, 1800)",
            params![json!({"text": "成员「小乔」已移出团队"}).to_string()],
        )
        .unwrap();
    }

    // 留任成員換了會話 ID（m-old → m-new），舊 attempt 仍記 m-old，但透過 alias 應歸回 m-new 且不出現假離隊列。
    replace_member_session(&store, "t-left", "m-old", "m-new").unwrap();

    let input = {
        let conn = store.0.lock().unwrap();
        load_timeline_input(&conn, "t-left", "测试团队", 900, 2_000, 2_000, 0).unwrap()
    };
    let snap = project(&input, 900, 2_000, 2_000);

    let members: Vec<(&str, &str, Option<u8>, bool)> = snap
        .members
        .iter()
        .map(|m| {
            (
                m.session_id.as_str(),
                m.name.as_str(),
                m.color_index,
                m.left,
            )
        })
        .collect();
    assert_eq!(
        members,
        vec![
            ("lead", "统筹", None, false),
            ("m-new", "留任成员", Some(0), false),
            ("left-known", "小乔", None, true),
            ("left-anon", "已离开的成员", None, true),
        ]
    );
    assert_eq!(snap.segments[0].session_id, "m-new");
}

#[test]
fn caps_at_2000_newest_items_and_marks_truncated() {
    let mut input = base_input();
    input.tasks.push(make_task(
        "tk-many",
        "T1",
        "done",
        Some("m1"),
        Some(9_000_000),
    ));
    for i in 0..2_005u64 {
        let start = 10_000 + i * 10;
        input.attempts.push(make_attempt(
            &format!("att-{i:04}"),
            "tk-many",
            "m1",
            Some(start),
            Some(start),
            Some(start + 5),
        ));
        input.link_events.push(TimelineEventRow {
            seq: (i + 1) as i64,
            kind: "user_msg".into(),
            session_id: Some("lead".into()),
            task_id: None,
            created_at: start,
            target_session_id: Some("lead".into()),
            task_code: None,
            text: format!("msg-{i}"),
            work_kind: None,
            attempt_id: None,
            conclusion_key: None,
            reply_key: None,
            incident_id: None,
            auto_projected: false,
        });
    }

    let snap = project(&input, 1_000, 10_000_000, 10_000_000);
    assert!(snap.truncated);
    assert_eq!(snap.segments.len(), 2_000);
    assert_eq!(snap.links.len(), 2_000);
    // 保留較新的 2000 筆（前 5 筆 0..5 被捨棄，從第 5 筆起按時間升序排列）。
    assert_eq!(snap.segments.first().unwrap().id, "att-0005");
    assert_eq!(snap.segments.last().unwrap().id, "att-2004");
    assert_eq!(snap.links.first().unwrap().seq, 6);
    assert_eq!(snap.links.last().unwrap().seq, 2_005);
}

#[test]
fn text_clipping_strips_newlines_and_caps_at_200_unicode_chars() {
    let raw = format!("第一行\r\n第二行\n\n{}", "字".repeat(240));
    let clipped = clip_one_line(&raw, 200);
    assert!(!clipped.contains('\n') && !clipped.contains('\r'));
    assert_eq!(clipped.chars().count(), 200);
    assert!(clipped.ends_with('…'));
    assert!(clipped.starts_with("第一行 第二行 "));
}

#[test]
fn window_validation_rejects_inverted_or_over_31_days_and_defaults_24h() {
    let now_ts = 5_000_000_000;
    assert_eq!(
        resolve_window(&TimelineQuery::default(), now_ts).unwrap(),
        (now_ts - DAY_MS, now_ts)
    );
    assert!(resolve_window(
        &TimelineQuery {
            from: Some(1_000),
            to: Some(1_000),
        },
        now_ts
    )
    .is_err());
    assert!(resolve_window(
        &TimelineQuery {
            from: Some(2_000),
            to: Some(1_000),
        },
        now_ts
    )
    .is_err());
    assert_eq!(
        resolve_window(
            &TimelineQuery {
                from: Some(now_ts - 31 * DAY_MS),
                to: Some(now_ts),
            },
            now_ts
        )
        .unwrap(),
        (now_ts - 31 * DAY_MS, now_ts)
    );
    assert!(resolve_window(
        &TimelineQuery {
            from: Some(now_ts - 31 * DAY_MS - 1),
            to: Some(now_ts),
        },
        now_ts
    )
    .is_err());
}

#[test]
fn verifies_marks_and_digest_follow_content_excluding_as_of_and_revision() {
    let mut input = base_input();
    input.verifies.extend([
        TimelineVerifyRow {
            id: "v-pass".into(),
            name: "后端测试".into(),
            status: "passed".into(),
            queued_at: Some(1_900),
            started_at: Some(2_000),
            finished_at: Some(2_500),
        },
        TimelineVerifyRow {
            id: "v-run".into(),
            name: "前端检查".into(),
            status: "running".into(),
            queued_at: Some(2_600),
            started_at: Some(2_700),
            finished_at: None,
        },
    ]);
    input.batches.extend([
        TimelineBatchRow {
            id: "B1".into(),
            title: "第一批".into(),
            status: "merged".into(),
            started_at: 1_500,
            ended_at: Some(2_800),
        },
        TimelineBatchRow {
            id: "B2".into(),
            title: "已取消批次".into(),
            status: "cancelled".into(),
            started_at: 1_600,
            ended_at: Some(1_700),
        },
    ]);
    input.requirements.push(TimelineRequirementRow {
        id: "R1".into(),
        title: "时间线视图".into(),
        status: "done".into(),
        created_at: 1_200,
        finished_at: Some(2_900),
    });

    let first = project(&input, 1_400, 3_000, 5_000);
    assert_eq!(first.verifies.len(), 2);
    assert_eq!(first.verifies[0].end, Some(2_500));
    assert_eq!(first.verifies[1].end, None);
    let marks: Vec<(&str, &str, u64)> = first
        .marks
        .iter()
        .map(|m| (m.kind, m.ref_id.as_str(), m.at))
        .collect();
    assert_eq!(
        marks,
        vec![
            ("batchStarted", "B1", 1_500),
            ("batchMerged", "B1", 2_800),
            ("requirementDone", "R1", 2_900),
        ]
    );

    // 變更 revision 與 asOf 不影響 digest；變更內容則改變 digest。
    let mut same_content = input.clone();
    same_content.revision = 999;
    let second = project(&same_content, 1_400, 3_000, 99_000);
    assert_eq!(first.digest, second.digest);

    same_content.verifies[0].status = "failed".into();
    let third = project(&same_content, 1_400, 3_000, 99_000);
    assert_ne!(first.digest, third.digest);
}

#[test]
fn timeline_sql_queries_all_use_indexes_in_explain_query_plan() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    let conn = store.0.lock().unwrap();

    let queries: &[(&str, &str, &[&dyn rusqlite::ToSql])] = &[
        ("last_seq", SQL_LAST_SEQ, &[&"t1"]),
        ("earliest_event", SQL_EARLIEST_EVENT, &[&"t1"]),
        ("session_aliases", SQL_SESSION_ALIASES, &[&"t1"]),
        ("tasks", SQL_TASKS, &[&"t1"]),
        ("attempts", SQL_ATTEMPTS, &[&"t1"]),
        ("link_events", SQL_LINK_EVENTS, &[&"t1", &1000i64, &2000i64]),
        ("approval_events", SQL_APPROVAL_EVENTS, &[&"t1", &2000i64]),
        ("shared_waits", SQL_SHARED_WAITS, &[&"t1"]),
        ("verifies", SQL_VERIFIES, &[&"t1"]),
        ("batches", SQL_BATCHES, &[&"t1"]),
        ("requirements", SQL_REQUIREMENTS, &[&"t1"]),
        ("leader_terms", SQL_LEADER_TERMS, &[&"t1"]),
        ("historical_names", SQL_HISTORICAL_NAME_EVENTS, &[&"t1"]),
    ];

    for &(label, sql, params_slice) in queries {
        let explain = format!("EXPLAIN QUERY PLAN {sql}");
        let mut stmt = conn.prepare(&explain).unwrap();
        let details: Vec<String> = stmt
            .query_map(params_slice, |row| row.get::<_, String>(3))
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert!(
            !details.is_empty() && details.iter().any(|d| d.contains("INDEX")),
            "{label} 未命中索引：{details:?}"
        );
        assert!(
            details.iter().all(|d| !d.starts_with("SCAN ")),
            "{label} 出現全表掃描：{details:?}"
        );
    }
}

#[test]
fn dispatch_events_attach_effective_prompt_with_truncation_without_exposing_in_timeline_links() {
    let dir = tempfile::tempdir().unwrap();
    let state = Arc::new(AppState::for_test(dir.path()));
    struct Stop<'a>(&'a Manager);
    impl Drop for Stop<'_> {
        fn drop(&mut self) {
            self.0.shutdown();
        }
    }
    let _stop = Stop(&state.sessions);

    let project = dir.path().join("proj");
    std::fs::create_dir_all(&project).unwrap();
    let mut team = sample_team("t-dispatch-prompt");
    team.project_id = state
        .store
        .add_project("测试项目", project.to_str().unwrap())
        .unwrap()
        .id;
    insert_team(&state.store, &team).unwrap();

    let mut lead = sample_member_rec(
        &team.id,
        &format!("{PENDING_PREFIX}lead"),
        "统筹",
        "leader",
        0,
        "shell",
    );
    let mut active_dev = sample_member_rec(
        &team.id,
        &format!("{PENDING_PREFIX}dev"),
        "前端",
        "member",
        1,
        "shell",
    );
    let waiting_dev = sample_member_rec(
        &team.id,
        &format!("{PENDING_PREFIX}wait-dev"),
        "后备",
        "member",
        2,
        "shell",
    );
    for m in [&lead, &active_dev, &waiting_dev] {
        insert_member(&state.store, m).unwrap();
    }

    let (lead_sid, _) =
        ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
    let (dev_sid, _) =
        ensure_member_running(&state.sessions, &state.store, &team, &mut active_dev).unwrap();
    let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
    let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
    lead_rt.wait_shell_ready();
    dev_rt.wait_shell_ready();
    *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

    // 1. 初次派工帶多行內容（<= 4000 字）：寫入完整 prompt，不帶 promptTruncated。
    let initial_prompt = "INITIAL_DISPATCH_BODY_LINE1\n第二行说明\n第三行验收";
    let r1 = ipc_assign(
        &state,
        &team,
        &lead,
        &json!({
            "to": "前端",
            "title": "时间线卡片",
            "prompt": initial_prompt,
        }),
    )
    .unwrap();
    let t1_code = r1["task"]["code"].as_str().unwrap().to_string();
    let drain_dev_queue = || {
        let qids: Vec<String> = dev_rt
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .map(|i| i.id.clone())
            .collect();
        for qid in qids {
            let _ = task_delivered(&state.store, &dev_sid, &qid);
            let _ = dev_rt.queue.lock().unwrap().finish(&qid, None);
        }
    };
    drain_dev_queue();

    // 2. 續派同一任務帶新的續派內容：dispatch 事件記的是這次續派內容，不是原任務內容。
    let resume_prompt = "CONTINUATION_ONLY_BODY\n请补做边界测试";
    ipc_assign(
        &state,
        &team,
        &lead,
        &json!({
            "task": t1_code,
            "prompt": resume_prompt,
        }),
    )
    .unwrap();
    drain_dev_queue();

    // 3. 續派不帶 prompt（或空白）：不寫入 prompt 與 promptTruncated。
    ipc_assign(
        &state,
        &team,
        &lead,
        &json!({
            "task": t1_code,
            "title": "时间线卡片（催办）",
            "prompt": "   ",
        }),
    )
    .unwrap();
    drain_dev_queue();

    // 4. 等待資源分支 + 超過 4000 字：截斷至 4000 字並標記 promptTruncated: true。
    admission::set_test_resources(
        &state.store,
        admission::TestSnapshot {
            memory: Some((6 * 1024 * 1024 * 1024, 500 * 1024 * 1024)),
            slice_headroom: None,
        },
    );
    let long_prompt = format!("LONG_HEAD\n{}", "字".repeat(4_200));
    assert!(long_prompt.chars().count() > 4_000);
    let r_wait = ipc_assign(
        &state,
        &team,
        &lead,
        &json!({
            "to": "后备",
            "title": "等待资源任务",
            "prompt": long_prompt,
        }),
    )
    .unwrap();
    assert_eq!(r_wait["delivery"], "waiting_resources");

    let dispatches: Vec<TeamEvent> = load_events(&state.store, &team.id, 0)
        .unwrap()
        .into_iter()
        .filter(|ev| ev.kind == "dispatch")
        .collect();
    assert_eq!(dispatches.len(), 4);

    assert_eq!(dispatches[0].payload["prompt"], json!(initial_prompt));
    assert_eq!(dispatches[0].payload.get("promptTruncated"), None);

    assert_eq!(dispatches[1].payload["prompt"], json!(resume_prompt));
    assert_ne!(dispatches[1].payload["prompt"], json!(initial_prompt));
    assert_eq!(dispatches[1].payload.get("promptTruncated"), None);

    assert_eq!(dispatches[2].payload.get("prompt"), None);
    assert_eq!(dispatches[2].payload.get("promptTruncated"), None);

    let truncated_str = dispatches[3].payload["prompt"].as_str().unwrap();
    assert_eq!(truncated_str.chars().count(), 4_000);
    assert!(truncated_str.starts_with("LONG_HEAD\n字"));
    assert_eq!(dispatches[3].payload["promptTruncated"], json!(true));

    // 時間線接口的 links[].text 維持只取 text，絕不把 prompt 放進時間線回應。
    let now_ts = now() + 5_000;
    let snap = build_timeline(
        &state,
        &team.id,
        now_ts.saturating_sub(DAY_MS),
        now_ts,
        now_ts,
    )
    .unwrap()
    .unwrap();
    assert_eq!(snap.links.len(), 4);
    for link in &snap.links {
        assert!(link.text.starts_with("已将任务 "));
    }
    let serialized = serde_json::to_string(&snap).unwrap();
    assert!(!serialized.contains("INITIAL_DISPATCH_BODY_LINE1"));
    assert!(!serialized.contains("CONTINUATION_ONLY_BODY"));
    assert!(!serialized.contains("LONG_HEAD"));
}

#[test]
fn out_of_range_removed_members_skip_historical_name_lookup_and_stay_absent_from_members() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(dir.path()).unwrap();
    insert_team(&store, &sample_team("t-range-left")).unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-range-left", "lead", "统筹", "leader", 0, "claude"),
    )
    .unwrap();
    insert_member(
        &store,
        &sample_member_rec("t-range-left", "m1", "现任成员", "member", 1, "codex"),
    )
    .unwrap();

    {
        let conn = store.0.lock().unwrap();
        // 已離開成員 left-old 的任務、送達、派工、去重回看窗內的回報、已結束審批與共同等待全部落在 from=10_000 之前；
        // 現任成員 m1 的工作落在 [10_000, 20_000] 內。
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at, finished_at)
             VALUES
               ('tk-old', 't-range-left', 'T1', 'left-old', '早期任务', 'done', 1000, 2000, 2000),
               ('tk-cur', 't-range-left', 'T2', 'm1', '当前任务', 'running', 11000, 12000, NULL)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, confirmed_at, write_state)
             VALUES
               ('a-old', 't-range-left', 'tk-old', 'left-old', 'q-old', 'assign', 'd1', 1000, 1100, 1200, 'written'),
               ('a-cur', 't-range-left', 'tk-cur', 'm1', 'q-cur', 'assign', 'd2', 11000, 11100, 11200, 'written')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES
               ('t-range-left', 'dispatch', 'lead', 'tk-old', ?1, 1050),
               ('t-range-left', 'approval', 'left-old', 'tk-old', ?2, 1300),
               ('t-range-left', 'task_done', 'left-old', 'tk-old', ?3, 9800),
               ('t-range-left', 'system', 'left-old', NULL, ?4, 9900),
               ('t-range-left', 'dispatch', 'lead', 'tk-cur', ?5, 11050)",
            params![
                json!({"text": "早期派工", "assignments": [{"code": "T1", "sessionId": "left-old", "memberName": "老成员"}]}).to_string(),
                json!({"approvalId": "ap-old", "tool": "Bash", "summary": "旧审批", "resolved": true, "resolvedAt": 1400}).to_string(),
                json!({"taskCode": "T1", "summary": "回看窗内的旧完成回报"}).to_string(),
                json!({"text": "成员「老成员」已移出团队"}).to_string(),
                json!({"text": "当前派工", "assignments": [{"code": "T2", "sessionId": "m1", "memberName": "现任成员"}]}).to_string(),
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_waits (team_id, id, kind, question, detail, options_json, source_session_id, state, revision, created_at, updated_at, resolved_at)
             VALUES ('t-range-left', 'D-old', 'decision', '旧决定', '', '[]', 'left-old', 'resolved', 1, 1500, 1600, 1600)",
            [],
        )
        .unwrap();
    }

    // 1. 查詢 [10_000, 20_000]：範圍內無已離開成員，不應觸發 resolve_historical_members，members 也不含 left-old。
    let recent_input = {
        let conn = store.0.lock().unwrap();
        load_timeline_input(&conn, "t-range-left", "测试团队", 10_000, 20_000, 20_000, 0).unwrap()
    };
    assert!(
        recent_input.historical_members.is_empty(),
        "範圍外已離開成員不應觸發歷史名稱查詢：{:?}",
        recent_input.historical_members
    );
    let recent_snap = project(&recent_input, 10_000, 20_000, 20_000);
    assert!(recent_snap.members.iter().all(|m| !m.left));
    assert_eq!(recent_snap.members.len(), 2);

    // 2. 往前翻到 [900, 9_950]：left-old 在範圍內有活動，此時才解析出「老成员」。
    let earlier_input = {
        let conn = store.0.lock().unwrap();
        load_timeline_input(&conn, "t-range-left", "测试团队", 900, 9_950, 20_000, 0).unwrap()
    };
    assert_eq!(
        earlier_input
            .historical_members
            .get("left-old")
            .and_then(|h| h.name.as_deref()),
        Some("老成员")
    );
    let earlier_snap = project(&earlier_input, 900, 9_950, 20_000);
    assert!(earlier_snap
        .members
        .iter()
        .any(|m| m.session_id == "left-old" && m.name == "老成员" && m.left));
}

#[test]
fn member_view_exposes_latest_reply_from_cache_truncates_at_400_chars_and_bumps_revision() {
    use std::io::Write;

    let dir = tempfile::tempdir().unwrap();
    let state = Arc::new(AppState::for_test(dir.path()));
    struct Stop<'a>(&'a Manager, String);
    impl Drop for Stop<'_> {
        fn drop(&mut self) {
            MEMBER_STATUS.lock().unwrap().remove(&self.1);
            self.0.shutdown();
        }
    }

    let project_dir = dir.path().join("proj");
    std::fs::create_dir_all(&project_dir).unwrap();
    let project = state
        .store
        .add_project("测试项目", project_dir.to_str().unwrap())
        .unwrap();
    let mut team = sample_team("t-latest-reply");
    team.project_id = project.id.clone();
    insert_team(&state.store, &team).unwrap();

    let sid = Uuid::new_v4().to_string();
    let _stop = Stop(&state.sessions, sid.clone());
    let conversation = Uuid::new_v4().to_string();
    let created_at = now();
    let mut info = crate::teams::tests::session_info(&sid, None, created_at);
    info.project_id = project.id.clone();
    info.title = "前端主力".into();
    info.agent = "claude".into();
    info.status = "running".into();
    info.exit_code = None;
    info.directory = Some(project.path.clone());
    info.agent_session_id = Some(conversation.clone());
    state.store.save_session(&info).unwrap();

    insert_member(
        &state.store,
        &sample_member_rec(
            "t-latest-reply",
            "pending:lead",
            "统筹",
            "leader",
            0,
            "claude",
        ),
    )
    .unwrap();
    insert_member(
        &state.store,
        &sample_member_rec("t-latest-reply", &sid, "前端主力", "member", 1, "claude"),
    )
    .unwrap();

    // 1. 尚無任何回覆時：latestReply 為 null，且不帶舊名稱 progress。
    let summary_empty = build_summary(&state, team.clone()).unwrap();
    let empty_json = serde_json::to_value(&summary_empty).unwrap();
    for m in empty_json["members"].as_array().unwrap() {
        assert_eq!(m["latestReply"], Value::Null);
        assert!(m.get("progress").is_none());
    }
    let rev0 = summary_empty.revision;

    // 2. 寫入含換行與 Markdown 的回覆（<= 400 字）：輪詢後 revision 遞增，原樣帶出 text 與 at。
    let folder = state
        .sessions
        .native
        .projects_dir()
        .join(crate::native::encode_cwd(&project.path));
    std::fs::create_dir_all(&folder).unwrap();
    let transcript_path = folder.join(format!("{conversation}.jsonl"));
    let base_ms = (now() / 1_000 + 3) * 1_000;
    let stamp = |offset: u64| {
        jiff::Timestamp::from_millisecond((base_ms + offset) as i64)
            .unwrap()
            .to_string()
    };
    let short_md = "**阶段进度**\n- 已完成布局\n- `flutter test` 通过";
    {
        let mut f = std::fs::File::create(&transcript_path).unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "assistant",
                "uuid": Uuid::new_v4().to_string(),
                "timestamp": stamp(100),
                "message": {"role": "assistant", "content": [{"type": "text", "text": short_md}]}
            })
        )
        .unwrap();
    }

    poll_teams_with_returns(&state.sessions, &state.store, base_ms + 200);
    let summary_short = build_summary(&state, team.clone()).unwrap();
    assert!(
        summary_short.revision > rev0,
        "回覆更新時應推進團隊摘要 revision（{} -> {}）",
        rev0,
        summary_short.revision
    );
    let short_json = serde_json::to_value(&summary_short).unwrap();
    assert_eq!(short_json["members"][0]["latestReply"], Value::Null);
    assert_eq!(
        short_json["members"][1]["latestReply"],
        json!({
            "text": short_md,
            "at": base_ms + 100,
        })
    );
    let rev1 = summary_short.revision;

    // 3. 追加超過 400 字的回覆：截斷至前 400 個字元（保留換行與 Markdown，不加額外欄位），並再次推進 revision。
    let long_md = format!("## 总结\n- 第一条\n{}", "字".repeat(450));
    assert!(long_md.chars().count() > 400);
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(&transcript_path)
            .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "assistant",
                "uuid": Uuid::new_v4().to_string(),
                "timestamp": stamp(500),
                "message": {"role": "assistant", "content": [{"type": "text", "text": long_md}]}
            })
        )
        .unwrap();
    }

    poll_teams_with_returns(&state.sessions, &state.store, base_ms + 600);
    let summary_long = build_summary(&state, team).unwrap();
    assert!(summary_long.revision > rev1);
    let long_json = serde_json::to_value(&summary_long).unwrap();
    let reply_obj = long_json["members"][1]["latestReply"].as_object().unwrap();
    assert_eq!(reply_obj.len(), 2);
    assert_eq!(reply_obj["at"], json!(base_ms + 500));
    let clipped = reply_obj["text"].as_str().unwrap();
    assert_eq!(clipped.chars().count(), 400);
    assert!(clipped.starts_with("## 总结\n- 第一条\n字"));
    let expected_400: String = long_md.chars().take(400).collect();
    assert_eq!(clipped, expected_400);
}
