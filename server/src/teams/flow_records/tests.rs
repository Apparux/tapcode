//! 流程記錄（階段、計畫步驟、依賴）寫入的單元測試：解析、引用驗證與成環檢查。

use super::*;
use crate::teams::dashboard::{ipc_batch, ipc_requirement, ipc_task};
use crate::teams::tests::{
    sample_member, task as sample_task, team as sample_team, temp_store, TempStore,
};

/// 兩個團隊：t1 有統筹、成員、需求 R1（開放）與 R2（已完成）、任務 T01、T02；t2 有需求 R1、R2、R3 與任務 T09。
fn setup() -> (TempStore, TeamRecord, TeamMemberRecord, TeamMemberRecord) {
    let store = temp_store();
    let team = sample_team("t1");
    let other = sample_team("t2");
    insert_team(&store, &team).unwrap();
    insert_team(&store, &other).unwrap();
    let leader = sample_member("t1", "lead", "统筹", "leader", false, 0);
    let dev = sample_member("t1", "dev", "开发", "member", false, 1);
    let other_leader = sample_member("t2", "lead2", "统筹", "leader", false, 0);
    for member in [&leader, &dev, &other_leader] {
        insert_member(&store, member).unwrap();
    }
    for title in ["流程第二步", "旧需求"] {
        ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": title}),
        )
        .unwrap();
    }
    ipc_requirement(
        &store,
        &team,
        &leader,
        &json!({"action": "set", "id": "R2", "status": "done"}),
    )
    .unwrap();
    for title in ["别组一", "别组二", "别组三"] {
        ipc_requirement(
            &store,
            &other,
            &other_leader,
            &json!({"action": "add", "title": title}),
        )
        .unwrap();
    }
    for (code, id, req) in [("T01", "x1", Some("R1")), ("T02", "x2", Some("R1"))] {
        let mut item = sample_task("t1", id, "dev", "running");
        item.code = code.into();
        item.requirement_id = req.map(Into::into);
        insert_task(&store, &item).unwrap();
    }
    let mut foreign = sample_task("t2", "y9", "lead2", "running");
    foreign.code = "T09".into();
    insert_task(&store, &foreign).unwrap();
    (store, team, leader, dev)
}

fn depend(store: &Store, team: &TeamRecord, me: &TeamMemberRecord, req: Value) -> Result<Value> {
    ipc_depend(store, team, me, &req)
}

fn step(store: &Store, team: &TeamRecord, me: &TeamMemberRecord, req: Value) -> Result<Value> {
    ipc_step(store, team, me, &req)
}

fn err<T: std::fmt::Debug>(result: Result<T>) -> String {
    format!("{:#}", result.unwrap_err())
}

fn set_task_stage(store: &Store, code: &str, stage: Option<&str>, name: Option<&str>) {
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE team_tasks SET stage = ?1, stage_name = ?2 WHERE team_id = 't1' AND code = ?3",
            params![stage, name, code],
        )
        .unwrap();
}

#[test]
fn stage_accepts_english_and_chinese_and_points_unknown_names_to_stage_name() {
    for (raw, stage) in [
        ("plan", "plan"),
        ("方案", "plan"),
        ("Develop", "develop"),
        ("dev", "develop"),
        ("开发", "develop"),
        ("實作", "develop"),
        ("REVIEW", "review"),
        ("审查", "review"),
        ("整合验证", "verify"),
        ("测试", "verify"),
        ("deliver", "deliver"),
        ("合入", "deliver"),
        (" 其他 ", "other"),
        // 常見的繁體寫法。
        ("計劃", "plan"),
        ("實現", "develop"),
        ("發布", "deliver"),
    ] {
        assert_eq!(parse_stage(raw, Caller::Command).unwrap(), stage, "{raw}");
        assert_eq!(parse_stage(raw, Caller::Page).unwrap(), stage, "{raw}");
    }
    let message = parse_stage("调研", Caller::Command)
        .unwrap_err()
        .to_string();
    assert!(message.contains("未知的阶段「调研」"), "{message}");
    assert!(message.contains("--stage-name"), "{message}");
    // 回給頁面的照介面文字：不寫命令參數與英文代碼。
    assert_eq!(
        parse_stage("调研", Caller::Page).unwrap_err().to_string(),
        "无法识别阶段「调研」。可选择：方案、开发、审查、整合验证、交付、其他；其他名称可记为阶段原名"
    );
    // 存下來的值只認六個英文值，認不得的當成沒記。
    assert_eq!(stored_stage(Some("verify")), Some("verify"));
    assert_eq!(stored_stage(Some("开发")), None);
    assert_eq!(stored_stage(None), None);
}

#[test]
fn task_set_stage_clears_and_keeps_the_original_name() {
    let current = (Some("plan".to_string()), Some("调研".to_string()));
    // 兩個都沒給：不改。
    assert_eq!(task_set_stage(current.clone(), None, None).unwrap(), None);
    // 換階段又沒給原名：原名屬於舊的階段，一起清掉。
    assert_eq!(
        task_set_stage(current.clone(), Some("开发"), None).unwrap(),
        Some((Some("develop".into()), None))
    );
    // 同一個階段：原名不變。
    assert_eq!(
        task_set_stage(current.clone(), Some("plan"), None).unwrap(),
        Some((Some("plan".into()), Some("调研".into())))
    );
    // `--stage ""` 清除階段與原名；`--stage-name ""` 只清原名。
    assert_eq!(
        task_set_stage(current.clone(), Some(""), None).unwrap(),
        Some((None, None))
    );
    assert_eq!(
        task_set_stage(current, None, Some("")).unwrap(),
        Some((Some("plan".into()), None))
    );
    // 沒有階段時不能只記原名；原名有長度上限。
    assert!(task_set_stage((None, None), None, Some("调研"))
        .unwrap_err()
        .to_string()
        .contains("--stage-name 需要配合 --stage"));
    assert!(
        task_set_stage((None, None), Some("plan"), Some(&"长".repeat(41)))
            .unwrap_err()
            .to_string()
            .contains("最多 40 字")
    );
}

fn dep(id: &str, before: &str, after: &str, when: &str) -> DependencyRow {
    DependencyRow {
        id: id.into(),
        before_ref: before.into(),
        after_ref: after.into(),
        kind: "requires".into(),
        when_cond: when.into(),
        ..Default::default()
    }
}

#[test]
fn new_dependency_rejects_self_loops_cycles_and_conflicting_duplicates() {
    let deps = vec![
        dep("L1", "task:T1", "task:T2", "done"),
        dep("L2", "task:T2", "step:S1", "done"),
        DependencyRow {
            removed_at: Some(5),
            ..dep("L3", "step:S1", "requirement:R1", "done")
        },
    ];
    let graph = PlanGraph::build(&[], &[], &[], &deps, None);
    assert!(
        check_new_dependency(&graph, &deps, "task:T1", "task:t1", "done")
            .unwrap_err()
            .to_string()
            .contains("不能相同")
    );
    // 同一對、同一條件：回原編號；條件不同：拒絕並提示先移除。
    assert_eq!(
        check_new_dependency(&graph, &deps, "task:T1", "task:T2", "done").unwrap(),
        NewDependency::Existing(&deps[0])
    );
    let conflict = check_new_dependency(&graph, &deps, "task:T1", "task:T2", "merged")
        .unwrap_err()
        .to_string();
    assert!(conflict.contains("已有依赖 L1"), "{conflict}");
    assert!(
        conflict.contains("team depend remove --id L1"),
        "{conflict}"
    );
    // 加入後成環：列出環上的引用。
    let cycle = check_new_dependency(&graph, &deps, "step:S1", "task:T1", "done")
        .unwrap_err()
        .to_string();
    assert_eq!(
        cycle,
        "加入后会形成依赖环：step:S1 → task:T1 → task:T2 → step:S1"
    );
    // 已移除的依賴不算：L3 移除後，requirement:R1 → step:S1 不成環。
    assert_eq!(
        check_new_dependency(&graph, &deps, "requirement:R1", "task:T1", "passed").unwrap(),
        NewDependency::Insert
    );
    assert_eq!(
        check_new_dependency(&graph, &deps, "step:S1", "requirement:R1", "done").unwrap(),
        NewDependency::Insert
    );
}

#[test]
fn dependency_command_checks_references_inside_the_team_only() {
    let (store, team, leader, dev) = setup();
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "verify", "name": "安装测试"}),
    )
    .unwrap();

    // 不存在、別的團隊的編號、共同等待與 decided 一律拒絕。
    let add = |before: &str, after: &str| {
        depend(
            &store,
            &team,
            &leader,
            json!({"action": "add", "before": before, "after": after}),
        )
    };
    assert_eq!(err(add("T99", "T01")), "找不到任务 T99");
    assert_eq!(err(add("T01", "task:T09")), "找不到任务 T09");
    assert_eq!(err(add("R3", "T01")), "找不到需求 R3");
    assert_eq!(err(add("S7", "T01")), "找不到步骤 S7");
    assert_eq!(err(add("wait:D1", "T01")), "找不到共同等待 D1");
    assert!(err(add("X1", "T01")).contains("无法识别的引用「X1」"));
    assert!(err(depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "T01", "after": "T02", "when": "decided"}),
    ))
    .contains("共同等待"));
    assert!(err(add("T01", "t1")).contains("不能相同"));

    // 寫入：引用換成存下來的寫法，修訂號變大；重複的回原編號、不加修訂號。
    let before = revision();
    let reply = add("t1", "S1").unwrap();
    assert_eq!(reply["repeated"], false);
    assert_eq!(
        reply["dependency"],
        json!({"id": "L1", "before": "task:T01", "after": "step:S1", "when": "done", "removed": false})
    );
    assert!(revision() > before);
    let again = add("task:T01", "step:s1").unwrap();
    assert_eq!(again["repeated"], true);
    assert_eq!(again["dependency"]["id"], "L1");
    assert_eq!(
        add("requirement:R2", "T02").unwrap()["dependency"]["id"],
        "L2"
    );
    assert!(err(add("S1", "T01")).contains("依赖环"));

    // 移除後同一對可以反過來記；已移除的再移除回原編號。
    let removed = depend(
        &store,
        &team,
        &leader,
        json!({"action": "remove", "id": "l1"}),
    )
    .unwrap();
    assert_eq!(removed["dependency"]["removed"], true);
    assert_eq!(removed["repeated"], false);
    let twice = depend(
        &store,
        &team,
        &leader,
        json!({"action": "remove", "id": "L1"}),
    )
    .unwrap();
    assert_eq!(twice["repeated"], true);
    assert_eq!(add("S1", "T01").unwrap()["dependency"]["id"], "L3");
    let conn = store.0.lock().unwrap();
    let live = read_dependencies(&conn, "t1", false).unwrap();
    assert_eq!(
        live.iter().map(|d| d.id.as_str()).collect::<Vec<_>>(),
        ["L2", "L3"]
    );
    assert_eq!(read_dependencies(&conn, "t1", true).unwrap().len(), 3);
    assert!(read_dependencies(&conn, "t2", true).unwrap().is_empty());
    drop(conn);

    // 只有當值統筹能記。
    assert!(err(depend(
        &store,
        &team,
        &dev,
        json!({"action": "add", "before": "T02", "after": "T01"}),
    ))
    .contains("只有统筹可以记录依赖"));
}

#[test]
fn step_command_records_plans_and_skips_without_duplicates() {
    let (store, team, leader, dev) = setup();
    let add = |name: &str| {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "r1", "stage": "开发", "name": name}),
        )
    };
    let first = add("接口").unwrap();
    assert_eq!(first["repeated"], false);
    assert_eq!(
        first["step"],
        json!({"id": "S1", "requirementId": "R1", "stage": "develop", "name": "接口", "state": "planned", "taskCode": null})
    );
    assert_eq!(add("接口").unwrap()["repeated"], true);
    assert_eq!(add("界面").unwrap()["step"]["id"], "S2");
    assert!(err(add("")).contains("请指定步骤名称"));
    assert!(err(add(&"长".repeat(81))).contains("最多 80 字"));
    // 已結束的需求、不存在的需求不能記。
    assert!(err(step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R2", "stage": "plan", "name": "补记"}),
    ))
    .contains("需求 R2 已结束"));
    assert_eq!(
        err(step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "R3", "stage": "plan", "name": "补记"}),
        )),
        "找不到需求 R3"
    );

    // 不適用：同一需求、同一階段已有的回原編號。
    let skip = || {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "skip", "requirement": "R1", "stage": "verify"}),
        )
    };
    let skipped = skip().unwrap();
    assert_eq!(skipped["step"]["id"], "S3");
    assert_eq!(skipped["step"]["state"], "skipped");
    assert_eq!(skipped["step"]["name"], Value::Null);
    assert_eq!(skip().unwrap()["repeated"], true);

    // 接到任務：只認這個團隊、同一個需求的任務；`--task ""` 解除。
    let set = |req: Value| step(&store, &team, &leader, req);
    let linked = set(json!({"action": "set", "id": "s1", "task": "t1"})).unwrap();
    assert_eq!(linked["step"]["taskCode"], "T01");
    assert_eq!(
        err(set(json!({"action": "set", "id": "S1", "task": "T09"}))),
        "找不到任务 T09"
    );
    assert_eq!(
        set(json!({"action": "set", "id": "S1", "task": ""})).unwrap()["step"]["taskCode"],
        Value::Null
    );
    assert!(err(set(json!({"action": "set", "id": "S1"}))).contains("请至少指定"));
    assert!(
        err(set(json!({"action": "set", "id": "S1", "state": "paused"})))
            .contains("步骤状态只能是")
    );
    let cancelled =
        set(json!({"action": "set", "id": "S2", "state": "canceled", "stage": "review"})).unwrap();
    assert_eq!(cancelled["step"]["state"], "cancelled");
    assert_eq!(cancelled["step"]["stage"], "review");

    assert!(err(step(
        &store,
        &team,
        &dev,
        json!({"action": "add", "requirement": "R1", "stage": "plan", "name": "偷记"}),
    ))
    .contains("只有统筹可以记录计划步骤"));
}

#[test]
fn recorder_follows_the_leader_when_the_session_is_replaced() {
    let (store, team, leader, _) = setup();
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "verify", "name": "安装测试"}),
    )
    .unwrap();
    for (before, after) in [("T01", "T02"), ("T02", "S1")] {
        depend(
            &store,
            &team,
            &leader,
            json!({"action": "add", "before": before, "after": after}),
        )
        .unwrap();
    }
    depend(
        &store,
        &team,
        &leader,
        json!({"action": "remove", "id": "L2"}),
    )
    .unwrap();
    // 共同等待的 source_session_id 與 resolved_by 也跟著替換。
    super::super::flow_waits::ipc_wait(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "question": "支持哪些平台？",
            "options": ["全部", "仅桌面"],
        }),
    )
    .unwrap();
    super::super::flow_waits::ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "option": "o1"}),
    )
    .unwrap();
    // 別的團隊同一個會話 ID 的記錄不動。
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "INSERT INTO team_flow_steps (team_id, id, requirement_id, stage, name, state, created_by, created_at, updated_at)
             VALUES ('t2', 'S1', 'R1', 'plan', '别组', 'planned', ?1, 0, 0)",
            [&leader.session_id],
        )
        .unwrap();

    crate::teams::replace_member_session(&store, "t1", &leader.session_id, "lead-next").unwrap();

    let conn = store.0.lock().unwrap();
    let steps = read_steps(&conn, "t1").unwrap();
    assert_eq!(steps[0].created_by.as_deref(), Some("lead-next"));
    let deps = read_dependencies(&conn, "t1", true).unwrap();
    assert!(deps
        .iter()
        .all(|dep| dep.created_by.as_deref() == Some("lead-next")));
    let waits = super::super::flow_waits::read_waits(&conn, "t1").unwrap();
    assert_eq!(waits[0].source_session_id.as_deref(), Some("lead-next"));
    assert_eq!(waits[0].resolved_by.as_deref(), Some("lead-next"));
    let removed_by: Option<String> = conn
        .query_row(
            "SELECT removed_by FROM team_dependencies WHERE team_id = 't1' AND id = 'L2'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(removed_by.as_deref(), Some("lead-next"));
    let other = read_steps(&conn, "t2").unwrap();
    assert_eq!(
        other[0].created_by.as_deref(),
        Some(leader.session_id.as_str())
    );
}

#[test]
fn assign_plan_follows_the_step_and_the_previous_round() {
    let (store, team, leader, _) = setup();
    for (stage, name) in [("develop", "接口"), ("verify", "安装测试")] {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "R1", "stage": stage, "name": name}),
        )
        .unwrap();
    }
    step(
        &store,
        &team,
        &leader,
        json!({"action": "skip", "requirement": "R1", "stage": "deliver"}),
    )
    .unwrap();
    let conn = store.0.lock().unwrap();
    let resolve = |hints: PlanHints, requirement: Option<&str>, rework: Option<&str>| {
        let mut requirement = requirement.map(str::to_string);
        resolve_task_plan(
            &conn,
            "t1",
            &hints,
            &mut requirement,
            rework,
            None,
            Caller::Command,
        )
        .map(|plan| (plan, requirement))
    };
    let hints = |stage: Option<&str>, name: Option<&str>, step: Option<&str>| PlanHints {
        stage: stage.map(Into::into),
        stage_name: name.map(Into::into),
        step: step.map(Into::into),
        ..Default::default()
    };

    // 沒給任何階段與步驟：什麼都不寫。
    let (plan, _) = resolve(PlanHints::default(), None, None).unwrap();
    assert!(plan.is_empty());
    assert_eq!(plan.to_json(), Value::Null);

    // 帶步驟：沿用步驟的需求與階段。
    let (plan, requirement) = resolve(hints(None, None, Some("s2")), None, None).unwrap();
    assert_eq!(requirement.as_deref(), Some("R1"));
    assert_eq!(plan.stage, Some((Some("verify".into()), None)));
    assert_eq!(plan.step.as_deref(), Some("S2"));
    assert_eq!(
        plan_text(&plan.to_json()).unwrap(),
        "阶段 整合验证，步骤 S2"
    );
    // 與步驟不同的階段或需求：拒絕。
    assert!(format!(
        "{:#}",
        resolve(hints(Some("开发"), None, Some("S2")), None, None).unwrap_err()
    )
    .contains("步骤 S2 属于整合验证，与 --stage 开发 不同"));
    assert!(format!(
        "{:#}",
        resolve(hints(None, None, Some("S2")), Some("R2"), None).unwrap_err()
    )
    .contains("与任务的需求 R2 不同"));
    // 不適用、找不到的步驟：拒絕。
    assert!(format!(
        "{:#}",
        resolve(hints(None, None, Some("S3")), None, None).unwrap_err()
    )
    .contains("已标为不适用"));
    assert_eq!(
        format!(
            "{:#}",
            resolve(hints(None, None, Some("S9")), None, None).unwrap_err()
        ),
        "找不到步骤 S9"
    );
    // 認不得的階段：提示把原名寫在 --stage-name。
    assert!(format!(
        "{:#}",
        resolve(hints(Some("调研"), None, None), None, None).unwrap_err()
    )
    .contains("--stage-name"));
    let (plan, _) = resolve(hints(Some("方案"), Some("调研"), None), None, None).unwrap();
    assert_eq!(plan.stage, Some((Some("plan".into()), Some("调研".into()))));
    assert_eq!(plan_text(&plan.to_json()).unwrap(), "阶段 方案（调研）");
    drop(conn);

    // 返工沿用上一輪的階段與原名；自己給了就用自己的。
    set_task_stage(&store, "T01", Some("verify"), Some("安装"));
    let conn = store.0.lock().unwrap();
    let resolve = |hints: PlanHints, rework: Option<&str>| {
        let mut requirement = None;
        resolve_task_plan(
            &conn,
            "t1",
            &hints,
            &mut requirement,
            rework,
            None,
            Caller::Command,
        )
    };
    assert_eq!(
        resolve(PlanHints::default(), Some("t01")).unwrap().stage,
        Some((Some("verify".into()), Some("安装".into())))
    );
    assert_eq!(
        resolve(hints(Some("develop"), None, None), Some("T01"))
            .unwrap()
            .stage,
        Some((Some("develop".into()), None))
    );
    // 上一輪屬於需求 R1 但沒記階段：新返工任務必須補階段；無需求歸屬的舊任務返工則不強制。
    let err = resolve(PlanHints::default(), Some("T02")).unwrap_err();
    let flow_err = err
        .downcast_ref::<DispatchFlowError>()
        .expect("應回傳 DispatchFlowError");
    assert_eq!(flow_err.code, "stage_required");
    assert!(
        flow_err.message.contains("需求 R1 的新任务缺少阶段")
            && flow_err.message.contains("--rework-of T02"),
        "{}",
        flow_err.message
    );
    conn.execute(
        "INSERT INTO team_tasks (id, team_id, code, title, status, created_at, updated_at)
         VALUES ('id-unowned', 't1', 'T05', '无需求旧任务', 'done', 5, 5)",
        [],
    )
    .unwrap();
    assert!(resolve(PlanHints::default(), Some("T05"))
        .unwrap()
        .is_empty());
    drop(conn);

    // 步驟已接到沒取消的任務：另派新任務要拒絕（返工請用 --rework-of）；任務取消後可以再接。
    step(
        &store,
        &team,
        &leader,
        json!({"action": "set", "id": "S1", "task": "T02"}),
    )
    .unwrap();
    let conn = store.0.lock().unwrap();
    let mut requirement = None;
    let message = format!(
        "{:#}",
        resolve_task_plan(
            &conn,
            "t1",
            &hints(None, None, Some("S1")),
            &mut requirement,
            None,
            None,
            Caller::Command,
        )
        .unwrap_err()
    );
    assert!(message.contains("步骤 S1 已接到任务 T02"), "{message}");
    // 續派同一個任務時可以帶同一個步驟。
    let mut requirement = None;
    assert!(resolve_task_plan(
        &conn,
        "t1",
        &hints(None, None, Some("S1")),
        &mut requirement,
        None,
        Some("x2"),
        Caller::Command,
    )
    .is_ok());
    conn.execute(
        "UPDATE team_tasks SET status = 'cancelled' WHERE id = 'x2'",
        [],
    )
    .unwrap();
    let mut requirement = None;
    assert!(resolve_task_plan(
        &conn,
        "t1",
        &hints(None, None, Some("S1")),
        &mut requirement,
        None,
        None,
        Caller::Command,
    )
    .is_ok());
}

/// 加一個開放需求 R3 與兩個任務：T03 是 T01 的返工（R1），T04 屬於 R3。
fn add_scope_fixtures(store: &Store, team: &TeamRecord, leader: &TeamMemberRecord) {
    ipc_requirement(
        store,
        team,
        leader,
        &json!({"action": "add", "title": "别的需求"}),
    )
    .unwrap();
    for (code, id, req, rework) in [
        ("T03", "x3", Some("R1"), Some("T01")),
        ("T04", "x4", Some("R3"), None),
    ] {
        let mut item = sample_task("t1", id, "dev", "running");
        item.code = code.into();
        item.requirement_id = req.map(Into::into);
        item.rework_of = rework.map(Into::into);
        insert_task(store, &item).unwrap();
    }
}

#[test]
fn dependency_checks_see_linked_steps_rework_and_requirement_scope() {
    let (store, team, leader, _) = setup();
    add_scope_fixtures(&store, &team, &leader);
    for (stage, name) in [
        ("verify", "安装测试"),
        ("develop", "接口"),
        ("plan", "方案"),
    ] {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "R1", "stage": stage, "name": name}),
        )
        .unwrap();
    }
    for (id, task) in [("S1", "T01"), ("S2", "T02")] {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "set", "id": id, "task": task}),
        )
        .unwrap();
    }
    let add = |before: &str, after: &str| {
        depend(
            &store,
            &team,
            &leader,
            json!({"action": "add", "before": before, "after": after}),
        )
    };

    // 接到任務的步驟與那個任務是同一件工作：等自己。
    assert_eq!(
        err(add("T01", "S1")),
        "依赖的前后两端是同一件工作：step:S1（接到 task:T01）"
    );
    assert_eq!(
        err(add("S1", "T01")),
        "依赖的前后两端是同一件工作：step:S1（接到 task:T01）"
    );
    // 經接到任務的步驟互相等待。
    assert_eq!(add("T02", "T01").unwrap()["dependency"]["id"], "L1");
    assert_eq!(
        err(add("T01", "S2")),
        "加入后会形成依赖环：task:T01 → step:S2（接到 task:T02） → task:T01"
    );
    // 返工任務等原任務：原任務的工作範圍包含返工。
    assert_eq!(
        err(add("T01", "T03")),
        "加入后会形成依赖环：task:T01 → task:T03 → task:T01（task:T03 是 task:T01 的返工）"
    );
    // 任務、步驟等自己所屬的需求。
    assert_eq!(
        err(add("R1", "T02")),
        "加入后会形成依赖环：requirement:R1 → task:T02 → requirement:R1（task:T02 属于 requirement:R1）"
    );
    assert_eq!(
        err(add("R1", "S3")),
        "加入后会形成依赖环：requirement:R1 → step:S3 → requirement:R1（step:S3 属于 requirement:R1）"
    );
    // 反過來（需求等自己的任務、原任務等返工）與等別的需求都可以。
    assert_eq!(add("T02", "R1").unwrap()["dependency"]["id"], "L2");
    assert_eq!(add("T03", "T01").unwrap()["repeated"], false);
    assert_eq!(add("R3", "T02").unwrap()["dependency"]["id"], "L4");
    // 經需求隱含的環：T02 等 R3，T04 屬於 R3，T04 再等 T02 就互相等待。
    assert_eq!(
        err(add("T02", "T04")),
        "加入后会形成依赖环：task:T02 → task:T04 → requirement:R3 → task:T02（task:T04 属于 requirement:R3）"
    );
}

#[test]
fn linking_a_step_to_a_task_rejects_cycles_it_would_create() {
    let (store, team, leader, _) = setup();
    add_scope_fixtures(&store, &team, &leader);
    for (stage, name) in [("review", "复审"), ("verify", "回归")] {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "R1", "stage": stage, "name": name}),
        )
        .unwrap();
    }
    // S1 等 T02、S2 等 T01（都還沒接任務）。
    for (before, after) in [("T02", "S1"), ("T01", "S2")] {
        depend(
            &store,
            &team,
            &leader,
            json!({"action": "add", "before": before, "after": after}),
        )
        .unwrap();
    }
    let set = |id: &str, task: &str| {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "set", "id": id, "task": task}),
        )
    };
    // `team step set --task`：S1 接到它在等的 T02，就是等自己。
    assert_eq!(
        err(set("S1", "T02")),
        "步骤 S1 接到任务 T02 后会形成依赖环：task:T02 → step:S1（step:S1 与 task:T02 会是同一件工作）"
    );
    // S2 等 T01，接到 T01 的返工 T03：T01 的工作範圍包含 T03。
    assert_eq!(
        err(set("S2", "T03")),
        "步骤 S2 接到任务 T03 后会形成依赖环：task:T03 → task:T01 → step:S2（task:T03 是 task:T01 的返工；step:S2 与 task:T03 会是同一件工作）"
    );
    // 沒有路徑的可以接；接過的再接同一個不再檢查。
    assert!(err(set("S1", "T04")).contains("任务 T04 属于需求 R3"));
    assert_eq!(set("S2", "T02").unwrap()["step"]["taskCode"], "T02");
    assert_eq!(set("S2", "T02").unwrap()["step"]["taskCode"], "T02");

    // `team assign --step`：新的返工任務接上在等原任務的步驟，同樣拒絕。
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "plan", "name": "方案"}),
    )
    .unwrap();
    depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "T01", "after": "S3"}),
    )
    .unwrap();
    let conn = store.0.lock().unwrap();
    let hints = PlanHints {
        step: Some("S3".into()),
        ..Default::default()
    };
    let resolve = |rework: Option<&str>| {
        let mut requirement = None;
        resolve_task_plan(
            &conn,
            "t1",
            &hints,
            &mut requirement,
            rework,
            None,
            Caller::Command,
        )
    };
    assert_eq!(
        format!("{:#}", resolve(Some("T01")).unwrap_err()),
        "步骤 S3 接到新任务后会形成依赖环：新任务 → task:T01 → step:S3（新任务是 task:T01 的返工；step:S3 与新任务会是同一件工作）"
    );
    // 頁面派工：同一個環照介面文字寫。
    let mut requirement = None;
    let page = format!(
        "{:#}",
        resolve_task_plan(
            &conn,
            "t1",
            &hints,
            &mut requirement,
            Some("T01"),
            None,
            Caller::Page,
        )
        .unwrap_err()
    );
    assert_eq!(
        page,
        "步骤 S3 关联到新任务后将形成依赖环：新任务 → 任务 T01 → 步骤 S3（新任务是任务 T01 的返工；步骤 S3 与新任务将视为同一项工作）"
    );
    assert_page_text(&page);
    // 不是返工的新任務接上 S3 沒有路徑，可以。
    assert_eq!(resolve(None).unwrap().step.as_deref(), Some("S3"));
}

#[test]
fn plan_messages_for_the_page_leave_out_command_options() {
    let (store, team, leader, _) = setup();
    for (stage, name) in [("verify", "安装测试"), ("develop", "接口")] {
        step(
            &store,
            &team,
            &leader,
            json!({"action": "add", "requirement": "R1", "stage": stage, "name": name}),
        )
        .unwrap();
    }
    step(
        &store,
        &team,
        &leader,
        json!({"action": "set", "id": "S2", "task": "T02"}),
    )
    .unwrap();
    let conn = store.0.lock().unwrap();
    let resolve = |stage: Option<&str>,
                   name: Option<&str>,
                   step: Option<&str>,
                   rework: Option<&str>,
                   caller: Caller| {
        let hints = PlanHints {
            stage: stage.map(Into::into),
            stage_name: name.map(Into::into),
            step: step.map(Into::into),
            ..Default::default()
        };
        let mut requirement = None;
        format!(
            "{:#}",
            resolve_task_plan(&conn, "t1", &hints, &mut requirement, rework, None, caller)
                .unwrap_err()
        )
    };
    // 只給原名。
    assert_eq!(
        resolve(None, Some("调研"), None, None, Caller::Command),
        "任务还没有阶段：--stage-name 需要配合 --stage"
    );
    assert_eq!(
        resolve(None, Some("调研"), None, None, Caller::Page),
        "任务尚未设置阶段，填写阶段原名时须同时选择阶段"
    );
    // 階段與步驟不同。
    assert_eq!(
        resolve(Some("开发"), None, Some("S1"), None, Caller::Page),
        "步骤 S1 属于整合验证，与所选阶段开发不同"
    );
    // 步驟已接到 T02：已經帶了返工來源 T02 時提示拿掉步驟；返工別的任務時提示改接。
    assert_eq!(
        resolve(None, None, Some("S2"), Some("T02"), Caller::Command),
        "步骤 S2 已接到任务 T02；返工任务不用再带 --step，去掉即可（步骤的状态会照 T02 与它的返工算）"
    );
    assert_eq!(
        resolve(None, None, Some("S2"), Some("T01"), Caller::Command),
        "步骤 S2 已接到任务 T02；要改接请用 team step set --id S2 --task"
    );
    assert_eq!(
        resolve(None, None, Some("S2"), None, Caller::Command),
        "步骤 S2 已接到任务 T02；返工请用 --rework-of T02，改接请用 team step set --id S2 --task"
    );
    assert_eq!(
        resolve(None, None, Some("S2"), Some("T02"), Caller::Page),
        "步骤 S2 已关联任务 T02。返工任务无需选择步骤，步骤状态按任务 T02 及其返工计算"
    );
    assert_eq!(
        resolve(None, None, Some("S2"), None, Caller::Page),
        "步骤 S2 已关联任务 T02，不能再关联新任务"
    );
    // 認不得的階段：命令提 --stage-name，頁面照介面文字。
    assert!(resolve(Some("调研"), None, None, None, Caller::Command).contains("--stage-name"));
    let page = resolve(Some("调研"), None, None, None, Caller::Page);
    assert!(page.starts_with("无法识别阶段「调研」"), "{page}");
    for message in [
        page,
        resolve(None, Some("调研"), None, None, Caller::Page),
        resolve(Some("开发"), None, Some("S1"), None, Caller::Page),
        resolve(None, None, Some("S2"), Some("T02"), Caller::Page),
        resolve(None, None, Some("S2"), None, Caller::Page),
    ] {
        assert_page_text(&message);
    }
}

/// 頁面收到的訊息照介面文字：不帶命令參數、英文代碼、內部引用與口語。
fn assert_page_text(message: &str) {
    for bad in [
        "--",
        "task:",
        "step:",
        "requirement:",
        "（plan）",
        "（verify）",
        "叫法",
        "还没有",
        "不用再",
        "照 ",
        "选的",
        "原名写",
        "新任务 是",
        "与 新任务",
    ] {
        assert!(!message.contains(bad), "「{bad}」：{message}");
    }
}

#[test]
fn reassigning_tasks_and_batches_rejects_cycles_it_would_create() {
    let (store, team, leader, _) = setup();
    ipc_requirement(
        &store,
        &team,
        &leader,
        &json!({"action": "add", "title": "别的需求"}),
    )
    .unwrap();
    // T05～T09 在 R1；T10、T11 沒有需求，T10 在批次 B1（沒有需求）。
    for (code, req, batch) in [
        ("T05", Some("R1"), None),
        ("T06", Some("R1"), None),
        ("T07", Some("R1"), None),
        ("T08", Some("R1"), None),
        ("T09", Some("R1"), None),
        ("T10", None, Some("B1")),
        ("T11", None, None),
    ] {
        let mut item = sample_task("t1", &format!("x-{code}"), "dev", "running");
        item.code = code.into();
        item.requirement_id = req.map(Into::into);
        item.batch_id = batch.map(Into::into);
        insert_task(&store, &item).unwrap();
    }
    for (title, req) in [("无需求批次", None), ("别的需求批次", Some("R3"))] {
        let mut body = json!({"action": "open", "title": title});
        if let Some(req) = req {
            body["requirement"] = json!(req);
        }
        ipc_batch(&store, &team, &leader, &body).unwrap();
    }
    for (before, after) in [
        ("T05", "T06"),
        ("T07", "T08"),
        ("T08", "T09"),
        ("R3", "T01"),
        ("R3", "T10"),
        ("R3", "T11"),
    ] {
        depend(
            &store,
            &team,
            &leader,
            json!({"action": "add", "before": before, "after": after}),
        )
        .unwrap();
    }
    let task_set = |body: Value| {
        let mut body = body;
        body["action"] = json!("set");
        ipc_task(&store, &team, &leader, &body)
    };
    // 先記 T05 → T06，再把 T06 改成 T05 的返工：T06 等自己的原任務。
    assert_eq!(
        err(task_set(json!({"task": "T06", "reworkOf": "T05"}))),
        "改动任务 T06 的归属后会形成依赖环：task:T06 → task:T05 → task:T06（task:T06 是 task:T05 的返工）"
    );
    // T07 → T08 → T09，再把 T09 改成 T07 的返工：多段的環。
    assert_eq!(
        err(task_set(json!({"task": "T09", "reworkOf": "T07"}))),
        "改动任务 T09 的归属后会形成依赖环：task:T09 → task:T07 → task:T08 → task:T09（task:T09 是 task:T07 的返工）"
    );
    // R3 → T01，再把 T01 改到 R3：任務等自己所屬的需求。
    assert_eq!(
        err(task_set(json!({"task": "T01", "requirement": "R3"}))),
        "改动任务 T01 的归属后会形成依赖环：task:T01 → requirement:R3 → task:T01（task:T01 属于 requirement:R3）"
    );
    // 沒有需求的 T11 改到 R3 的批次 B2：照批次的需求歸屬。
    assert_eq!(
        err(task_set(json!({"task": "T11", "batch": "B2"}))),
        "改动任务 T11 的归属后会形成依赖环：task:T11 → requirement:R3 → task:T11（task:T11 属于 requirement:R3）"
    );
    // 批次 B1 改到 R3：沒有自己需求的 T10 跟著歸到 R3。
    assert_eq!(
        err(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B1", "requirement": "R3"}),
        )),
        "改动批次 B1 的需求后会形成依赖环：task:T10 → requirement:R3 → task:T10（task:T10 属于 requirement:R3）"
    );
    // 被拒的都沒寫入。
    let conn = store.0.lock().unwrap();
    let row = |code: &str| -> (Option<String>, Option<String>, Option<String>) {
        conn.query_row(
            "SELECT requirement_id, batch_id, rework_of FROM team_tasks WHERE team_id = 't1' AND code = ?1",
            params![code],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap()
    };
    assert_eq!(row("T06").2, None);
    assert_eq!(row("T09").2, None);
    assert_eq!(row("T01").0.as_deref(), Some("R1"));
    assert_eq!(row("T11").1, None);
    let batch_req: Option<String> = conn
        .query_row(
            "SELECT requirement_id FROM team_batches WHERE team_id = 't1' AND id = 'B1'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(batch_req, None);
    drop(conn);

    // 不成環的照常改：反方向的返工（T05 改成 T06 的返工：原任務 T06 等返工）、改到別的需求、只改階段。
    assert_eq!(
        task_set(json!({"task": "T05", "reworkOf": "T06"})).unwrap()["task"]["reworkOf"],
        "T06"
    );
    assert_eq!(
        task_set(json!({"task": "T02", "requirement": "R3"})).unwrap()["task"]["requirementId"],
        "R3"
    );
    assert_eq!(
        task_set(json!({"task": "T01", "stage": "开发"})).unwrap()["task"]["stage"],
        "develop"
    );
    // 頁面的續派走同一個檢查，訊息照介面文字。
    let conn = store.0.lock().unwrap();
    let page = format!(
        "{:#}",
        check_task_reassign(&conn, "t1", "x1", Some("R3"), None, None, Caller::Page).unwrap_err()
    );
    assert_eq!(
        page,
        "更改任务 T01 的归属后将形成依赖环：任务 T01 → 需求 R3 → 任务 T01（任务 T01 属于需求 R3）"
    );
    assert_page_text(&page);
}

#[test]
fn cycle_check_is_linear_in_the_number_of_dependencies() {
    // 5,000 筆鏈狀依賴（自 T1 起依序串接 5,001 個任務）：成環的要走完整條鏈，不成環的也要走完才知道。
    // 舊的寫法每走一步都掃全部的邊，debug 建置約 4.4 秒；先建鄰接表後是毫秒級，這裡給 1 秒的寬鬆上限。
    let deps: Vec<DependencyRow> = (1..=5000)
        .map(|i| {
            dep(
                &format!("L{i}"),
                &format!("task:T{i}"),
                &format!("task:T{}", i + 1),
                "done",
            )
        })
        .collect();
    let started = std::time::Instant::now();
    let graph = PlanGraph::build(&[], &[], &[], &deps, None);
    let cycle = check_new_dependency(&graph, &deps, "task:T5001", "task:T1", "done")
        .unwrap_err()
        .to_string();
    assert!(cycle.starts_with("加入后会形成依赖环：task:T5001 → task:T1 → task:T2"));
    let graph = PlanGraph::build(&[], &[], &[], &deps, None);
    assert_eq!(
        check_new_dependency(&graph, &deps, "task:T0", "task:T1", "done").unwrap(),
        NewDependency::Insert
    );
    let spent = started.elapsed();
    assert!(spent < std::time::Duration::from_secs(1), "{spent:?}");
}

#[test]
fn wait_commands_and_wait_dependencies_validate_permissions_idempotency_and_rules() {
    use super::super::flow_waits::{ipc_wait, read_waits};

    let (store, team, leader, dev) = setup();
    ipc_requirement(
        &store,
        &team,
        &leader,
        &json!({"action": "add", "title": "第二个开放需求"}),
    )
    .unwrap();
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "develop", "name": "核心实现"}),
    )
    .unwrap();
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R3", "stage": "verify", "name": "回归验证"}),
    )
    .unwrap();

    // 一般成員不能操作共同等待。
    assert!(err(ipc_wait(
        &store,
        &team,
        &dev,
        &json!({"action": "open", "question": "问题", "options": ["A", "B"]}),
    ))
    .contains("只有统筹"));

    // 參數校驗：選項數、重複選項、換行、目標不存在。
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "question": "只有一个选项", "options": ["A"]}),
    ))
    .contains("至少需要 2 个选项"));
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "question": "重复", "options": ["A", "A"]}),
    ))
    .contains("不能重复"));
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "question": "第一行\n第二行", "options": ["A", "B"]}),
    ))
    .contains("不能包含换行"));
    assert_eq!(
        err(ipc_wait(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "question": "跨团队目标", "options": ["A", "B"], "targets": ["T09"]}),
        )),
        "找不到任务 T09"
    );

    // 開啟 D1（帶去重的跨需求目標）與 D2。
    let rev_before = revision();
    let d1 = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "question": "支持哪些 Windows 版本？",
            "detail": "影响打包与测试环境",
            "options": ["Windows 10 和 11", "仅 Windows 11"],
            "targets": ["S1", "step:s1", "S2"],
        }),
    )
    .unwrap();
    assert!(revision() > rev_before);
    assert_eq!(d1["wait"]["waitId"], "D1");
    assert_eq!(d1["wait"]["state"], "open");
    assert_eq!(d1["wait"]["revision"], 1);
    assert_eq!(d1["wait"]["targets"], json!(["step:S1", "step:S2"]));
    assert_eq!(d1["wait"]["options"][0]["id"], "o1");
    assert_eq!(d1["wait"]["options"][1]["id"], "o2");

    // 目標不能指向另一個共同等待。
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "question": "指向等待", "options": ["A", "B"], "targets": ["wait:D1"]}),
    ))
    .contains("不能是共同等待"));

    // 依賴規則：wait:D1 作前置預設 decided；非 decided 拒絕；wait: 作後續拒絕；非 wait: 用 decided 拒絕。
    let l1 = depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "D1", "after": "S1"}),
    )
    .unwrap();
    assert_eq!(l1["dependency"]["before"], "wait:D1");
    assert_eq!(l1["dependency"]["after"], "step:S1");
    assert_eq!(l1["dependency"]["when"], "decided");

    assert!(err(depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "wait:D1", "after": "S2", "when": "done"}),
    ))
    .contains("只能是 decided"));
    assert!(err(depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "S1", "after": "wait:D1"}),
    ))
    .contains("不能作为依赖的后续"));
    assert!(err(depend(
        &store,
        &team,
        &leader,
        json!({"action": "add", "before": "S1", "after": "S2", "when": "decided"}),
    ))
    .contains("只用于共同等待"));

    // 統籌口頭確認後用 resolve 補記；同選項冪等，不同選項或取消都拒絕。
    let r1 = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "wait:d1", "option": "O1"}),
    )
    .unwrap();
    assert_eq!(r1["repeated"], false);
    assert_eq!(r1["wait"]["state"], "resolved");
    assert_eq!(r1["wait"]["revision"], 2);
    assert_eq!(
        r1["wait"]["resolution"],
        json!({"optionId": "o1", "label": "Windows 10 和 11", "via": "command"})
    );
    let r1_again = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "option": "o1"}),
    )
    .unwrap();
    assert_eq!(r1_again["repeated"], true);
    assert_eq!(r1_again["wait"]["revision"], 2);
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "option": "o2"}),
    ))
    .contains("不能改为"));
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D1"}),
    ))
    .contains("已处理，不能取消"));

    // 開啟 D2 後取消：重複取消冪等，取消後不能再 resolve。
    let d2 = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "question": "第二个问题", "options": ["是", "否"]}),
    )
    .unwrap();
    assert_eq!(d2["wait"]["waitId"], "D2");
    let c2 = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D2"}),
    )
    .unwrap();
    assert_eq!(c2["repeated"], false);
    assert_eq!(c2["wait"]["state"], "cancelled");
    assert_eq!(c2["wait"]["revision"], 2);
    let c2_again = ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D2"}),
    )
    .unwrap();
    assert_eq!(c2_again["repeated"], true);
    assert!(err(ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D2", "option": "o1"}),
    ))
    .contains("已取消，不能处理"));

    // 確認讀出的資料完整。
    let rows = read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].id, "D1");
    assert_eq!(rows[1].id, "D2");
}

#[test]
fn wait_commands_reject_off_duty_leader_and_allow_acting_leader() {
    use super::super::flow_waits::ipc_wait;

    let (store, team, leader, _dev) = setup();
    let deputy = sample_member("t1", "deputy", "代理统筹", "acting_leader", false, 2);
    insert_member(&store, &deputy).unwrap();
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at,started_at)
             VALUES('term-1','t1','lead','deputy','active','deputy',1,'start-1',1,2)",
            [],
        )
        .unwrap();

    // 代理統籌當值時可以開／處理共同等待，休假中的原統籌一律被拒。
    let opened = ipc_wait(
        &store,
        &team,
        &deputy,
        &json!({"action": "open", "question": "交接期间的决策", "options": ["A", "B"]}),
    )
    .unwrap();
    assert_eq!(opened["wait"]["waitId"], "D1");

    for payload in [
        json!({"action": "open", "question": "原统筹尝试", "options": ["A", "B"]}),
        json!({"action": "cancel", "id": "D1"}),
        json!({"action": "resolve", "id": "D1", "option": "o1"}),
    ] {
        assert!(
            err(ipc_wait(&store, &team, &leader, &payload)).contains("只有统筹"),
            "{payload}"
        );
    }

    let resolved = ipc_wait(
        &store,
        &team,
        &deputy,
        &json!({"action": "resolve", "id": "D1", "option": "o2"}),
    )
    .unwrap();
    assert_eq!(resolved["wait"]["state"], "resolved");
}

#[test]
fn legacy_database_reopen_creates_shared_wait_tables() {
    let dir = tempfile::tempdir().unwrap();
    {
        let store = Store::open(dir.path()).unwrap();
        let conn = store.0.lock().unwrap();
        conn.execute_batch(
            "DROP TABLE team_wait_requests;
             DROP TABLE team_wait_targets;
             DROP TABLE team_waits;",
        )
        .unwrap();
    }
    let reopened = Store::open(dir.path()).unwrap();
    let conn = reopened.0.lock().unwrap();
    for table in ["team_waits", "team_wait_targets", "team_wait_requests"] {
        let count: i64 = conn
            .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(count, 0, "{table}");
    }
}

#[test]
fn review_of_validates_target_inherits_on_rework_and_updates_via_task_set() {
    let (store, team, leader, _dev) = setup();

    let resolve = |hints: PlanHints,
                   req_id: Option<&str>,
                   rework: Option<&str>,
                   existing: Option<&str>,
                   caller: Caller| {
        let conn = store.0.lock().unwrap();
        let mut req_out = req_id.map(str::to_string);
        resolve_task_plan(&conn, "t1", &hints, &mut req_out, rework, existing, caller)
            .map(|plan| (plan, req_out))
    };

    // 指定 review_of：自動設 stage=review、沿用被審任務需求、正規化編號。
    let (plan, req_out) = resolve(
        PlanHints {
            review_of: Some("task:t1".into()),
            ..Default::default()
        },
        None,
        None,
        None,
        Caller::Command,
    )
    .unwrap();
    assert_eq!(plan.stage, Some((Some("review".into()), None)));
    assert_eq!(plan.review_of, Some(Some("T01".into())));
    assert_eq!(req_out.as_deref(), Some("R1"));
    assert_eq!(
        plan_text(&plan.to_json()).as_deref(),
        Some("阶段 审查，审查 T01")
    );

    // 跨團隊、不存在、審自己、顯式指定非審查階段皆拒絕（並檢查頁面文案不含命令參數）。
    assert_eq!(
        err(resolve(
            PlanHints {
                review_of: Some("T09".into()),
                ..Default::default()
            },
            None,
            None,
            None,
            Caller::Command,
        )),
        "找不到被审任务 T09"
    );
    let page_missing = err(resolve(
        PlanHints {
            review_of: Some("T99".into()),
            ..Default::default()
        },
        None,
        None,
        None,
        Caller::Page,
    ));
    assert_eq!(page_missing, "找不到要审查的任务 T99");
    assert_eq!(
        err(resolve(
            PlanHints {
                review_of: Some("T01".into()),
                ..Default::default()
            },
            None,
            None,
            Some("x1"),
            Caller::Command,
        )),
        "任务 T01 不能审查自己"
    );
    assert!(err(resolve(
        PlanHints {
            stage: Some("develop".into()),
            review_of: Some("T01".into()),
            ..Default::default()
        },
        None,
        None,
        None,
        Caller::Command,
    ))
    .contains("--review-of"));
    let page_stage = err(resolve(
        PlanHints {
            stage: Some("开发".into()),
            review_of: Some("T01".into()),
            ..Default::default()
        },
        None,
        None,
        None,
        Caller::Page,
    ));
    assert_eq!(page_stage, "指定了审查对象的任务阶段只能为审查");

    // 寫入 T02 的 review_of = T01，再驗返工沿用與續派保留。
    {
        let conn = store.0.lock().unwrap();
        apply_task_plan(&conn, "t1", "x2", "T02", &plan, 10).unwrap();
    }
    let (rework_plan, _) = resolve(
        PlanHints::default(),
        None,
        Some("T02"),
        None,
        Caller::Command,
    )
    .unwrap();
    assert_eq!(rework_plan.stage, Some((Some("review".into()), None)));
    assert_eq!(rework_plan.review_of, Some(Some("T01".into())));

    // 續派沒帶 --review-of 時不動原值，但嘗試改成開發階段會被擋。
    let (cont_plan, _) = resolve(
        PlanHints::default(),
        None,
        None,
        Some("x2"),
        Caller::Command,
    )
    .unwrap();
    assert!(cont_plan.is_empty());
    assert!(err(resolve(
        PlanHints {
            stage: Some("develop".into()),
            ..Default::default()
        },
        None,
        None,
        Some("x2"),
        Caller::Command,
    ))
    .contains("审查"));

    // team task set 補登與清除 review_of，並拒絕審自己。
    let set = |body: Value| ipc_task(&store, &team, &leader, &body);
    assert_eq!(
        err(set(
            json!({"action": "set", "task": "T01", "reviewOf": "T01"})
        )),
        "任务 T01 不能审查自己"
    );
    let cleared = set(json!({"action": "set", "task": "T02", "reviewOf": ""})).unwrap();
    assert_eq!(cleared["task"]["reviewOf"], Value::Null);
    let restored = set(json!({"action": "set", "task": "T02", "reviewOf": "t1"})).unwrap();
    assert_eq!(restored["task"]["reviewOf"], "T01");
    assert_eq!(restored["task"]["stage"], "review");
}

#[test]
fn waiting_on_parses_all_five_values_and_rejects_unknown() {
    for raw in ["user", "USER", "leader", "member", "external", "resource"] {
        let parsed = parse_waiting_on(raw, Caller::Command).unwrap();
        assert_eq!(stored_waiting_on(parsed), Some(parsed));
    }
    assert!(parse_waiting_on("other", Caller::Command)
        .unwrap_err()
        .to_string()
        .contains("user（用户）"));
    let page = parse_waiting_on("other", Caller::Page)
        .unwrap_err()
        .to_string();
    assert!(page.contains("无法识别等待对象") && !page.contains("--"));
    assert_eq!(stored_waiting_on("unknown"), None);
}

#[test]
fn next_hint_after_dependencies_and_inheritance_precedence() {
    let (store, team, leader, _) = setup();
    // 準備 R1 的步驟 S1（verify），並把 T01 標成 done（在 R1），T03 在 R2 且 done，T02 在 R1 但仍 pending。
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "verify", "name": "回归验证"}),
    )
    .unwrap();
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_batches (team_id, id, requirement_id, title, status, started_at, updated_at)
             VALUES ('t1', 'B1', 'R1', '第一批', 'running', 1, 1)",
            [],
        )
        .unwrap();
        conn.execute(
            "UPDATE team_tasks SET status = 'done', finished_at = 50, stage = 'develop', stage_name = '初版' WHERE team_id = 't1' AND id = 'x1'",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, title, status, created_at, updated_at, finished_at, requirement_id)
             VALUES ('x3', 't1', 'T03', '跨需求已完成', 'done', 1, 60, 60, 'R2')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, title, status, created_at, updated_at, requirement_id)
             VALUES ('x4', 't1', 'T04', '新任务落盘目标', 'pending', 1, 1, 'R1')",
            [],
        )
        .unwrap();
    }

    // 1. next_hint 校驗：>80 字、換行拒絕；team task set 空字串可清除。
    assert!(parse_next_hint(Some(&"字".repeat(81)), false)
        .unwrap_err()
        .to_string()
        .contains("最多 80 字"));
    assert!(parse_next_hint(Some("第一行\n第二行"), false)
        .unwrap_err()
        .to_string()
        .contains("不能包含换行"));

    // 2. 階段繼承優先序：明示 --stage > --step > --review-of > --rework-of。
    {
        let conn = store.0.lock().unwrap();
        // rework-of 繼承 T01 的 develop + 原名「初版」。
        let mut req_id = None;
        let p_rework = resolve_task_plan(
            &conn,
            "t1",
            &PlanHints::default(),
            &mut req_id,
            Some("T01"),
            None,
            Caller::Command,
        )
        .unwrap();
        assert_eq!(
            p_rework.stage,
            Some((Some("develop".into()), Some("初版".into())))
        );

        // 同時帶 rework-of 與明示 --stage deliver：明示優先。
        let mut req_id = None;
        let p_explicit = resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                stage: Some("交付".into()),
                ..Default::default()
            },
            &mut req_id,
            Some("T01"),
            None,
            Caller::Command,
        )
        .unwrap();
        assert_eq!(p_explicit.stage, Some((Some("deliver".into()), None)));

        // --after 校驗：未歸屬需求、跨需求（T03 在 R2）、未完成（T02 在 R1 但 pending）皆拒絕；同需求已 done（T01，且新任務只經 batch B1 繼承 R1）通過！
        let mut no_req = None;
        assert!(resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                after: vec!["T01".into()],
                ..Default::default()
            },
            &mut no_req,
            None,
            None,
            Caller::Command,
        )
        .unwrap_err()
        .to_string()
        .contains("--after"));

        let mut r1 = Some("R1".into());
        assert!(resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                after: vec!["T03".into()],
                ..Default::default()
            },
            &mut r1,
            None,
            None,
            Caller::Command,
        )
        .unwrap_err()
        .to_string()
        .contains("不属于需求 R1"));

        let mut r1 = Some("R1".into());
        assert!(resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                after: vec!["T02".into()],
                ..Default::default()
            },
            &mut r1,
            None,
            None,
            Caller::Command,
        )
        .unwrap_err()
        .to_string()
        .contains("尚未完成"));

        let mut via_batch = None;
        let mut ok_plan = resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                stage: Some("develop".into()),
                next: Some("审查：核对接口".into()),
                after: vec!["t1".into(), "task:T01".into()],
                batch_id: Some("B1".into()),
                ..Default::default()
            },
            &mut via_batch,
            None,
            None,
            Caller::Command,
        )
        .unwrap();
        assert_eq!(ok_plan.after, vec!["T01"]);
        assert_eq!(ok_plan.next_hint, Some(Some("审查：核对接口".into())));
        ok_plan.assigned_model = Some("GPT-5.4".into());
        ok_plan.actor = Some("s-lead".into());
        // 連續套用兩次驗證依賴冪等不重複新增。
        apply_task_plan(&conn, "t1", "x4", "T04", &ok_plan, 100).unwrap();
        apply_task_plan(&conn, "t1", "x4", "T04", &ok_plan, 100).unwrap();
        let deps = read_dependencies(&conn, "t1", false).unwrap();
        assert_eq!(deps.len(), 1);
        assert_eq!(deps[0].before_ref, "task:T01");
        assert_eq!(deps[0].after_ref, "task:T04");
        assert_eq!(deps[0].when_cond, "done");
        let (stored_next, stored_model): (Option<String>, Option<String>) = conn
            .query_row(
                "SELECT next_hint, assigned_model FROM team_tasks WHERE id = 'x4'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(stored_next.as_deref(), Some("审查：核对接口"));
        assert_eq!(stored_model.as_deref(), Some("GPT-5.4"));
    }

    // 3. team task set --next 更新與空字串清除。
    let updated = dashboard::ipc_task(
        &store,
        &team,
        &leader,
        &json!({"action": "set", "task": "T04", "next": "交付：准备合入"}),
    )
    .unwrap();
    assert_eq!(updated["task"]["next"], "交付：准备合入");
    let cleared = dashboard::ipc_task(
        &store,
        &team,
        &leader,
        &json!({"action": "set", "task": "T04", "next": ""}),
    )
    .unwrap();
    assert_eq!(cleared["task"]["next"], Value::Null);
}

#[test]
fn mandatory_stage_errors_legacy_wait_fingerprint_and_plan_file_validation() {
    use sha2::{Digest, Sha256};

    let (store, team, leader, _) = setup();
    step(
        &store,
        &team,
        &leader,
        json!({"action": "add", "requirement": "R1", "stage": "verify", "name": "验证步骤"}),
    )
    .unwrap();
    ipc_batch(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "title": "第一批", "requirement": "R1"}),
    )
    .unwrap();
    set_task_stage(&store, "T01", Some("develop"), None);

    {
        let conn = store.0.lock().unwrap();
        // 1. CLI 缺少階段：帶實際需求號、不捏造 T 編號。
        let mut req_id = Some("r1".into());
        let cli_err = resolve_task_plan(
            &conn,
            "t1",
            &PlanHints::default(),
            &mut req_id,
            None,
            None,
            Caller::Command,
        )
        .unwrap_err();
        let cli_flow = cli_err.downcast_ref::<DispatchFlowError>().unwrap();
        assert_eq!(cli_flow.status, StatusCode::BAD_REQUEST);
        assert_eq!(cli_flow.code, "stage_required");
        assert_eq!(
            cli_flow.message,
            "需求 R1 的新任务缺少阶段。请保留原参数并加 --stage 开发 后重试。可选：方案、开发、审查、整合验证、交付、其他。审查用 --review-of <被审任务>，返工用 --rework-of <原任务>；原任务没有阶段时请同时加 --stage 开发。"
        );

        // 2. HTTP Page 缺少階段（含只經批次繼承需求）：400 stage_required，不含命令列旗標，提示更新客戶端或請統籌代派。
        let mut no_direct_req = None;
        let page_err = resolve_task_plan(
            &conn,
            "t1",
            &PlanHints {
                batch_id: Some("B1".into()),
                ..Default::default()
            },
            &mut no_direct_req,
            None,
            None,
            Caller::Page,
        )
        .unwrap_err();
        let page_flow = page_err.downcast_ref::<DispatchFlowError>().unwrap();
        assert_eq!(page_flow.status, StatusCode::BAD_REQUEST);
        assert_eq!(page_flow.code, "stage_required");
        assert!(
            !page_flow.message.contains("--stage"),
            "{}",
            page_flow.message
        );
        assert!(
            page_flow.message.contains("需求 R1")
                && page_flow.message.contains("更新客户端")
                && page_flow.message.contains("统筹"),
            "{}",
            page_flow.message
        );

        // 3. 透過 --step、--review-of、有階段的 --rework-of、續派或無需求任務皆合法通過。
        let mut r_step = None;
        assert_eq!(
            resolve_task_plan(
                &conn,
                "t1",
                &PlanHints {
                    step: Some("S1".into()),
                    ..Default::default()
                },
                &mut r_step,
                None,
                None,
                Caller::Command,
            )
            .unwrap()
            .stage,
            Some((Some("verify".into()), None))
        );
        let mut r_rev = None;
        assert_eq!(
            resolve_task_plan(
                &conn,
                "t1",
                &PlanHints {
                    review_of: Some("T01".into()),
                    ..Default::default()
                },
                &mut r_rev,
                None,
                None,
                Caller::Command,
            )
            .unwrap()
            .stage,
            Some((Some("review".into()), None))
        );
        assert_eq!(r_rev.as_deref(), Some("R1"));

        let mut r_resume = Some("R1".into());
        assert!(resolve_task_plan(
            &conn,
            "t1",
            &PlanHints::default(),
            &mut r_resume,
            None,
            Some("x2"),
            Caller::Command,
        )
        .unwrap()
        .is_empty());

        let mut r_none = None;
        assert!(resolve_task_plan(
            &conn,
            "t1",
            &PlanHints::default(),
            &mut r_none,
            None,
            None,
            Caller::Command,
        )
        .unwrap()
        .is_empty());
    }

    // 4. 普通等待未帶 comment / memberId 時冪等指紋與舊版逐字一致；帶新欄位時正規化納入指紋。
    let expected_legacy = format!(
        "{:x}",
        Sha256::digest(serde_json::to_vec(&json!(["D15", "o1", 1_u64])).unwrap())
    );
    assert_eq!(
        expected_legacy,
        "dc79773a4e243d78e996181c9bb2665bafeaf251e078ee9ac6af70b6c7770456"
    );
    assert_eq!(
        flow_waits::wait_request_fingerprint("D15", "O1", 1, None, None).unwrap(),
        expected_legacy
    );
    assert_eq!(
        flow_waits::wait_request_fingerprint("D15", "o1", 1, Some("   "), Some("")).unwrap(),
        expected_legacy
    );
    let with_comment =
        flow_waits::wait_request_fingerprint("D15", "o2", 1, Some(" 请补充跨页示例 "), None)
            .unwrap();
    assert_eq!(
        with_comment,
        flow_waits::wait_request_fingerprint("D15", "O2", 1, Some("请补充跨页示例"), Some("  "))
            .unwrap()
    );
    assert_ne!(
        with_comment,
        flow_waits::wait_request_fingerprint("D15", "o2", 1, None, None).unwrap()
    );
    let with_member =
        flow_waits::wait_request_fingerprint("D16", "o2", 1, None, Some(" m2 ")).unwrap();
    assert_ne!(
        with_member,
        flow_waits::wait_request_fingerprint("D16", "o2", 1, None, Some("m3")).unwrap()
    );

    // 5. CLI 方案檔案讀取：普通 UTF-8 檔、上限 128 KiB、非空、路徑顯示名稱安全化。
    let tmp = tempfile::tempdir().unwrap();
    assert!(flow_waits::read_cli_plan_markdown_file(tmp.path())
        .unwrap_err()
        .to_string()
        .contains("普通文件"));
    let empty_md = tmp.path().join("empty.md");
    std::fs::write(&empty_md, "   \n\t ").unwrap();
    assert!(flow_waits::read_cli_plan_markdown_file(&empty_md)
        .unwrap_err()
        .to_string()
        .contains("不能为空"));
    let non_utf8 = tmp.path().join("bad.md");
    std::fs::write(&non_utf8, [0xff_u8, 0xfe, 0xfd]).unwrap();
    assert!(flow_waits::read_cli_plan_markdown_file(&non_utf8)
        .unwrap_err()
        .to_string()
        .contains("UTF-8"));
    let over_128k = tmp.path().join("huge.md");
    std::fs::write(&over_128k, "a".repeat(128 * 1024 + 1)).unwrap();
    assert!(flow_waits::read_cli_plan_markdown_file(&over_128k)
        .unwrap_err()
        .to_string()
        .contains("128 KiB"));
    let exact_128k = tmp.path().join("exact-plan.md");
    std::fs::write(&exact_128k, "b".repeat(128 * 1024)).unwrap();
    let (disp_name, body) = flow_waits::read_cli_plan_markdown_file(&exact_128k).unwrap();
    assert_eq!(disp_name, "exact-plan.md");
    assert_eq!(body.len(), 128 * 1024);
}

#[test]
fn plan_gate_lifecycle_release_snapshot_and_continuation_enforcement() {
    let (store, mut team, leader, dev) = setup();
    ipc_requirement(
        &store,
        &team,
        &leader,
        &json!({"action": "set", "id": "R2", "status": "open"}),
    )
    .unwrap();
    let members = vec![leader.clone(), dev.clone()];
    set_task_stage(&store, "T01", Some("plan"), None);
    set_task_stage(&store, "T02", Some("develop"), None);
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE team_tasks SET requirement_id = 'R2' WHERE team_id = 't1' AND id = 'x2'",
            [],
        )
        .unwrap();

    // 1. 自願開啟 R1 方案關卡：同內容重送回原 D1，不同內容在開放期間拒絕，普通 wait 命令禁止繞過。
    let open1 = flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R1",
            "title": "流程图方案 v1",
            "name": "docs/flow-v1.md",
            "markdown": "# 方案 v1\n\n采用现有共同等待。"
        }),
        None,
    )
    .unwrap();
    assert_eq!(open1["wait"]["waitId"], "D1");
    assert_eq!(open1["repeated"], false);
    let dup = flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R1",
            "title": "流程图方案 v1",
            "name": "docs/flow-v1.md",
            "markdown": "# 方案 v1\n\n采用现有共同等待。"
        }),
        None,
    )
    .unwrap();
    assert_eq!(dup["wait"]["waitId"], "D1");
    assert_eq!(dup["repeated"], true);
    assert!(flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R1",
            "title": "流程图方案 v2",
            "name": "docs/flow-v2.md",
            "markdown": "# 方案 v2"
        }),
        None,
    )
    .unwrap_err()
    .to_string()
    .contains("已有待确认的方案关卡 D1"));
    assert!(flow_waits::ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D1"}),
    )
    .unwrap_err()
    .to_string()
    .contains("team gate cancel"));
    assert!(flow_waits::ipc_wait(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "option": "o1"}),
    )
    .unwrap_err()
    .to_string()
    .contains("team gate resolve"));

    let plan_for = |stage: Option<&str>| TaskPlan {
        stage: stage.map(|s| (Some(s.to_string()), None)),
        ..Default::default()
    };

    // 2. D1 開放期間：R1 新 develop 被擋（409 plan_approval_required），R1 的 plan/review 與 R2 的 develop 照常；
    //    續派 T01 不改階段放行，續派 T01 明改為 develop 被擋，續派 T02（develop）改掛 R1 也被擋。
    {
        let conn = store.0.lock().unwrap();
        let blocked = check_dispatch_gates(
            &conn,
            &team,
            &plan_for(Some("develop")),
            Some("R1"),
            None,
            None,
            None,
            &dev.session_id,
            &members,
            Caller::Command,
        )
        .unwrap_err();
        assert_eq!(
            blocked.downcast_ref::<DispatchFlowError>().unwrap().code,
            "plan_approval_required"
        );
        check_dispatch_gates(
            &conn,
            &team,
            &plan_for(Some("plan")),
            Some("R1"),
            None,
            None,
            None,
            &dev.session_id,
            &members,
            Caller::Command,
        )
        .unwrap();
        check_dispatch_gates(
            &conn,
            &team,
            &plan_for(Some("develop")),
            Some("R2"),
            None,
            None,
            None,
            &dev.session_id,
            &members,
            Caller::Command,
        )
        .unwrap();
        check_dispatch_gates(
            &conn,
            &team,
            &plan_for(None),
            None,
            None,
            None,
            Some("x1"),
            &dev.session_id,
            &members,
            Caller::Command,
        )
        .unwrap();
        assert_eq!(
            check_dispatch_gates(
                &conn,
                &team,
                &plan_for(Some("develop")),
                None,
                None,
                None,
                Some("x1"),
                &dev.session_id,
                &members,
                Caller::Command,
            )
            .unwrap_err()
            .downcast_ref::<DispatchFlowError>()
            .unwrap()
            .code,
            "plan_approval_required"
        );
        assert_eq!(
            check_dispatch_gates(
                &conn,
                &team,
                &plan_for(None),
                Some("R1"),
                None,
                None,
                Some("x2"),
                &dev.session_id,
                &members,
                Caller::Command,
            )
            .unwrap_err()
            .downcast_ref::<DispatchFlowError>()
            .unwrap()
            .code,
            "plan_approval_required"
        );
    }

    // 3. o2 退回必填意見且退回後仍擋；重開 D2 後普通取消仍擋；重開 D3 後 cancel --release 解除自願限制。
    assert!(flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "revision": 1, "option": "o2"}),
        None,
    )
    .unwrap_err()
    .to_string()
    .contains("修改意见"));
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D1", "revision": 1, "option": "o2", "comment": "补充异常分支"}),
        None,
    )
    .unwrap();
    assert!(check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &plan_for(Some("develop")),
        Some("R1"),
        None,
        None,
        None,
        &dev.session_id,
        &members,
        Caller::Command,
    )
    .is_err());

    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R1",
            "title": "流程图方案 v2",
            "name": "docs/flow-v2.md",
            "markdown": "# 方案 v2"
        }),
        None,
    )
    .unwrap();
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D2"}),
        None,
    )
    .unwrap();
    assert!(check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &plan_for(Some("develop")),
        Some("R1"),
        None,
        None,
        None,
        &dev.session_id,
        &members,
        Caller::Command,
    )
    .is_err());

    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R1",
            "title": "流程图方案 v3",
            "name": "docs/flow-v3.md",
            "markdown": "# 方案 v3"
        }),
        None,
    )
    .unwrap();
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D3", "release": true}),
        None,
    )
    .unwrap();
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &plan_for(Some("develop")),
        Some("R1"),
        None,
        None,
        None,
        &dev.session_id,
        &members,
        Caller::Command,
    )
    .unwrap();

    // 4. 啟用 require_plan_approval 後：既有需求 R2（plan_required=false）不追溯封鎖；新建需求 R3 自動帶快照且禁止 --release，o1 批准後放行。
    team.require_plan_approval = true;
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE teams SET require_plan_approval = 1 WHERE id = 't1'",
            [],
        )
        .unwrap();
    ipc_requirement(
        &store,
        &team,
        &leader,
        &json!({"action": "add", "title": "启用必审后的新需求"}),
    )
    .unwrap();
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &plan_for(Some("develop")),
        Some("R2"),
        None,
        None,
        None,
        &dev.session_id,
        &members,
        Caller::Command,
    )
    .unwrap();
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &plan_for(Some("develop")),
            Some("R3"),
            None,
            None,
            None,
            &dev.session_id,
            &members,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "plan_approval_required"
    );
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({
            "action": "open",
            "requirement": "R3",
            "title": "R3 必审方案",
            "name": "plan-r3.md",
            "markdown": "# R3 方案"
        }),
        None,
    )
    .unwrap();
    assert!(flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "cancel", "id": "D4", "release": true}),
        None,
    )
    .unwrap_err()
    .to_string()
    .contains("不能用 --release"));
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D4", "revision": 1, "option": "o1"}),
        None,
    )
    .unwrap();
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &plan_for(Some("develop")),
        Some("R3"),
        None,
        None,
        None,
        &dev.session_id,
        &members,
        Caller::Command,
    )
    .unwrap();
}

#[test]
fn consecutive_rework_gate_one_time_authorization_standby_handoff_and_missed_commit() {
    let (store, team, leader, dev) = setup();
    let mut dev2 = sample_member("t1", "pending:dev2", "后备开发", "member", false, 2);
    insert_member(&store, &dev2).unwrap();

    let add_chain_task = |id: &str, code: &str, assignee: &str, rework_of: Option<&str>| {
        let mut t = sample_task("t1", id, assignee, "done");
        t.code = code.into();
        t.created_at = 100;
        t.updated_at = 100;
        t.requirement_id = Some("R1".into());
        t.rework_of = rework_of.map(Into::into);
        insert_task(&store, &t).unwrap();
        set_task_stage(&store, code, Some("develop"), None);
    };
    add_chain_task("c1", "T11", "dev", None);
    add_chain_task("c2", "T12", "dev", Some("T11"));
    // 分叉支線 c2b 不得與主線相加；同輪重複驗收不加次；審查任務本身不加次。
    add_chain_task("c2b", "T12B", "dev", Some("T11"));
    let mut rev_task = sample_task("t1", "rv-task", "lead", "done");
    rev_task.code = "T90".into();
    rev_task.created_at = 100;
    rev_task.updated_at = 100;
    rev_task.requirement_id = Some("R1".into());
    insert_task(&store, &rev_task).unwrap();
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE team_tasks SET stage = 'review', review_of = 'T12' WHERE team_id = 't1' AND id = 'rv-task'",
            [],
        )
        .unwrap();

    let record_rev = |task_code: &str, verdict: &str, reason: &str, at: u64| {
        dashboard::ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({
                "task": task_code,
                "must": if verdict == "rework" { 1 } else { 0 },
                "should": 0,
                "optional": 0,
                "verdict": verdict,
                "reason": reason,
                "at": at,
            }),
        )
        .unwrap()
    };

    record_rev("T11", "rework", "缺少边界检查", 1_000);
    record_rev("T12", "rework", "并发锁顺序有误", 2_000);
    record_rev("T12", "rework", "同轮更新补充说明", 2_100);
    record_rev("T12B", "rework", "支线退回不累加主线", 2_200);
    record_rev("T90", "rework", "审查任务自身不计入", 2_300);
    assert!(
        flow_waits::read_waits(&store.0.lock().unwrap(), "t1")
            .unwrap()
            .is_empty(),
        "主線僅連續 2 輪退回，不應提前開關卡"
    );

    // 第 3 輪連續退回：同交易自動開返工關卡 D1；更正為 pass 時自動取消 D1 並重置計數。
    add_chain_task("c3", "T13", "dev", Some("T12"));
    record_rev("T13", "rework", "迁移幂等未覆盖", 3_000);
    let waits = flow_waits::read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(waits.len(), 1);
    assert_eq!(waits[0].id, "D1");
    assert_eq!(waits[0].state, "open");

    record_rev("T13", "pass", "复核通过", 3_500);
    let waits_after_pass = flow_waits::read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(waits_after_pass[0].state, "cancelled");
    let dev_plan = TaskPlan {
        stage: Some((Some("develop".into()), None)),
        ..Default::default()
    };
    let members_now = vec![leader.clone(), dev.clone(), dev2.clone()];
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &dev_plan,
        Some("R1"),
        None,
        Some("T13"),
        None,
        "dev",
        &members_now,
        Caller::Command,
    )
    .unwrap();

    // 重新建立一條滿 3 次退回的鏈 T21 -> T22 -> T23 -> 自動開 D2。
    add_chain_task("k1", "T21", "dev", None);
    add_chain_task("k2", "T22", "dev", Some("T21"));
    add_chain_task("k3", "T23", "dev", Some("T22"));
    record_rev("T21", "rework", "第一次退回", 4_000);
    record_rev("T22", "rework", "第二次退回", 5_000);
    record_rev("T23", "rework", "第三次退回", 6_000);
    let waits = flow_waits::read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(waits.last().unwrap().id, "D2");
    assert_eq!(waits.last().unwrap().state, "open");
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T23"),
            None,
            "dev",
            &members_now,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_gate_open"
    );

    // 1. 選 o1「再试一次」：僅准原成員 dev 派一次直接返工子任務，且子任務取消後不退還授權。
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D2", "revision": 1, "option": "o1"}),
        None,
    )
    .unwrap();
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T23"),
            None,
            &dev2.session_id,
            &members_now,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_assignee_mismatch"
    );
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &dev_plan,
        Some("R1"),
        None,
        Some("T23"),
        None,
        "dev",
        &members_now,
        Caller::Command,
    )
    .unwrap();
    let mut cancelled_child = sample_task("t1", "k4-cancel", "dev", "cancelled");
    cancelled_child.code = "T24".into();
    cancelled_child.requirement_id = Some("R1".into());
    cancelled_child.rework_of = Some("T23".into());
    insert_task(&store, &cancelled_child).unwrap();
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T23"),
            None,
            "dev",
            &members_now,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_authorization_used"
    );

    // 2. 重開 D3 並選 o2「换人做」指定待命成員 pending:dev2：喚醒替換 session_id 後授權跟著更新；休假則回 rework_candidate_invalid。
    let reopened = flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "open", "task": "T23"}),
        None,
    )
    .unwrap();
    assert_eq!(reopened["wait"]["waitId"], "D3");
    assert!(flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D3", "revision": 1, "option": "o2", "member": "dev"}),
        None,
    )
    .unwrap_err()
    .to_string()
    .contains("原负责成员"));
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D3", "revision": 1, "option": "o2", "member": "后备开发"}),
        None,
    )
    .unwrap();
    {
        let mut conn = store.0.lock().unwrap();
        let tx = conn.transaction().unwrap();
        tx.execute(
            "UPDATE team_members SET session_id = 'real-dev2' WHERE team_id = 't1' AND session_id = 'pending:dev2'",
            [],
        )
        .unwrap();
        replace_session(&tx, "t1", "pending:dev2", "real-dev2").unwrap();
        tx.commit().unwrap();
    }
    dev2.session_id = "real-dev2".into();
    dev2.vacation_since = Some(7_000);
    let members_vac = vec![leader.clone(), dev.clone(), dev2.clone()];
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T23"),
            None,
            "real-dev2",
            &members_vac,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_candidate_invalid"
    );
    dev2.vacation_since = None;
    let members_woken = vec![leader.clone(), dev.clone(), dev2.clone()];
    check_dispatch_gates(
        &store.0.lock().unwrap(),
        &team,
        &dev_plan,
        Some("R1"),
        None,
        Some("T23"),
        None,
        "real-dev2",
        &members_woken,
        Caller::Command,
    )
    .unwrap();

    // 派發 T25 後再退回第 4 次：立即自動開啟 D4；選 o3「先停下」後該鏈封鎖（rework_paused），其他需求正常。
    add_chain_task("k5", "T25", "real-dev2", Some("T23"));
    record_rev("T25", "rework", "第四次退回", 8_000);
    let waits = flow_waits::read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(waits.last().unwrap().id, "D4");
    assert_eq!(waits.last().unwrap().state, "open");
    flow_waits::ipc_gate(
        &store,
        &team,
        &leader,
        &json!({"action": "resolve", "id": "D4", "revision": 1, "option": "o3"}),
        None,
    )
    .unwrap();
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T25"),
            None,
            "real-dev2",
            &members_woken,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_paused"
    );

    // 3. 漏建補檢：直接寫入 3 筆退回審查而不經 ipc_review_result，派返工前 commit_missed_rework_gate_if_needed 獨立提交 D5，回傳 409 後 D5 仍保留在資料庫。
    add_chain_task("m1", "T31", "dev", None);
    add_chain_task("m2", "T32", "dev", Some("T31"));
    add_chain_task("m3", "T33", "dev", Some("T32"));
    {
        let conn = store.0.lock().unwrap();
        for (rid, tid, at) in [
            ("mr1", "m1", 9_100),
            ("mr2", "m2", 9_200),
            ("mr3", "m3", 9_300),
        ] {
            conn.execute(
                "INSERT INTO team_task_reviews (id, team_id, task_id, reviewer_session_id, must_count, should_count, optional_count, verdict, created_at)
                 VALUES (?1, 't1', ?2, 'lead', 1, 0, 0, 'rework', ?3)",
                params![rid, tid, at],
            )
            .unwrap();
        }
    }
    let committed = commit_missed_rework_gate_if_needed(
        &mut store.0.lock().unwrap(),
        &team,
        Some("T33"),
        None,
        Some("lead"),
    )
    .unwrap();
    assert!(committed, "漏建的返工關卡應先在獨立交易提交");
    assert_eq!(
        check_dispatch_gates(
            &store.0.lock().unwrap(),
            &team,
            &dev_plan,
            Some("R1"),
            None,
            Some("T33"),
            None,
            "dev",
            &members_woken,
            Caller::Command,
        )
        .unwrap_err()
        .downcast_ref::<DispatchFlowError>()
        .unwrap()
        .code,
        "rework_gate_open"
    );
    let waits_final = flow_waits::read_waits(&store.0.lock().unwrap(), "t1").unwrap();
    assert_eq!(waits_final.last().unwrap().id, "D5");
    assert_eq!(waits_final.last().unwrap().state, "open");
}
