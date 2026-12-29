//! 流程投影 `project` 的單元測試：直接餵資料列，不碰資料庫與記憶體狀態。

use super::*;

pub(super) const NOW: u64 = 1_800_000_000_000;
const DAY_MS: u64 = 86_400_000;

pub(super) fn base() -> FlowInput {
    FlowInput {
        team_id: "team".into(),
        revision: 7,
        last_seq: 100,
        ended_limit: ENDED_DEFAULT,
        ..Default::default()
    }
}

pub(super) fn requirement(id: &str, status: &str) -> TeamRequirement {
    TeamRequirement {
        id: id.into(),
        team_id: "team".into(),
        title: format!("需求{id}"),
        quote: None,
        status: status.into(),
        created_at: 1_000,
        updated_at: 1_000,
        finished_at: (status != "open").then_some(2_000),
        plan_required: false,
    }
}

pub(super) fn batch(
    id: &str,
    req: Option<&str>,
    status: &str,
    started: u64,
    integrating: Option<u64>,
) -> TeamBatch {
    TeamBatch {
        id: id.into(),
        team_id: "team".into(),
        requirement_id: req.map(Into::into),
        title: format!("批次{id}"),
        status: status.into(),
        merged_commit: (status == "merged").then(|| "abc1234".into()),
        started_at: started,
        updated_at: started,
        ended_at: (status == "merged").then_some(started + 1),
        integrating_at: integrating,
        integration_round: 0,
    }
}

pub(super) fn task(
    code: &str,
    req: Option<&str>,
    status: &str,
    assignee: Option<&str>,
) -> FlowTask {
    FlowTask {
        id: format!("id-{code}"),
        code: code.into(),
        title: format!("任务{code}"),
        status: status.into(),
        assignee: assignee.map(Into::into),
        requirement_id: req.map(Into::into),
        created_at: 10_000,
        updated_at: 10_000,
        delivered_at: (status != "pending").then_some(10_500),
        finished_at: matches!(status, "done" | "cancelled").then_some(20_000),
        ..Default::default()
    }
}

pub(super) fn written(code: &str, session: &str) -> FlowAttempt {
    FlowAttempt {
        task_id: format!("id-{code}"),
        id: format!("att-{code}"),
        session_id: session.into(),
        kind: "assign".into(),
        write_state: "written".into(),
        written_at: Some(11_000),
        confirmed_at: Some(11_500),
        turn_open: true,
        concluded_at: None,
    }
}

pub(super) fn member(session: &str, cli: FlowCli, turn: Option<&str>) -> FlowMember {
    FlowMember {
        session_id: session.into(),
        name: format!("成员{session}"),
        role: "member".into(),
        agent: "claude".into(),
        color_index: Some(0),
        live_state: match cli {
            FlowCli::Busy => "running",
            FlowCli::Waiting => "waiting_approval",
            _ => "idle",
        }
        .into(),
        cli,
        turn_task_id: turn.map(|code| format!("id-{code}")),
    }
}

/// 一個有完整執行證據的任務：已寫進 CLI 並確認、這一輪還開著、成員 CLI 忙碌且輪到的就是它。
pub(super) fn add_running(input: &mut FlowInput, code: &str, req: &str, session: &str) {
    input
        .tasks
        .push(task(code, Some(req), "running", Some(session)));
    input.attempts.push(written(code, session));
    input
        .members
        .push(member(session, FlowCli::Busy, Some(code)));
}

pub(super) fn review(id: &str, code: &str, verdict: &str, at: u64) -> FlowReview {
    FlowReview {
        id: id.into(),
        task_id: format!("id-{code}"),
        reviewer: Some("sess-review".into()),
        verdict: verdict.into(),
        must: 0,
        should: 1,
        optional: 0,
        created_at: at,
    }
}

fn job(
    id: &str,
    name: &str,
    snapshot: &str,
    status: &str,
    requester: &str,
    at: u64,
    finished: Option<u64>,
) -> FlowVerify {
    FlowVerify {
        id: id.into(),
        name: name.into(),
        commit: format!("commit-{snapshot}"),
        snapshot: snapshot.into(),
        status: status.into(),
        requesters: vec![requester.into()],
        requests: BTreeMap::from([(requester.to_string(), at)]),
        requested_at: Some(at),
        queued_at: at,
        finished_at: finished,
        failed_tests: if status == "failed" {
            vec!["窄屏标题溢出".into()]
        } else {
            Vec::new()
        },
        batches: BTreeMap::new(),
    }
}

pub(super) fn leader(input: &mut FlowInput) {
    input.members.push(FlowMember {
        session_id: "lead".into(),
        name: "统筹".into(),
        role: "leader".into(),
        agent: "claude".into(),
        color_index: None,
        live_state: "waiting_approval".into(),
        cli: FlowCli::Waiting,
        turn_task_id: None,
    });
    input.leader_sessions.push("lead".into());
}

fn question(id: &str, session: &str, seq: i64) -> FlowApproval {
    FlowApproval {
        seq,
        session_id: Some(session.into()),
        task_id: None,
        approval_id: id.into(),
        tool: "AskUserQuestion".into(),
        summary: String::new(),
        question: Some("需要支持 Windows 10 吗？".into()),
        options: vec![
            FlowOption {
                id: None,
                label: "Windows 10 和 11".into(),
                description: None,
            },
            FlowOption {
                id: None,
                label: "仅 Windows 11".into(),
                description: None,
            },
        ],
        created_at: 30_000,
    }
}

pub(super) fn req<'a>(snapshot: &'a FlowSnapshot, id: &str) -> &'a FlowRequirement {
    snapshot
        .requirements
        .iter()
        .find(|r| r.id == id)
        .unwrap_or_else(|| panic!("没有需求 {id}"))
}

pub(super) fn task_node<'a>(requirement: &'a FlowRequirement, code: &str) -> &'a TaskNode {
    requirement
        .nodes
        .iter()
        .find_map(|node| match node {
            FlowNode::Task(t) if t.task_code == code => Some(t),
            _ => None,
        })
        .unwrap_or_else(|| panic!("需求 {} 没有任务 {code}", requirement.id))
}

pub(super) fn gap<'a>(snapshot: &'a FlowSnapshot, code: &str) -> Option<&'a FlowGap> {
    snapshot.gaps.iter().find(|g| g.code == code)
}

#[test]
fn prototype_counts_executing_queued_question_and_failure_separately() {
    let mut input = base();
    for id in ["R1", "R2", "R3", "R4"] {
        input.requirements.push(requirement(id, "open"));
    }
    input
        .batches
        .push(batch("B2", Some("R2"), "integrating", 5_000, Some(20_000)));
    add_running(&mut input, "T1", "R1", "m1");
    add_running(&mut input, "T2", "R1", "m2");
    add_running(&mut input, "T3", "R2", "m3");
    input.tasks[2].batch_id = Some("B2".into());
    let mut queued = task("T4", Some("R3"), "pending", Some("m4"));
    queued.queue_id = Some("q-4".into());
    input.tasks.push(queued);
    input.members.push(member("m4", FlowCli::Idle, None));
    input
        .tasks
        .push(task("T5", Some("R4"), "blocked", Some("m5")));
    leader(&mut input);
    input.approvals.push(question("ap-1", "lead", 90));
    input.verify_names = vec!["后端测试".into(), "Flutter 相关测试".into()];
    input.verifies.push(job(
        "v-1",
        "后端测试",
        "tree-1",
        "failed",
        "lead",
        25_000,
        Some(26_000),
    ));
    input.verifies.push(job(
        "v-2",
        "Flutter 相关测试",
        "tree-1",
        "passed",
        "lead",
        25_000,
        Some(27_000),
    ));

    let snapshot = project(&input, NOW);

    // 3 人執行；1 人排隊不計入執行中。
    assert_eq!(snapshot.summary.executing_members, 3);
    assert_eq!(snapshot.summary.queued_members, 1);
    // 提問卡計 1 件，影響範圍未知，不把任何需求標成等你決定。
    assert_eq!(snapshot.summary.user_pending.items, 1);
    assert_eq!(snapshot.summary.user_pending.targets, 0);
    assert_eq!(snapshot.summary.user_pending.unknown_targets, 1);
    assert!(snapshot
        .requirements
        .iter()
        .all(|r| r.attention != Attention::UserPending));
    let wait = snapshot
        .waits
        .iter()
        .find(|w| w.kind == "question")
        .unwrap();
    assert_eq!(wait.id, "approval:ap-1");
    assert!(!wait.targets_known);
    assert_eq!(wait.targets, vec![FlowTarget::unknown()]);
    assert_eq!(wait.options.len(), 2);
    assert_eq!(
        wait.action,
        Some(FlowAction::Locate {
            session_id: "lead".into(),
            seq: Some(90),
        })
    );
    // 驗證失敗另列：R2 是 failed，不算等你決定。
    assert_eq!(snapshot.summary.failures, 1);
    let r2 = req(&snapshot, "R2");
    assert_eq!(r2.attention, Attention::Failed);
    let b2 = r2.batches[0].verify.as_ref().unwrap();
    assert_eq!(
        (b2.state, b2.passed, b2.total, b2.failed),
        ("failed", 1, 2, 1)
    );
    assert_eq!(r2.stages.verify.state, "failed");
    assert_eq!(r2.stages.verify.nodes.len(), 2);
    // 需要關注的行數：R2（驗證失敗）與 R4（受阻）。
    assert_eq!(snapshot.summary.attention_requirements, 2);
    let order: Vec<_> = snapshot
        .requirements
        .iter()
        .map(|r| (r.id.as_str(), r.attention))
        .collect();
    assert_eq!(
        order,
        vec![
            ("R2", Attention::Failed),
            ("R4", Attention::Blocked),
            ("R1", Attention::Running),
            ("R3", Attention::Queued),
        ]
    );
    assert_eq!(req(&snapshot, "R1").rank, (3, 1, "R1".into()));
    assert_eq!(
        task_node(req(&snapshot, "R3"), "T4").state,
        NodeState::Queued
    );
    assert_eq!(
        task_node(req(&snapshot, "R3"), "T4").state_reason,
        Some("memberQueue")
    );
    let m1 = snapshot
        .members
        .iter()
        .find(|m| m.member_id == "m1")
        .unwrap();
    assert_eq!(m1.state, "executing");
    assert_eq!(m1.executing, vec!["task:T1".to_string()]);
    let m4 = snapshot
        .members
        .iter()
        .find(|m| m.member_id == "m4")
        .unwrap();
    assert_eq!(m4.state, "idle");
    assert_eq!(m4.queued, vec!["task:T4".to_string()]);
    // 受阻是一件等待，但不是等使用者。
    let blocked = snapshot.waits.iter().find(|w| w.kind == "blocked").unwrap();
    assert!(!blocked.user_pending);
    assert_eq!(blocked.targets[0].requirement_id.as_deref(), Some("R4"));
    assert_eq!(
        task_node(req(&snapshot, "R4"), "T5").wait_ids,
        vec![blocked.id.clone()]
    );
    assert!(snapshot.complete);
}

#[test]
fn partial_review_is_not_shown_as_all_passed() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input
        .tasks
        .push(task("T10", Some("R1"), "done", Some("m1")));
    input
        .tasks
        .push(task("T11", Some("R1"), "done", Some("m2")));
    input
        .tasks
        .push(task("T12", Some("R1"), "cancelled", Some("m3")));
    input.reviews.push(review("rv-10", "T10", "pass", 21_000));

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.stages.review.state, "partial");
    assert_eq!(r1.stages.review.passed, Some(1));
    assert_eq!(r1.stages.review.not_reviewed, Some(1));
    assert_eq!(r1.stages.review.nodes, vec!["review:rv-10".to_string()]);
    // 已取消的任務不算一個分支。
    let states: Vec<_> = r1
        .branches
        .iter()
        .map(|b| (b.tip.as_str(), b.state))
        .collect();
    assert_eq!(
        states,
        vec![("task:T10", "passed"), ("task:T11", "notReviewed")]
    );
    assert_eq!(
        task_node(r1, "T10")
            .review
            .as_ref()
            .map(|r| r.verdict.as_str()),
        Some("pass")
    );
    assert_eq!(task_node(r1, "T11").review, None);

    // 兩個分支都通過才是全部通過。
    input.reviews.push(review("rv-11", "T11", "pass", 22_000));
    let snapshot = project(&input, NOW);
    assert_eq!(req(&snapshot, "R1").stages.review.state, "done");

    // 沒有任何審查記錄：未記錄，不是待審。
    input.reviews.clear();
    let snapshot = project(&input, NOW);
    assert_eq!(req(&snapshot, "R1").stages.review.state, "notRecorded");
}

#[test]
fn rework_rounds_follow_the_chain_and_retries_do_not_add_rounds() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input
        .tasks
        .push(task("T20", Some("R1"), "done", Some("m1")));
    let mut rework = task("T21", None, "done", Some("m1"));
    rework.rework_of = Some("t20".into());
    input.tasks.push(rework);
    // 複審在排隊：不顯示執行中。
    let mut recheck = task("T22", Some("R1"), "pending", Some("m2"));
    recheck.queue_id = Some("q-22".into());
    input.tasks.push(recheck);
    input.reviews.push(review("rv-20", "T20", "rework", 21_000));
    input.attempt_stats.push(FlowAttemptStats {
        task_id: "id-T21".into(),
        attempts: 3,
        retries: 2,
        first_at: Some(12_000),
    });
    input.members.push(member("m2", FlowCli::Busy, None));

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let first = task_node(r1, "T20");
    assert_eq!((first.round, first.rework_source), (Some(1), "none"));
    // 返工任務沒有需求時沿用原任務的需求（與面板相同）。
    let second = task_node(r1, "T21");
    assert_eq!(second.round, Some(2));
    assert_eq!(second.rework_of.as_deref(), Some("task:T20"));
    assert_eq!(second.rework_of_code.as_deref(), Some("T20"));
    assert_eq!(second.rework_source, "recorded");
    assert_eq!((second.retries, second.attempts), (2, 3));
    assert_eq!(r1.rework.rounds, Some(2));
    assert_eq!((r1.rework.reworks, r1.rework.rework_tasks), (1, 1));
    assert_eq!(r1.rework.retries, 2);
    assert_eq!((r1.counts.reworks, r1.counts.rework_tasks), (1, 1));
    // 原任務被返工後不再是分支末端；末端是返工任務與複審。
    let tips: Vec<_> = r1.branches.iter().map(|b| b.tip.as_str()).collect();
    assert_eq!(tips, vec!["task:T21", "task:T22"]);
    assert_eq!(
        r1.branches[0].path,
        vec![
            "task:T20".to_string(),
            "review:rv-20".into(),
            "task:T21".into()
        ]
    );
    assert_eq!(r1.branches[0].round, Some(2));
    let recheck = task_node(r1, "T22");
    assert_eq!(recheck.state, NodeState::Queued);
    assert_eq!(r1.attention, Attention::Queued);
    assert_eq!(snapshot.summary.executing_members, 0);
    // 成員 CLI 忙碌但沒有任務的執行證據：不算執行中。
    let m2 = snapshot
        .members
        .iter()
        .find(|m| m.member_id == "m2")
        .unwrap();
    assert_eq!(m2.state, "busy");

    // 斷鏈：返工來源未知，輪次只能說至少 2。
    let mut broken = task("T23", Some("R1"), "pending", None);
    broken.rework_of = Some("T99".into());
    input.tasks.push(broken);
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let node = task_node(r1, "T23");
    assert_eq!((node.round, node.round_at_least), (None, Some(2)));
    assert_eq!(node.rework_source, "unknown");
    assert_eq!(
        (node.rework_of.as_deref(), node.rework_of_code.as_deref()),
        (None, None)
    );
    assert_eq!(r1.rework.unknown_chains, 1);
    // 斷鏈的那一支至少返工一次：返工次數仍是下限 1，返工任務多一個。
    assert_eq!((r1.rework.reworks, r1.rework.rework_tasks), (1, 2));
}

#[test]
fn empty_team_is_complete_with_zeros() {
    let snapshot = project(&base(), NOW);
    // 與 `/info` 的 `capabilities.teamFlow`（`server/src/http.rs`）相同。
    assert_eq!(FLOW_SCHEMA, 1);
    assert_eq!(snapshot.schema, FLOW_SCHEMA);
    assert_eq!(snapshot.team_id, "team");
    assert_eq!(
        (snapshot.revision, snapshot.last_seq, snapshot.as_of),
        (7, 100, NOW)
    );
    assert!(snapshot.complete);
    assert!(snapshot.gaps.is_empty());
    assert!(snapshot.requirements.is_empty());
    assert!(snapshot.waits.is_empty());
    assert!(snapshot.members.is_empty());
    assert_eq!(snapshot.unowned.count, 0);
    assert_eq!(snapshot.ended.count, 0);
    assert_eq!(snapshot.summary.open_requirements, 0);
    assert_eq!(snapshot.summary.user_pending.items, 0);
    assert!(snapshot.digest.starts_with("sha256:"));
    assert_eq!(snapshot.capabilities, FlowCapabilities::first_step());
    assert_eq!(snapshot.capabilities.stages, "derived");
    assert_eq!(snapshot.capabilities.verify_match, "integratingWindow");
    assert!(!snapshot.capabilities.explicit_dependencies);
    assert!(!snapshot.capabilities.shared_waits);
    assert!(!snapshot.capabilities.delivery_records);
    assert_eq!(snapshot.capabilities.decisions, "locate");
    assert_eq!(snapshot.access.scope, "team");
    let json = serde_json::to_value(&snapshot).unwrap();
    for key in [
        "schema",
        "teamId",
        "revision",
        "lastSeq",
        "asOf",
        "digest",
        "complete",
        "gaps",
        "capabilities",
        "access",
        "summary",
        "members",
        "requirements",
        "ended",
        "unowned",
        "dependencies",
        "waits",
        "deliveries",
    ] {
        assert!(json.get(key).is_some(), "快照缺少 {key}");
    }
}

#[test]
fn unowned_and_cancelled_tasks_are_listed_without_counting_as_requirements() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "cancelled"));
    input.tasks.push(task("T1", Some("R1"), "done", Some("m1")));
    input
        .tasks
        .push(task("T2", Some("R1"), "cancelled", Some("m1")));
    input.tasks.push(task("T3", None, "pending", None));
    input.tasks.push(task("T4", None, "done", Some("m1")));
    input
        .tasks
        .push(task("T5", Some("R2"), "cancelled", Some("m2")));
    // 需求已取消、任務還沒結束：單列，不藏起來。
    input.tasks.push(task("T6", Some("R2"), "pending", None));

    let snapshot = project(&input, NOW);
    assert_eq!(snapshot.summary.open_requirements, 1);
    let unowned: Vec<_> = snapshot
        .unowned
        .nodes
        .iter()
        .map(|n| n.task_code.as_str())
        .collect();
    assert_eq!(unowned, vec!["T3", "T6"]);
    assert_eq!(snapshot.summary.unowned_tasks, 2);
    assert_eq!(snapshot.unowned.nodes[0].requirement_id, None);
    assert_eq!(
        snapshot.unowned.nodes[1].requirement_id.as_deref(),
        Some("R2")
    );
    assert_eq!(
        gap(&snapshot, "legacyTasksWithoutRequirement")
            .unwrap()
            .count,
        1
    );
    assert_eq!(
        gap(&snapshot, "taskInEndedRequirement").unwrap().nodes,
        vec!["task:T6".to_string()]
    );
    let r1 = req(&snapshot, "R1");
    assert_eq!(
        (
            r1.counts.tasks,
            r1.counts.done,
            r1.counts.cancelled,
            r1.counts.open
        ),
        (2, 1, 1, 0)
    );
    // 派過、任務都已結束（一個完成、一個取消）：等關閉，不是未派發。
    assert_eq!(r1.attention, Attention::Settled);
    assert_eq!(task_node(r1, "T2").state, NodeState::Cancelled);
    assert_eq!(r1.stages.other.state, "done");
    assert_eq!(snapshot.ended.count, 1);
    let ended = &snapshot.ended.requirements[0];
    assert_eq!(
        (ended.id.as_str(), ended.attention),
        ("R2", Attention::Ended)
    );
    assert_eq!((ended.counts.tasks, ended.counts.cancelled), (2, 1));
    // 已結束、沒有需求的舊任務不顯示。
    let json = serde_json::to_string(&snapshot).unwrap();
    assert!(!json.contains("id-T4"));
}

#[test]
fn verify_history_is_not_misreported() {
    let mut input = base();
    for id in ["R1", "R2", "R4"] {
        input.requirements.push(requirement(id, "open"));
    }
    leader(&mut input);
    input.verify_names = vec!["后端测试".into()];
    // R1：已合入、整合在 8 天前；驗證記錄已清除，不能顯示成未驗證。合入之後才要求的驗證（v-old）不算這一批。
    let mut merged = batch(
        "B1",
        Some("R1"),
        "merged",
        NOW - 9 * DAY_MS,
        Some(NOW - 8 * DAY_MS),
    );
    merged.ended_at = Some(NOW - 8 * DAY_MS + 1_000);
    input.batches.push(merged);
    // R2：剛開始整合；開始前的舊驗證不算這一批。
    input.batches.push(batch(
        "B2",
        Some("R2"),
        "integrating",
        NOW - 1_000,
        Some(NOW - 500),
    ));
    input.verifies.push(job(
        "v-old",
        "后端测试",
        "tree-old",
        "passed",
        "lead",
        NOW - 5_000,
        Some(NOW - 4_000),
    ));
    // R4：成員自己跑的驗證不算統筹這一輪的。
    input.batches.push(batch(
        "B4",
        Some("R4"),
        "integrating",
        NOW - 1_000,
        Some(NOW - 500),
    ));
    input.verifies.push(job(
        "v-member",
        "后端测试",
        "tree-m",
        "passed",
        "m9",
        NOW - 100,
        Some(NOW - 50),
    ));

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.batches[0].verify.as_ref().unwrap().state, "expired");
    assert_eq!(r1.stages.verify.state, "expired");
    assert_eq!(r1.stages.deliver.state, "done");
    assert_eq!(r1.stages.deliver.nodes, vec!["merge:B1".to_string()]);
    let r2 = req(&snapshot, "R2");
    let b2 = r2.batches[0].verify.as_ref().unwrap();
    assert_eq!(
        (b2.state, b2.passed, b2.snapshot.as_deref()),
        ("notStarted", 0, None)
    );
    assert!(r2.stages.verify.nodes.is_empty());
    assert_eq!(req(&snapshot, "R4").stages.verify.state, "notStarted");
    let expired = gap(&snapshot, "verifyRecordExpired").unwrap();
    assert_eq!(expired.nodes, vec!["batch:B1".to_string()]);
    assert_eq!(snapshot.summary.failures, 0);

    // 全後端的驗證記錄已滿 200 筆，留下的最舊一筆比這批的整合時刻新：比不上時是記錄已清除。
    let mut full = base();
    full.requirements.push(requirement("R3", "open"));
    full.leader_sessions.push("lead".into());
    full.batches.push(batch(
        "B3",
        Some("R3"),
        "integrating",
        NOW - 3 * DAY_MS,
        Some(NOW - 2 * DAY_MS),
    ));
    full.verify_retention = FlowVerifyRetention {
        finished: 200,
        oldest_finished: Some(NOW - DAY_MS),
    };
    let snapshot = project(&full, NOW);
    assert_eq!(req(&snapshot, "R3").stages.verify.state, "expired");
    full.verify_retention.finished = 120;
    let snapshot = project(&full, NOW);
    assert_eq!(req(&snapshot, "R3").stages.verify.state, "notStarted");

    // 舊批次沒有整合時刻：照統筹排入的時間比，排在批次開始之後的那一份算這一批。
    let mut old = base();
    old.requirements.push(requirement("R1", "open"));
    old.leader_sessions.push("lead".into());
    old.batches
        .push(batch("B1", Some("R1"), "integrating", NOW - 1_000, None));
    old.verifies.push(job(
        "v-1",
        "后端测试",
        "tree-1",
        "passed",
        "lead",
        NOW - 900,
        Some(NOW - 800),
    ));
    old.verifies[0].requests.clear();
    let snapshot = project(&old, NOW);
    let verify = req(&snapshot, "R1").batches[0].verify.clone().unwrap();
    assert_eq!(
        (verify.state, verify.passed, verify.total),
        ("passed", 1, 1)
    );
    assert_eq!(verify.nodes, vec!["verify:B1:v-1".to_string()]);
}

#[test]
fn references_outside_the_team_return_no_content() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    let mut stray = task("T1", Some("R-elsewhere"), "pending", Some("m1"));
    stray.batch_id = Some("B-elsewhere".into());
    input.tasks.push(stray);
    let mut rework = task("T2", Some("R1"), "pending", None);
    rework.rework_of = Some("T-elsewhere".into());
    input.tasks.push(rework);
    input.approvals.push(FlowApproval {
        seq: 50,
        session_id: Some("m1".into()),
        task_id: Some("id-elsewhere".into()),
        approval_id: "ap-x".into(),
        tool: "Bash".into(),
        summary: "cargo test".into(),
        question: None,
        options: Vec::new(),
        created_at: 40_000,
    });
    input.incidents.push(IncidentRow {
        id: "inc-x".into(),
        task_id: "id-elsewhere-2".into(),
        kind: "noProgress".into(),
        priority: 9,
        since: 41_000,
        reason: "没有进展".into(),
    });

    let snapshot = project(&input, NOW);
    let json = serde_json::to_string(&snapshot).unwrap();
    for leaked in ["R-elsewhere", "B-elsewhere", "T-elsewhere", "id-elsewhere"] {
        assert!(!json.contains(leaked), "快照不该带出 {leaked}");
    }
    let refs: Vec<_> = gap(&snapshot, "unknownReference")
        .unwrap()
        .refs
        .iter()
        .map(|r| (r.node.as_str(), r.field))
        .collect();
    assert_eq!(
        refs,
        vec![
            ("task:T1", "requirementId"),
            ("task:T1", "batchId"),
            ("task:T2", "reworkOf"),
            ("approval:ap-x", "taskId"),
            ("watchdog:inc-x", "taskId"),
        ]
    );
    let stray = &snapshot.unowned.nodes[0];
    assert_eq!(
        (stray.requirement_id.clone(), stray.batch_id.clone()),
        (None, None)
    );
    // 指不到任務的權限審批照樣計一件，影響範圍未知。
    let wait = snapshot
        .waits
        .iter()
        .find(|w| w.id == "approval:ap-x")
        .unwrap();
    assert_eq!(wait.kind, "approval");
    assert!(!wait.targets_known);
    assert_eq!(snapshot.summary.user_pending.unknown_targets, 1);
    assert_eq!(
        task_node(req(&snapshot, "R1"), "T2").rework_source,
        "unknown"
    );
    assert_eq!(snapshot.waits.len(), 1);
}

#[test]
fn missing_execution_evidence_is_unknown_or_assigned_not_running() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    // 後端剛重啟：證據齊全，但還沒觀察到 CLI 狀態。
    input
        .tasks
        .push(task("T1", Some("R1"), "running", Some("m1")));
    input.attempts.push(written("T1", "m1"));
    input
        .members
        .push(member("m1", FlowCli::Unknown, Some("T1")));
    // 舊資料：沒有任何嘗試。
    input
        .tasks
        .push(task("T2", Some("R1"), "running", Some("m2")));
    input.members.push(member("m2", FlowCli::Busy, Some("T2")));
    // CLI 忙碌，但這一輪在做別的任務。
    input
        .tasks
        .push(task("T3", Some("R1"), "running", Some("m3")));
    input.attempts.push(written("T3", "m3"));
    input.members.push(member("m3", FlowCli::Busy, Some("T9")));
    // 寫進去了但沒確認收到、也沒有任何輸出。
    input
        .tasks
        .push(task("T4", Some("R1"), "running", Some("m4")));
    let mut unconfirmed = written("T4", "m4");
    unconfirmed.confirmed_at = None;
    unconfirmed.turn_open = false;
    input.attempts.push(unconfirmed);
    input.members.push(member("m4", FlowCli::Busy, Some("T4")));
    // 已送达、等成員接手。
    input
        .tasks
        .push(task("T5", Some("R1"), "pending", Some("m5")));
    input.tasks[4].delivered_at = Some(12_000);

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let states: Vec<_> = ["T1", "T2", "T3", "T4", "T5"]
        .iter()
        .map(|code| {
            let node = task_node(r1, code);
            (node.state, node.state_reason)
        })
        .collect();
    assert_eq!(
        states,
        vec![
            (NodeState::Unknown, Some("cliUnknown")),
            (NodeState::Assigned, Some("noAttempt")),
            (NodeState::Assigned, Some("notTurnTask")),
            (NodeState::Assigned, Some("notConfirmed")),
            (NodeState::Assigned, Some("delivered")),
        ]
    );
    assert_eq!(snapshot.summary.executing_members, 0);
    assert_eq!(r1.attention, Attention::Queued);
    assert_eq!(task_node(r1, "T1").evidence.len(), 2);
}

#[test]
fn permission_approval_binds_its_task_and_absorbs_the_same_watchdog() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "open"));
    input
        .tasks
        .push(task("T1", Some("R1"), "waiting_approval", Some("m1")));
    input.attempts.push(written("T1", "m1"));
    input
        .members
        .push(member("m1", FlowCli::Waiting, Some("T1")));
    input.approvals.push(FlowApproval {
        seq: 60,
        session_id: Some("m1".into()),
        task_id: Some("id-T1".into()),
        approval_id: "ap-1".into(),
        tool: "Bash".into(),
        summary: "cargo test".into(),
        question: None,
        options: Vec::new(),
        created_at: 50_000,
    });
    input.incidents.push(IncidentRow {
        id: "inc-1".into(),
        task_id: "id-T1".into(),
        kind: "awaitingApproval".into(),
        priority: 1,
        since: 51_000,
        reason: "等待批准".into(),
    });
    // 等統筹指示不算需要關注。
    input
        .tasks
        .push(task("T2", Some("R2"), "running", Some("m2")));
    input.incidents.push(IncidentRow {
        id: "inc-2".into(),
        task_id: "id-T2".into(),
        kind: "awaitingInstruction".into(),
        priority: 10,
        since: 52_000,
        reason: "等待统筹指示".into(),
    });

    let snapshot = project(&input, NOW);
    let pending: Vec<_> = snapshot.waits.iter().filter(|w| w.user_pending).collect();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].id, "approval:ap-1");
    assert_eq!(pending[0].related, vec!["watchdog:inc-1".to_string()]);
    assert_eq!(snapshot.summary.user_pending.items, 1);
    assert_eq!(snapshot.summary.user_pending.targets, 1);
    assert_eq!(snapshot.summary.user_pending.unknown_targets, 0);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.attention, Attention::UserPending);
    assert_eq!(r1.wait_ids, vec!["approval:ap-1".to_string()]);
    assert_eq!(task_node(r1, "T1").state, NodeState::Waiting);
    assert_eq!(
        task_node(r1, "T1").wait_ids,
        vec!["approval:ap-1".to_string()]
    );
    assert_eq!(req(&snapshot, "R2").attention, Attention::Queued);
    assert_eq!(snapshot.summary.attention_requirements, 1);
    assert_eq!(snapshot.requirements[0].id, "R1");

    // 定位不看輸入權：有來源會話就給，指到那張卡的事件。第一步不給 `canAct`。
    assert_eq!(
        pending[0].action,
        Some(FlowAction::Locate {
            session_id: "m1".into(),
            seq: Some(60),
        })
    );
    let json = serde_json::to_value(&snapshot).unwrap();
    assert!(json["access"].get("canAct").is_none());
}

#[test]
fn rank_compares_requirement_numbers_not_strings() {
    let mut input = base();
    for id in ["R10", "R9", "R2", "需求"] {
        input.requirements.push(requirement(id, "open"));
    }
    let snapshot = project(&input, NOW);
    let ids: Vec<_> = snapshot
        .requirements
        .iter()
        .map(|r| r.id.as_str())
        .collect();
    assert_eq!(ids, vec!["R2", "R9", "R10", "需求"]);
    assert_eq!(snapshot.requirements[1].rank, (5, 9, "R9".into()));
}

#[test]
fn ended_requirements_are_limited_to_the_most_recent() {
    let mut input = base();
    for (id, finished) in [("R1", 3_000), ("R2", 5_000), ("R3", 4_000)] {
        let mut r = requirement(id, "done");
        r.finished_at = Some(finished);
        input.requirements.push(r);
    }
    input
        .batches
        .push(batch("B2", Some("R2"), "merged", 4_500, Some(4_600)));
    input.ended_limit = 2;
    let snapshot = project(&input, NOW);
    assert_eq!(snapshot.ended.count, 3);
    assert_eq!(snapshot.ended.limit, 2);
    let ids: Vec<_> = snapshot
        .ended
        .requirements
        .iter()
        .map(|r| r.id.as_str())
        .collect();
    assert_eq!(ids, vec!["R2", "R3"]);
    assert_eq!(snapshot.ended.requirements[0].merged[0].batch_id, "B2");
    assert!(snapshot.requirements.is_empty());
}

#[test]
fn digest_ignores_revision_and_time_but_follows_content() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.tasks.push(task("T1", Some("R1"), "pending", None));
    let first = project(&input, NOW);
    input.revision = 99;
    let second = project(&input, NOW + 5_000);
    assert_eq!(first.digest, second.digest);
    assert_ne!(first.revision, second.revision);
    input.tasks[0].status = "done".into();
    let third = project(&input, NOW);
    assert_ne!(first.digest, third.digest);
}

#[test]
fn read_failures_mark_the_snapshot_incomplete() {
    let mut input = base();
    input.failures = vec!["watchdogReadFailed", "membersReadFailed"];
    input.verify_unreadable = 2;
    let snapshot = project(&input, NOW);
    assert!(!snapshot.complete);
    let codes: Vec<_> = snapshot.gaps.iter().map(|g| (g.code, g.count)).collect();
    assert_eq!(
        codes,
        vec![
            ("membersReadFailed", 1),
            ("verifyRowUnreadable", 2),
            ("watchdogReadFailed", 1),
        ]
    );
}

/// 20 個需求、200 個任務：結果完整，附耗時（`cargo test … -- --nocapture` 看得到）。
#[test]
fn projects_twenty_requirements_and_two_hundred_tasks() {
    let mut input = base();
    leader(&mut input);
    input.verify_names = vec!["后端测试".into(), "Flutter 相关测试".into()];
    for r in 1..=20 {
        let rid = format!("R{r}");
        input.requirements.push(requirement(&rid, "open"));
        let bid = format!("B{r}");
        let integrating = (r % 3 == 0).then_some(NOW - 10_000);
        let status = if integrating.is_some() {
            "integrating"
        } else {
            "running"
        };
        input
            .batches
            .push(batch(&bid, Some(&rid), status, NOW - 20_000, integrating));
        for t in 0..10 {
            let code = format!("T{}", r * 100 + t);
            let session = format!("m{}", (r * 10 + t) % 12);
            let status = match t {
                0..=4 => "done",
                5 => "cancelled",
                6 => "running",
                7 => "pending",
                8 => "blocked",
                _ => "pending",
            };
            let mut item = task(&code, Some(&rid), status, Some(&session));
            item.batch_id = Some(bid.clone());
            item.created_at = 10_000 + (r * 100 + t) as u64;
            if t == 7 {
                item.queue_id = Some(format!("q-{code}"));
            }
            if t == 4 {
                item.rework_of = Some(format!("T{}", r * 100 + 3));
            }
            if t == 6 {
                input.attempts.push(written(&code, &session));
            }
            if t < 4 {
                let verdict = if t == 3 { "rework" } else { "pass" };
                input
                    .reviews
                    .push(review(&format!("rv-{code}"), &code, verdict, 20_000));
            }
            input.attempt_stats.push(FlowAttemptStats {
                task_id: item.id.clone(),
                attempts: 1 + (t % 2) as u32,
                retries: (t % 2) as u32,
                first_at: Some(11_000),
            });
            input.task_events.push(FlowTaskEvents {
                task_id: item.id.clone(),
                last_seq: (r * 100 + t) as i64,
                last_at: 30_000,
            });
            input.tasks.push(item);
        }
    }
    for m in 0..12 {
        input
            .members
            .push(member(&format!("m{m}"), FlowCli::Busy, None));
    }
    // 同時整合的批次都對到統筹最新要求的那一份快照（主分支上的同一次驗證）。
    input.verifies.push(job(
        "v-backend",
        "后端测试",
        "tree-main",
        "failed",
        "lead",
        NOW - 5_000,
        Some(NOW - 1_000),
    ));
    input.verifies.push(job(
        "v-flutter",
        "Flutter 相关测试",
        "tree-main",
        "passed",
        "lead",
        NOW - 5_000,
        Some(NOW - 900),
    ));

    let started = std::time::Instant::now();
    let snapshot = project(&input, NOW);
    let projected = started.elapsed();
    let bytes = serde_json::to_vec(&snapshot).unwrap();
    let serialized = started.elapsed();
    eprintln!(
        "20 个需求、200 个任务：投影 {:?}，含序列化 {:?}，{} 字节",
        projected,
        serialized,
        bytes.len()
    );

    assert!(snapshot.complete);
    assert_eq!(snapshot.requirements.len(), 20);
    let task_nodes: usize = snapshot
        .requirements
        .iter()
        .map(|r| {
            r.nodes
                .iter()
                .filter(|n| matches!(n, FlowNode::Task(_)))
                .count()
        })
        .sum();
    assert_eq!(task_nodes, 200);
    assert!(snapshot.requirements.iter().all(|r| r.counts.tasks == 10));
    let ids: HashSet<String> = snapshot
        .requirements
        .iter()
        .flat_map(|r| r.nodes.iter())
        .map(|n| match n {
            FlowNode::Task(t) => t.id.clone(),
            FlowNode::Review(v) => v.id.clone(),
            FlowNode::Verify(v) => v.id.clone(),
            FlowNode::Merge(m) => m.id.clone(),
            FlowNode::Step(step) => step.id.clone(),
        })
        .collect();
    let total: usize = snapshot.requirements.iter().map(|r| r.nodes.len()).sum();
    assert_eq!(ids.len(), total, "节点 ID 不能重复");
    // 每個需求一件受阻；整合中且驗證失敗的 R3、R6、R9… 排最前面，同級照編號的數字。
    assert_eq!(
        snapshot
            .waits
            .iter()
            .filter(|w| w.kind == "blocked")
            .count(),
        20
    );
    let head: Vec<_> = snapshot
        .requirements
        .iter()
        .take(7)
        .map(|r| (r.id.as_str(), r.attention))
        .collect();
    assert_eq!(
        head,
        vec![
            ("R3", Attention::Failed),
            ("R6", Attention::Failed),
            ("R9", Attention::Failed),
            ("R12", Attention::Failed),
            ("R15", Attention::Failed),
            ("R18", Attention::Failed),
            ("R1", Attention::Blocked),
        ]
    );
    assert_eq!(snapshot.summary.failures, 6);
    assert_eq!(snapshot.summary.attention_requirements, 20);
    assert!(projected < std::time::Duration::from_secs(2));
}

/// 快照裡所有節點的 ID（開放需求底下的各種節點與未歸屬的任務）。
fn snapshot_node_ids(snapshot: &FlowSnapshot) -> HashSet<String> {
    let mut ids: HashSet<String> = snapshot
        .requirements
        .iter()
        .flat_map(|r| r.nodes.iter())
        .map(|n| match n {
            FlowNode::Task(t) => t.id.clone(),
            FlowNode::Review(v) => v.id.clone(),
            FlowNode::Verify(v) => v.id.clone(),
            FlowNode::Merge(m) => m.id.clone(),
            FlowNode::Step(step) => step.id.clone(),
        })
        .collect();
    ids.extend(snapshot.unowned.nodes.iter().map(|n| n.id.clone()));
    ids
}

#[test]
fn requirement_with_every_task_ended_is_settled_not_undispatched() {
    let mut input = base();
    for id in ["R1", "R2", "R3"] {
        input.requirements.push(requirement(id, "open"));
    }
    input.requirements.push(requirement("R4", "done"));
    input
        .batches
        .push(batch("B1", Some("R1"), "merged", 9_000, Some(9_500)));
    for code in ["T1", "T2", "T3"] {
        let mut done = task(code, Some("R1"), "done", Some("m1"));
        done.batch_id = Some("B1".into());
        input.tasks.push(done);
    }
    input
        .tasks
        .push(task("T4", Some("R2"), "cancelled", Some("m1")));

    let snapshot = project(&input, NOW);
    // 派過、三個任務都完成、批次已合入，需求還開著：等關閉或交付。
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.attention, Attention::Settled);
    assert_eq!(r1.rank, (6, 1, "R1".into()));
    assert_eq!((r1.counts.open, r1.counts.done), (0, 3));
    assert_eq!(r1.stages.deliver.state, "done");
    // 只有已取消的任務、或沒有任務：才是未派發。
    assert_eq!(req(&snapshot, "R2").attention, Attention::Undispatched);
    assert_eq!(req(&snapshot, "R3").attention, Attention::Undispatched);
    // 排在未派發之後、已結束之前；不算需要關注。
    let ids: Vec<_> = snapshot
        .requirements
        .iter()
        .map(|r| r.id.as_str())
        .collect();
    assert_eq!(ids, vec!["R2", "R3", "R1"]);
    assert_eq!(snapshot.summary.attention_requirements, 0);
    assert_eq!(snapshot.ended.requirements[0].rank, (7, 4, "R4".into()));
    let json = serde_json::to_value(&snapshot).unwrap();
    assert_eq!(json["requirements"][2]["attention"], "settled");
}

#[test]
fn one_round_split_into_several_rework_tasks_is_one_rework() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "done"));
    input.tasks.push(task("T1", Some("R1"), "done", Some("m1")));
    input.reviews.push(review("rv-1", "T1", "rework", 21_000));
    // 同一輪拆成兩個返工任務。
    for code in ["T2", "T3"] {
        let mut split = task(code, Some("R1"), "done", Some("m1"));
        split.rework_of = Some("T1".into());
        input.tasks.push(split);
    }
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.rework.rounds, Some(2));
    assert_eq!((r1.rework.reworks, r1.rework.rework_tasks), (1, 2));
    assert_eq!((r1.counts.reworks, r1.counts.rework_tasks), (1, 2));
    let tips: Vec<_> = r1
        .branches
        .iter()
        .map(|b| (b.tip.as_str(), b.round))
        .collect();
    assert_eq!(tips, vec![("task:T2", Some(2)), ("task:T3", Some(2))]);

    // 其中一支再返工一次：第 3 輪、返工 2 次、返工任務 3 個。
    let mut again = task("T4", Some("R1"), "pending", None);
    again.rework_of = Some("T2".into());
    input.tasks.push(again);
    // 已結束的需求也照鏈的深度算。
    input.tasks.push(task("T5", Some("R2"), "done", Some("m1")));
    for code in ["T6", "T7"] {
        let mut split = task(code, Some("R2"), "done", Some("m1"));
        split.rework_of = Some("T5".into());
        input.tasks.push(split);
    }
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.rework.rounds, Some(3));
    assert_eq!((r1.rework.reworks, r1.rework.rework_tasks), (2, 3));
    let ended = &snapshot.ended.requirements[0];
    assert_eq!(ended.id, "R2");
    assert_eq!((ended.counts.reworks, ended.counts.rework_tasks), (1, 2));
}

#[test]
fn rework_links_point_only_at_nodes_in_the_snapshot() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "open"));
    input.requirements.push(requirement("R3", "done"));
    // 上一輪已結束而且沒有需求（不顯示）。
    input.tasks.push(task("T1", None, "done", Some("m1")));
    let mut t2 = task("T2", Some("R1"), "pending", None);
    t2.rework_of = Some("T1".into());
    input.tasks.push(t2);
    // 上一輪在已結束的需求裡（只算數量，沒有節點）。
    input.tasks.push(task("T3", Some("R3"), "done", Some("m1")));
    let mut t4 = task("T4", Some("R1"), "pending", None);
    t4.rework_of = Some("T3".into());
    input.tasks.push(t4);
    // 上一輪在另一個開放需求：節點在快照裡，照常指過去，審查節點也在。
    input.tasks.push(task("T5", Some("R2"), "done", Some("m1")));
    input.reviews.push(review("rv-5", "T5", "rework", 21_000));
    let mut t6 = task("T6", Some("R1"), "pending", None);
    t6.rework_of = Some("T5".into());
    input.tasks.push(t6);
    // 上一輪未歸屬（還沒結束、沒有需求）：節點在 `unowned`，它的審查不建節點。
    input.tasks.push(task("T7", None, "pending", None));
    input.reviews.push(review("rv-7", "T7", "rework", 22_000));
    let mut t8 = task("T8", Some("R1"), "pending", None);
    t8.rework_of = Some("T7".into());
    input.tasks.push(t8);

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let link = |code: &str| {
        let node = task_node(r1, code);
        (
            node.rework_of.clone(),
            node.rework_of_code.clone(),
            node.rework_source,
        )
    };
    assert_eq!(link("T2"), (None, Some("T1".into()), "outsideSnapshot"));
    assert_eq!(link("T4"), (None, Some("T3".into()), "outsideSnapshot"));
    assert_eq!(
        link("T6"),
        (Some("task:T5".into()), Some("T5".into()), "recorded")
    );
    assert_eq!(
        link("T8"),
        (Some("task:T7".into()), Some("T7".into()), "recorded")
    );
    // 輪次照整條鏈算，跟節點在不在快照裡無關。
    assert_eq!(task_node(r1, "T2").round, Some(2));
    // 分支的根、末端與路徑都只放快照裡有的節點。
    let ids = snapshot_node_ids(&snapshot);
    for branch in &r1.branches {
        assert!(ids.contains(&branch.root), "root {}", branch.root);
        assert!(ids.contains(&branch.tip), "tip {}", branch.tip);
        for id in &branch.path {
            assert!(ids.contains(id), "path {id}");
        }
    }
    let branch = |tip: &str| r1.branches.iter().find(|b| b.tip == tip).unwrap();
    assert_eq!(branch("task:T2").root, "task:T2");
    assert_eq!(branch("task:T2").path, vec!["task:T2".to_string()]);
    assert_eq!(branch("task:T4").root, "task:T4");
    assert_eq!(branch("task:T6").root, "task:T5");
    assert_eq!(
        branch("task:T6").path,
        vec![
            "task:T5".to_string(),
            "review:rv-5".into(),
            "task:T6".into()
        ]
    );
    assert_eq!(
        branch("task:T8").path,
        vec!["task:T7".to_string(), "task:T8".into()]
    );
    // 上一輪不在快照裡不是資料缺口。
    assert!(gap(&snapshot, "unknownReference").is_none());
}

// ───────────── 讀取層：以暫存資料庫跑 `load_flow_input` ─────────────

mod load {
    use super::*;
    use crate::teams::tests::temp_store;
    use std::time::{Duration, Instant};

    const BOOT: u64 = 1_700_000_000_000;

    fn exec(store: &Store, sql: &str) {
        store.0.lock().unwrap().execute_batch(sql).unwrap();
    }

    fn load(store: &Store, team: &str) -> FlowInput {
        let conn = store.0.lock().unwrap();
        load_flow_input(&conn, team, BOOT).unwrap()
    }

    /// 寫一筆團隊事件，回傳它的 seq。
    fn event(
        store: &Store,
        team: &str,
        kind: &str,
        session: Option<&str>,
        task: Option<&str>,
        payload: &str,
        at: u64,
    ) -> i64 {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![team, kind, session, task, payload, at as i64],
        )
        .unwrap();
        conn.last_insert_rowid()
    }

    #[test]
    fn attempt_kinds_live_attempts_and_watchdog_work_are_read_per_team() {
        let store = temp_store();
        exec(
            &store,
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at) VALUES
                 ('tk1', 'team', 'T1', 'm1', '执行中', 'running', 1, 1),
                 ('tk2', 'team', 'T2', 'm1', '已完成', 'done', 1, 1),
                 ('tk9', 'other', 'T9', 'm9', '别的团队', 'running', 1, 1);
             INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, write_state, confirmed_at) VALUES
                 ('a1', 'team', 'tk1', 'm1', 'q1', 'assign', 'd', 100, NULL, 'queued', NULL),
                 ('a2', 'team', 'tk1', 'm1', 'q2', 'retry', 'd', 200, 210, 'written', NULL),
                 ('a3', 'team', 'tk1', 'm1', 'q3', 'resend', 'd', 300, NULL, 'queued', NULL),
                 ('a4', 'team', 'tk1', 'm1', 'q4', 'queueRetry', 'd', 400, NULL, 'queued', NULL),
                 ('a5', 'team', 'tk1', 'm1', 'q5', 'resume', 'd', 500, NULL, 'queued', NULL),
                 ('a6', 'team', 'tk1', 'm1', 'q6', 'reassign', 'd', 600, 610, 'written', 620),
                 ('b1', 'team', 'tk2', 'm1', 'q7', 'assign', 'd', 50, 60, 'written', 70),
                 ('z1', 'other', 'tk9', 'm9', 'q9', 'retry', 'd', 10, 20, 'written', 30);
             INSERT INTO team_watchdog_work (attempt_id, team_id, turn_open, concluded_at) VALUES
                 ('a6', 'team', 1, NULL),
                 ('a2', 'team', 0, 800),
                 ('z1', 'other', 1, NULL);",
        );
        let input = load(&store, "team");
        assert!(input.failures.is_empty());
        let mut stats: Vec<_> = input
            .attempt_stats
            .iter()
            .map(|s| (s.task_id.as_str(), s.attempts, s.retries, s.first_at))
            .collect();
        stats.sort();
        // retry、resend、queueRetry、resume、reassign 都算重試；第一次照寫入時間，沒寫入的照排隊時間。
        assert_eq!(
            stats,
            vec![("tk1", 6, 5, Some(100)), ("tk2", 1, 0, Some(60))]
        );
        // 只讀進行中的任務的嘗試，接上看守的這一輪是否還開著。
        let live: Vec<_> = input
            .attempts
            .iter()
            .map(|a| (a.id.as_str(), a.turn_open, a.concluded_at))
            .collect();
        assert_eq!(
            live,
            vec![
                ("a1", false, None),
                ("a2", false, Some(800)),
                ("a3", false, None),
                ("a4", false, None),
                ("a5", false, None),
                ("a6", true, None),
            ]
        );
        let a6 = input.attempts.iter().find(|a| a.id == "a6").unwrap();
        assert_eq!((a6.written_at, a6.confirmed_at), (Some(610), Some(620)));
        assert!(input.tasks.iter().all(|t| t.id != "tk9"));
    }

    #[test]
    fn one_event_scan_finds_latest_blocked_report_task_events_and_open_approvals() {
        let store = temp_store();
        exec(
            &store,
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at) VALUES
                 ('tk3', 'team', 'T3', 'm1', '受阻', 'blocked', 1, 1),
                 ('tk4', 'team', 'T4', 'm1', '已解除', 'running', 1, 1),
                 ('tk8', 'other', 'T8', 'm9', '别的团队', 'blocked', 1, 1);",
        );
        let ev =
            |team: &str,
             kind: &str,
             session: Option<&str>,
             task: Option<&str>,
             payload: &str,
             at: u64| { event(&store, team, kind, session, task, payload, at) };
        ev(
            "team",
            "task_blocked",
            Some("m1"),
            Some("tk3"),
            r#"{"summary":"第一次"}"#,
            1_000,
        );
        ev(
            "team",
            "task_progress",
            Some("m1"),
            Some("tk3"),
            "{}",
            1_100,
        );
        ev(
            "team",
            "task_blocked",
            Some("m1"),
            Some("tk3"),
            r#"{"summary":"第二次"}"#,
            1_200,
        );
        // 已經不受阻的任務：它的受阻回報不算。
        ev(
            "team",
            "task_blocked",
            Some("m1"),
            Some("tk4"),
            r#"{"summary":"已解除"}"#,
            1_300,
        );
        ev(
            "other",
            "task_blocked",
            Some("m9"),
            Some("tk8"),
            r#"{"summary":"别的团队"}"#,
            1_400,
        );
        ev("team", "reply", Some("m1"), None, "{}", 1_500);
        let latest = ev(
            "team",
            "task_blocked",
            Some("m2"),
            Some("tk3"),
            r#"{"summary":"第三次"}"#,
            1_600,
        );
        // 審批卡：本後端啟動之前留下的、已收場的、內容讀不出來的、別的團隊的，都不算開著。
        ev(
            "team",
            "approval",
            Some("m1"),
            Some("tk4"),
            r#"{"approvalId":"ap-old","tool":"Bash"}"#,
            BOOT - 1,
        );
        let open = ev(
            "team",
            "approval",
            Some("m1"),
            Some("tk4"),
            r#"{"approvalId":"ap-open","tool":"Bash","summary":"cargo test"}"#,
            BOOT + 1,
        );
        ev(
            "team",
            "approval",
            Some("m1"),
            None,
            r#"{"approvalId":"ap-done","resolved":true}"#,
            BOOT + 2,
        );
        ev("team", "approval", Some("m1"), None, "not json", BOOT + 3);
        ev(
            "team",
            "approval",
            Some("m1"),
            None,
            r#"{"tool":"Bash"}"#,
            BOOT + 4,
        );
        let question = ev(
            "team",
            "approval",
            Some("lead"),
            None,
            r#"{"approvalId":"ap-q","tool":"AskUserQuestion","resolved":false,
                "questions":[{"question":"要吗？","options":[{"label":"要","description":"说明"},{"label":"不要"}]}]}"#,
            BOOT + 5,
        );
        ev(
            "other",
            "approval",
            Some("m9"),
            None,
            r#"{"approvalId":"ap-other"}"#,
            BOOT + 6,
        );

        let input = load(&store, "team");
        assert_eq!(input.last_seq, question);
        let reports: Vec<_> = input
            .blocked_reports
            .iter()
            .map(|r| {
                (
                    r.task_id.as_str(),
                    r.seq,
                    r.session_id.as_deref(),
                    r.summary.as_deref(),
                    r.at,
                )
            })
            .collect();
        assert_eq!(
            reports,
            vec![("tk3", latest, Some("m2"), Some("第三次"), 1_600)]
        );
        let events: Vec<_> = input
            .task_events
            .iter()
            .map(|e| (e.task_id.as_str(), e.last_seq, e.last_at))
            .collect();
        assert_eq!(
            events,
            vec![("tk3", latest, 1_600), ("tk4", open, BOOT + 1)]
        );
        let approvals: Vec<_> = input
            .approvals
            .iter()
            .map(|a| {
                (
                    a.approval_id.as_str(),
                    a.seq,
                    a.task_id.as_deref(),
                    a.tool.as_str(),
                )
            })
            .collect();
        assert_eq!(
            approvals,
            vec![
                ("ap-open", open, Some("tk4"), "Bash"),
                ("ap-q", question, None, "AskUserQuestion"),
            ]
        );
        let card = &input.approvals[1];
        assert_eq!(card.question.as_deref(), Some("要吗？"));
        assert_eq!(
            card.options,
            vec![
                FlowOption {
                    id: None,
                    label: "要".into(),
                    description: Some("说明".into())
                },
                FlowOption {
                    id: None,
                    label: "不要".into(),
                    description: None
                },
            ]
        );
    }

    #[test]
    fn watchdog_incidents_raise_blocked_and_merge_into_the_blocked_report_or_question() {
        let store = temp_store();
        exec(
            &store,
            "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at) VALUES
                 ('team', 'R1', '受阻', NULL, 'open', 1, 1, NULL),
                 ('team', 'R2', '没有进展', NULL, 'open', 1, 1, NULL),
                 ('team', 'R3', '提问', NULL, 'open', 1, 1, NULL);
             INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at, requirement_id) VALUES
                 ('tk3', 'team', 'T3', 'm1', '受阻', 'blocked', 1, 1, 'R1'),
                 ('tk5', 'team', 'T5', 'm2', '执行中', 'running', 1, 1, 'R2'),
                 ('tk6', 'team', 'T6', 'm3', '等回答', 'running', 1, 1, 'R3');
             INSERT INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, resolved_at, data) VALUES
                 ('inc-a', 'team', 'tk3', '', 'noProgress', 2000, NULL, '{\"reason\":\"没有进展\",\"sessionId\":\"m1\"}'),
                 ('inc-b', 'team', 'tk5', '', 'noConclusion', 2100, NULL, '{\"reason\":\"没有结论\",\"sessionId\":\"m2\"}'),
                 ('inc-c', 'team', 'tk6', '', 'awaitingAnswer', 2200, NULL, '{\"reason\":\"等待回答\",\"sessionId\":\"m3\"}'),
                 ('inc-d', 'team', 'tk5', '', 'noProgress', 1900, 2050, '{\"reason\":\"已解除\"}'),
                 ('inc-e', 'other', 'tk5', '', 'noProgress', 1900, NULL, '{\"reason\":\"别的团队\"}');",
        );
        event(
            &store,
            "team",
            "task_blocked",
            Some("m1"),
            Some("tk3"),
            r#"{"summary":"等接口"}"#,
            1_500,
        );
        event(
            &store,
            "team",
            "approval",
            Some("m3"),
            Some("tk6"),
            r#"{"approvalId":"ap-q","tool":"AskUserQuestion","questions":[{"question":"选哪个？","options":[]}]}"#,
            BOOT + 1,
        );

        let input = load(&store, "team");
        let mut incidents: Vec<_> = input.incidents.iter().map(|i| i.id.as_str()).collect();
        incidents.sort();
        assert_eq!(incidents, vec!["inc-a", "inc-b", "inc-c"]);
        let snapshot = project(&input, NOW);
        let wait = |id: &str| snapshot.waits.iter().find(|w| w.id == id).unwrap();
        // 受阻任務的看守事故併進受阻那一件；沒有受阻回報的看守事故自成一件，兩者都讓需求算受阻。
        assert_eq!(
            wait("blocked:T3").related,
            vec!["watchdog:inc-a".to_string()]
        );
        assert_eq!(wait("blocked:T3").reason.as_deref(), Some("等接口"));
        assert_eq!(req(&snapshot, "R1").attention, Attention::Blocked);
        assert_eq!(
            wait("watchdog:inc-b").watchdog_kind.as_deref(),
            Some("noConclusion")
        );
        assert_eq!(req(&snapshot, "R2").attention, Attention::Blocked);
        // 成員的提問卡吸收等回答的看守事故：只算一件等你處理的事。
        assert_eq!(
            wait("approval:ap-q").related,
            vec!["watchdog:inc-c".to_string()]
        );
        assert!(snapshot.waits.iter().all(|w| w.id != "watchdog:inc-c"));
        assert_eq!(snapshot.summary.user_pending.items, 1);
        // 定位不看輸入權：三件都給 locate。
        assert!(snapshot.waits.iter().all(|w| w.action.is_some()));
    }

    /// 合成資料：`tasks` 個任務，前 `blocked_tasks` 個受阻；前 `blocked_events` 筆事件是輪流落在受阻任務上的
    /// 受阻回報，其餘是進展。
    fn seed(
        store: &Store,
        tasks: usize,
        events: usize,
        blocked_events: usize,
        blocked_tasks: usize,
    ) {
        let mut conn = store.0.lock().unwrap();
        let tx = conn.transaction().unwrap();
        {
            let mut task = tx
                .prepare(
                    "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at)
                     VALUES (?1, 'team', ?2, 'm1', '任务', ?3, 1, 1)",
                )
                .unwrap();
            for i in 0..tasks {
                let status = if i < blocked_tasks {
                    "blocked"
                } else {
                    "running"
                };
                task.execute(params![format!("tk{i}"), format!("T{i}"), status])
                    .unwrap();
            }
            let mut event = tx
                .prepare(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES ('team', ?1, 'm1', ?2, ?3, ?4)",
                )
                .unwrap();
            for i in 0..events {
                let (kind, task, payload) = if i < blocked_events {
                    ("task_blocked", i % blocked_tasks, r#"{"summary":"等接口"}"#)
                } else {
                    ("task_progress", i % tasks, r#"{"text":"进展"}"#)
                };
                event
                    .execute(params![
                        kind,
                        format!("tk{task}"),
                        payload,
                        1_000 + i as i64
                    ])
                    .unwrap();
            }
        }
        tx.commit().unwrap();
    }

    fn timed(store: &Store) -> (FlowInput, Duration) {
        let start = Instant::now();
        let input = load(store, "team");
        (input, start.elapsed())
    }

    /// 2.5 萬筆事件、254 筆受阻回報。原本的關聯子查詢在這個規模約 1.5 秒（且持有全域資料庫鎖），現在只掃一次事件。
    #[test]
    fn blocked_reports_stay_fast_with_many_events() {
        let store = temp_store();
        seed(&store, 800, 25_400, 254, 254);
        let (input, elapsed) = timed(&store);
        eprintln!("load_flow_input：25400 筆事件、254 筆受阻，{elapsed:?}");
        assert_eq!(input.blocked_reports.len(), 254);
        assert_eq!(input.task_events.len(), 800);
        assert!(
            elapsed < Duration::from_millis(1_000),
            "读取 25400 笔事件用了 {elapsed:?}"
        );
    }

    /// 量測用（`cargo test … -- --ignored --nocapture`）：10 萬筆事件、約 1000 筆受阻回報。
    #[test]
    #[ignore]
    fn blocked_reports_at_a_hundred_thousand_events() {
        let store = temp_store();
        seed(&store, 800, 101_400, 1_000, 254);
        let (input, elapsed) = timed(&store);
        eprintln!("load_flow_input：101400 筆事件、1000 筆受阻回報（254 個受阻任務），{elapsed:?}");
        assert_eq!(input.blocked_reports.len(), 254);
        let start = Instant::now();
        let snapshot = project(&input, NOW);
        eprintln!(
            "project：{:?}，等待 {} 件",
            start.elapsed(),
            snapshot.waits.len()
        );
    }
}

// ───────────────────────── 驗證的批次與輪次、交付記錄 ─────────────────────────

/// 帶批次的驗證記錄（`team verify --batch`）。
fn tagged(mut job: FlowVerify, batch: &str, round: u64) -> FlowVerify {
    job.batches.insert(batch.into(), round);
    job
}

fn delivery(id: &str, req: &str, batch: Option<&str>, kind: &str, at: u64) -> DeliveryRow {
    DeliveryRow {
        id: id.into(),
        requirement_id: req.into(),
        batch_id: batch.map(Into::into),
        kind: kind.into(),
        reference: format!("v-{id}"),
        note: None,
        created_by: Some("lead".into()),
        created_at: at,
    }
}

#[test]
fn batch_round_counts_only_this_round_and_lists_the_rest_as_history() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    leader(&mut input);
    input.verify_names = vec!["后端测试".into(), "前端测试".into()];
    let mut b1 = batch(
        "B1",
        Some("R1"),
        "integrating",
        NOW - 9_000,
        Some(NOW - 1_000),
    );
    b1.integration_round = 2;
    input.batches.push(b1);
    let at = |offset: u64| NOW - offset;
    // 上一輪通過的同一份程序：沒有在這一輪再要求，只算歷史。
    input.verifies.push(tagged(
        job(
            "v1",
            "后端测试",
            "tree-a",
            "passed",
            "lead",
            at(5_000),
            Some(at(4_900)),
        ),
        "B1",
        1,
    ));
    // 這一輪：後端先失敗、重跑通過（同名只看最晚的一次），前端通過。
    input.verifies.push(tagged(
        job(
            "v2",
            "后端测试",
            "tree-b",
            "failed",
            "lead",
            at(800),
            Some(at(750)),
        ),
        "B1",
        2,
    ));
    input.verifies.push(tagged(
        job(
            "v3",
            "后端测试",
            "tree-b",
            "passed",
            "lead",
            at(600),
            Some(at(550)),
        ),
        "B1",
        2,
    ));
    input.verifies.push(tagged(
        job(
            "v4",
            "前端测试",
            "tree-b",
            "passed",
            "lead",
            at(700),
            Some(at(650)),
        ),
        "B1",
        2,
    ));
    // 統筹之後沒帶批次的要求：這批有本輪記錄，不看時間窗。
    input.verifies.push(job(
        "v5",
        "后端测试",
        "tree-c",
        "failed",
        "lead",
        at(300),
        Some(at(250)),
    ));

    let snapshot = project(&input, NOW);
    assert_eq!(snapshot.capabilities.verify_match, "batchRound");
    let r1 = req(&snapshot, "R1");
    let verify = r1.batches[0].verify.as_ref().unwrap();
    assert_eq!(
        (verify.state, verify.match_rule, verify.round),
        ("passed", "batchRound", Some(2))
    );
    assert_eq!(verify.snapshot.as_deref(), Some("tree-b"));
    assert_eq!((verify.passed, verify.total, verify.failed), (2, 2, 0));
    let mut nodes = verify.nodes.clone();
    nodes.sort();
    assert_eq!(
        nodes,
        vec!["verify:B1:v3".to_string(), "verify:B1:v4".to_string()]
    );
    for node in &r1.nodes {
        if let FlowNode::Verify(node) = node {
            assert_eq!((node.match_rule, node.round), ("batchRound", Some(2)));
        }
    }
    let history: Vec<(&str, u64)> = verify
        .history
        .iter()
        .map(|item| (item.job_id.as_str(), item.round))
        .collect();
    assert_eq!(history, vec![("v2", 2), ("v1", 1)]);
    assert_eq!(r1.stages.verify.state, "passed");
    let json = serde_json::to_value(verify).unwrap();
    assert_eq!(json["match"], "batchRound");
    assert_eq!(json["round"], 2);
    assert_eq!(json["history"][1]["endedAt"], at(4_900));

    // 再轉入整合（第 3 輪）：上一輪的都成了歷史，這一輪還沒要求是「未开始」。
    input.batches[0].integration_round = 3;
    input.verifies.pop();
    let snapshot = project(&input, NOW);
    let verify = req(&snapshot, "R1").batches[0].verify.clone().unwrap();
    assert_eq!(
        (verify.state, verify.match_rule, verify.round),
        ("notStarted", "batchRound", Some(3))
    );
    assert!(verify.nodes.is_empty());
    assert_eq!(verify.history.len(), 4);
    assert_eq!(verify.history[0].round, 2);
}

#[test]
fn batch_round_falls_back_to_untagged_requests_and_ignores_other_batches() {
    let mut input = base();
    for id in ["R1", "R2"] {
        input.requirements.push(requirement(id, "open"));
    }
    leader(&mut input);
    input.verify_names = vec!["后端测试".into()];
    let mut b1 = batch(
        "B1",
        Some("R1"),
        "integrating",
        NOW - 9_000,
        Some(NOW - 1_000),
    );
    b1.integration_round = 3;
    input.batches.push(b1);
    input.batches.push(batch(
        "B2",
        Some("R2"),
        "integrating",
        NOW - 9_000,
        Some(NOW - 1_000),
    ));
    input.verifies.push(tagged(
        job(
            "v1",
            "后端测试",
            "tree-a",
            "passed",
            "lead",
            NOW - 2_000,
            Some(NOW - 1_900),
        ),
        "B1",
        2,
    ));
    // 這一輪統筹忘了帶 --batch：照時間窗認得，節點寫明是時間窗比上的。
    input.verifies.push(job(
        "v2",
        "后端测试",
        "tree-b",
        "passed",
        "lead",
        NOW - 500,
        Some(NOW - 400),
    ));
    // 明確帶了 B3 的記錄不算 B1、B2 的。
    input.verifies.push(tagged(
        job(
            "v3",
            "后端测试",
            "tree-x",
            "failed",
            "lead",
            NOW - 300,
            Some(NOW - 200),
        ),
        "B3",
        1,
    ));

    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let verify = r1.batches[0].verify.as_ref().unwrap();
    assert_eq!(
        (verify.state, verify.match_rule, verify.round),
        ("passed", "batchRound", Some(3))
    );
    assert_eq!(verify.nodes, vec!["verify:B1:v2".to_string()]);
    assert_eq!(verify.history.len(), 1);
    assert_eq!(verify.history[0].job_id, "v1");
    let node = r1
        .nodes
        .iter()
        .find_map(|node| match node {
            FlowNode::Verify(node) => Some(node),
            _ => None,
        })
        .unwrap();
    assert_eq!((node.match_rule, node.round), ("integratingWindow", None));
    let json = serde_json::to_value(node).unwrap();
    assert!(json.get("round").is_none(), "{json}");

    // B2 沒有帶批次的記錄：照時間窗，只看沒帶批次的 v2，不帶 round、history。
    let r2 = req(&snapshot, "R2");
    let verify = r2.batches[0].verify.as_ref().unwrap();
    assert_eq!(
        (verify.state, verify.match_rule, verify.round),
        ("passed", "integratingWindow", None)
    );
    assert_eq!(verify.nodes, vec!["verify:B2:v2".to_string()]);
    let json = serde_json::to_value(verify).unwrap();
    assert!(
        json.get("round").is_none() && json.get("history").is_none(),
        "{json}"
    );
}

#[test]
fn batch_round_whose_records_were_cleared_is_expired_not_unverified() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    leader(&mut input);
    let mut b1 = batch(
        "B1",
        Some("R1"),
        "integrating",
        NOW - 10 * DAY_MS,
        Some(NOW - 8 * DAY_MS),
    );
    b1.integration_round = 2;
    input.batches.push(b1);
    input.verifies.push(tagged(
        job(
            "v1",
            "后端测试",
            "tree-a",
            "passed",
            "lead",
            NOW - 9 * DAY_MS,
            Some(NOW - 9 * DAY_MS + 1),
        ),
        "B1",
        1,
    ));
    let snapshot = project(&input, NOW);
    let verify = req(&snapshot, "R1").batches[0].verify.clone().unwrap();
    assert_eq!(
        (verify.state, verify.match_rule, verify.round),
        ("expired", "batchRound", Some(2))
    );
    assert_eq!(verify.history.len(), 1);
    assert_eq!(
        gap(&snapshot, "verifyRecordExpired").unwrap().nodes,
        vec!["batch:B1".to_string()]
    );
}

#[test]
fn teams_without_round_or_delivery_records_keep_the_same_snapshot() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    leader(&mut input);
    input.verify_names = vec!["后端测试".into()];
    input.batches.push(batch(
        "B1",
        Some("R1"),
        "integrating",
        NOW - 9_000,
        Some(NOW - 1_000),
    ));
    input.verifies.push(job(
        "v1",
        "后端测试",
        "tree-a",
        "passed",
        "lead",
        NOW - 500,
        Some(NOW - 400),
    ));
    let before = project(&input, NOW);
    // 輪次只在有帶批次的驗證時出現：沒有帶批次的記錄時，輪次變了快照也不變。
    input.batches[0].integration_round = 4;
    let after = project(&input, NOW);
    assert_eq!(before.digest, after.digest);
    assert_eq!(before.capabilities, FlowCapabilities::first_step());
    let json = serde_json::to_value(&after).unwrap();
    let verify = &json["requirements"][0]["batches"][0]["verify"];
    assert_eq!(verify["match"], "integratingWindow");
    assert!(verify.get("round").is_none() && verify.get("history").is_none());
    assert!(json["requirements"][0].get("milestones").is_none());
    assert_eq!(json["deliveries"], json!([]));
    assert_eq!(json["capabilities"]["deliveryRecords"], false);
}

#[test]
fn deliveries_split_task_completion_merge_close_and_delivery() {
    let mut input = base();
    for (id, status) in [
        ("R1", "open"),
        ("R2", "done"),
        ("R3", "open"),
        ("R4", "cancelled"),
        ("R5", "open"),
        ("R6", "open"),
    ] {
        input.requirements.push(requirement(id, status));
    }
    leader(&mut input);
    // R1：任務完成、批次合入、有發布記錄，需求還開著。
    let mut done = task("T1", Some("R1"), "done", Some("m1"));
    done.finished_at = Some(3_000);
    input.tasks.push(done);
    input
        .tasks
        .push(task("T2", Some("R1"), "cancelled", Some("m1")));
    let mut merged = batch("B1", Some("R1"), "merged", 1_000, Some(2_000));
    merged.ended_at = Some(4_000);
    input.batches.push(merged);
    // R3：批次還在開發中；R6：已合入、沒有交付記錄。
    input
        .batches
        .push(batch("B3", Some("R3"), "running", 1_000, None));
    input
        .tasks
        .push(task("T3", Some("R3"), "running", Some("m3")));
    input
        .batches
        .push(batch("B6", Some("R6"), "merged", 1_000, Some(2_000)));

    let without = project(&input, NOW);
    assert!(!without.capabilities.delivery_records);
    assert!(without.requirements.iter().all(|r| r.milestones.is_none()));
    assert!(without
        .ended
        .requirements
        .iter()
        .all(|r| r.milestones.is_none()));

    input
        .deliveries
        .push(delivery("DL1", "R1", Some("B1"), "released", 5_000));
    input
        .deliveries
        .push(delivery("DL2", "R1", None, "accepted", 6_000));
    let snapshot = project(&input, NOW);
    assert!(snapshot.capabilities.delivery_records);
    assert_ne!(snapshot.digest, without.digest);
    let json = serde_json::to_value(&snapshot).unwrap();
    assert_eq!(
        json["deliveries"][0],
        json!({"id": "DL1", "requirementId": "R1", "batchId": "B1", "kind": "released",
               "ref": "v-DL1", "note": null, "createdBy": "lead", "createdAt": 5_000})
    );

    let r1 = req(&snapshot, "R1").milestones.clone().unwrap();
    assert_eq!(
        (r1.tasks.state, r1.tasks.done, r1.tasks.total, r1.tasks.at),
        ("done", 1, 1, Some(3_000))
    );
    assert_eq!(
        (r1.merged.state, r1.merged.batches.clone(), r1.merged.at),
        ("done", vec!["B1".to_string()], Some(4_000))
    );
    assert_eq!((r1.closed.state.as_str(), r1.closed.at), ("open", None));
    assert_eq!(
        (
            r1.delivered.state,
            r1.delivered.records.clone(),
            r1.delivered.at
        ),
        (
            "recorded",
            vec!["DL1".to_string(), "DL2".to_string()],
            Some(6_000)
        )
    );
    let r3 = req(&snapshot, "R3").milestones.clone().unwrap();
    assert_eq!(
        (r3.tasks.state, r3.merged.state, r3.delivered.state),
        ("open", "notStarted", "notStarted")
    );
    let r5 = req(&snapshot, "R5").milestones.clone().unwrap();
    assert_eq!(
        (r5.tasks.state, r5.merged.state, r5.delivered.state),
        ("none", "notRecorded", "notStarted")
    );
    // 已合入、沒有交付記錄：「未记录交付」。
    let r6 = req(&snapshot, "R6").milestones.clone().unwrap();
    assert_eq!(
        (r6.merged.state, r6.delivered.state),
        ("done", "notRecorded")
    );
    let ended = |id: &str| {
        snapshot
            .ended
            .requirements
            .iter()
            .find(|r| r.id == id)
            .and_then(|r| r.milestones.clone())
            .unwrap()
    };
    let r2 = ended("R2");
    assert_eq!(
        (r2.closed.state.as_str(), r2.closed.at, r2.delivered.state),
        ("done", Some(2_000), "notRecorded")
    );
    assert_eq!(ended("R4").delivered.state, "notApplicable");
}

#[test]
fn requirement_and_batch_updates_count_toward_the_requirement_last_event() {
    let mut input = base();
    for id in ["R1", "R2"] {
        input.requirements.push(requirement(id, "open"));
    }
    input
        .batches
        .push(batch("B1", Some("R1"), "integrating", 1_000, Some(2_000)));
    input
        .tasks
        .push(task("T1", Some("R1"), "running", Some("m1")));
    input.task_events.push(FlowTaskEvents {
        task_id: "id-T1".into(),
        last_seq: 110,
        last_at: 9_000,
    });
    let before = project(&input, NOW);
    assert_eq!(req(&before, "R1").last_event_seq, Some(110));
    assert_eq!(req(&before, "R2").last_event_seq, None);

    input.requirement_events.insert("R2".into(), (120, 9_500));
    input.batch_events.insert("B1".into(), (130, 9_800));
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(
        (r1.last_event_seq, r1.last_event_at),
        (Some(130), Some(9_800))
    );
    let r2 = req(&snapshot, "R2");
    assert_eq!(
        (r2.last_event_seq, r2.last_event_at),
        (Some(120), Some(9_500))
    );
}
