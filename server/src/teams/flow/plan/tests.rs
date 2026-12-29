//! 統筹記下的階段、計畫步驟與依賴的投影測試：直接餵資料列。

use super::super::tests::{
    add_running, base, batch, gap, leader, req, requirement, review, task, task_node, NOW,
};
use super::*;

fn staged(mut task: FlowTask, stage: &str, name: Option<&str>) -> FlowTask {
    task.stage = Some(stage.into());
    task.stage_name = name.map(Into::into);
    task
}

fn step(
    id: &str,
    req: &str,
    stage: &str,
    state: &str,
    name: Option<&str>,
    task: Option<&str>,
) -> StepRow {
    StepRow {
        id: id.into(),
        requirement_id: req.into(),
        stage: stage.into(),
        name: name.map(Into::into),
        state: state.into(),
        task_code: task.map(Into::into),
        created_by: Some("lead".into()),
        created_at: 40_000,
        updated_at: 40_000,
    }
}

fn dep(id: &str, before: &str, after: &str, when: &str) -> DependencyRow {
    DependencyRow {
        id: id.into(),
        before_ref: before.into(),
        after_ref: after.into(),
        kind: "requires".into(),
        when_cond: when.into(),
        created_by: Some("lead".into()),
        created_at: 50_000,
        removed_at: None,
    }
}

fn step_node<'a>(requirement: &'a FlowRequirement, id: &str) -> &'a StepNode {
    requirement
        .nodes
        .iter()
        .find_map(|node| match node {
            FlowNode::Step(s) if s.step_id == id => Some(s),
            _ => None,
        })
        .unwrap_or_else(|| panic!("需求 {} 没有步骤 {id}", requirement.id))
}

fn dependency<'a>(snapshot: &'a FlowSnapshot, id: &str) -> &'a FlowDependency {
    snapshot
        .dependencies
        .iter()
        .find(|d| d.id == id)
        .unwrap_or_else(|| panic!("没有依赖 {id}"))
}

#[test]
fn column_state_rules() {
    use NodeState::*;
    assert_eq!(explicit_state(&[]), None);
    assert_eq!(explicit_state(&[Done, Queued, Planned]), Some("queued"));
    assert_eq!(explicit_state(&[Planned, Done, Cancelled]), Some("partial"));
    assert_eq!(explicit_state(&[Planned, Cancelled]), Some("planned"));
    assert_eq!(explicit_state(&[Done, NotApplicable]), Some("done"));
    assert_eq!(
        explicit_state(&[NotApplicable, Cancelled]),
        Some("notApplicable")
    );
    assert_eq!(explicit_state(&[Cancelled]), Some("cancelled"));
    // 推得的是未記錄或沒有：用明確項目。
    assert_eq!(combine_derived("notRecorded", Some("planned")), "planned");
    assert_eq!(combine_derived("none", Some("done")), "done");
    assert_eq!(combine_derived("notRecorded", None), "notRecorded");
    // 明確項目進行中：推得的不是失敗、返工、中斷、進行中時讓位。
    assert_eq!(combine_derived("done", Some("running")), "running");
    assert_eq!(combine_derived("passed", Some("queued")), "queued");
    assert_eq!(combine_derived("pending", Some("assigned")), "assigned");
    assert_eq!(combine_derived("rework", Some("running")), "rework");
    assert_eq!(combine_derived("failed", Some("queued")), "failed");
    assert_eq!(
        combine_derived("interrupted", Some("running")),
        "interrupted"
    );
    assert_eq!(combine_derived("running", Some("waiting")), "running");
    // 其餘照推得的。
    assert_eq!(combine_derived("passed", Some("planned")), "passed");
    assert_eq!(combine_derived("partial", Some("done")), "partial");
}

/// 有明確階段的需求：任務與步驟放在記的那一欄，沒記的照舊放「其他」。
fn staged_input() -> FlowInput {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    add_running(&mut input, "T1", "R1", "dev");
    let t1 = input.tasks.pop().unwrap();
    input.tasks.push(staged(t1, "develop", None));
    input
        .tasks
        .push(task("T2", Some("R1"), "done", Some("dev")));
    input.tasks.push(staged(
        task("T3", Some("R1"), "done", Some("rev")),
        "review",
        None,
    ));
    input.tasks.push(staged(
        task("T4", Some("R1"), "done", Some("dev")),
        "plan",
        Some("调研"),
    ));
    input.steps = vec![
        step("S1", "R1", "plan", "planned", Some("方案评审"), None),
        step("S2", "R1", "verify", "planned", Some("安装测试"), None),
        step("S3", "R1", "deliver", "skipped", None, None),
        step("S4", "R1", "develop", "planned", Some("接口"), Some("T1")),
        step("S5", "R1", "develop", "cancelled", Some("放弃的方案"), None),
    ];
    input
}

#[test]
fn explicit_stages_place_tasks_and_steps_in_their_columns() {
    let snapshot = project(&staged_input(), NOW);
    assert_eq!(snapshot.capabilities.stages, "explicit");
    assert!(!snapshot.capabilities.explicit_dependencies);
    let r1 = req(&snapshot, "R1");

    let t1 = task_node(r1, "T1");
    assert_eq!((t1.stage, t1.stage_source), ("develop", "explicit"));
    let t2 = task_node(r1, "T2");
    assert_eq!((t2.stage, t2.stage_source), ("other", "notRecorded"));
    let t4 = task_node(r1, "T4");
    assert_eq!(t4.stage, "plan");
    assert_eq!(t4.stage_name.as_deref(), Some("调研"));
    // 只有沒記階段的任務算 stageNotRecorded。
    let not_recorded = gap(&snapshot, "stageNotRecorded").unwrap();
    assert_eq!(not_recorded.count, 1);
    assert_eq!(not_recorded.nodes, ["task:T2"]);

    let stages = &r1.stages;
    // 方案：已完成的任務加上計畫中的步驟。
    assert_eq!(stages.plan.nodes, ["task:T4", "step:S1"]);
    assert_eq!(stages.plan.state, "partial");
    // 開發：步驟接到同一欄的任務時只列任務；已取消的步驟不列。
    assert_eq!(stages.develop.nodes, ["task:T1"]);
    assert_eq!(stages.develop.state, "running");
    // 審查：沒有審查記錄；已結束的審查任務不算明確項目，所以照舊是未記錄（不會變成「全部通过」）。
    assert_eq!(stages.review.nodes, ["task:T3"]);
    assert_eq!(stages.review.state, "notRecorded");
    // 記成開發的 T1 與沒記的 T2 是分支；記成方案、審查的不是。
    let tips: Vec<&str> = r1.branches.iter().map(|b| b.tip.as_str()).collect();
    assert_eq!(tips, ["task:T1", "task:T2"]);
    assert_eq!(stages.review.not_reviewed, Some(2));
    // 整合驗證：沒有批次，用計畫中的步驟；交付：記了不適用。
    assert_eq!(stages.verify.nodes, ["step:S2"]);
    assert_eq!(stages.verify.state, "planned");
    assert_eq!(stages.deliver.nodes, ["step:S3"]);
    assert_eq!(stages.deliver.state, "notApplicable");
    assert_eq!(stages.other.nodes, ["task:T2"]);
    assert_eq!(stages.other.state, "done");

    // 下一步：計畫中的步驟照階段排（方案在整合驗證前面）。
    assert_eq!(r1.next, ["step:S1", "step:S2"]);
    // 步驟節點排在其他節點後面，照編號，含已取消的。
    let steps: Vec<&str> = r1
        .nodes
        .iter()
        .filter_map(|node| match node {
            FlowNode::Step(s) => Some(s.id.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(
        steps,
        ["step:S1", "step:S2", "step:S3", "step:S4", "step:S5"]
    );
    assert!(matches!(r1.nodes.last(), Some(FlowNode::Step(_))));
    let s4 = step_node(r1, "S4");
    assert_eq!(s4.state, NodeState::Running);
    assert_eq!(s4.state_reason, Some("task"));
    assert_eq!(s4.task_code.as_deref(), Some("T1"));
    assert_eq!(s4.task_node.as_deref(), Some("task:T1"));
    assert_eq!(s4.status, "planned");
    assert_eq!(step_node(r1, "S3").state, NodeState::NotApplicable);
    assert_eq!(step_node(r1, "S3").name, None);
    assert_eq!(step_node(r1, "S5").state, NodeState::Cancelled);

    let json = serde_json::to_value(&snapshot).unwrap();
    let node = json["requirements"][0]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == "step:S2")
        .unwrap()
        .clone();
    assert_eq!(
        node,
        json!({
            "id": "step:S2", "kind": "step", "stepId": "S2", "requirementId": "R1",
            "stage": "verify", "stageSource": "explicit", "name": "安装测试",
            "state": "planned", "stateReason": null, "status": "planned",
            "taskCode": null, "taskNode": null,
            "createdBy": "lead", "createdAt": 40_000, "updatedAt": 40_000
        })
    );
    assert_eq!(
        json["requirements"][0]["next"],
        json!(["step:S1", "step:S2"])
    );
    assert_eq!(
        json["requirements"][0]["stages"]["deliver"]["state"],
        "notApplicable"
    );
}

#[test]
fn derived_review_gives_way_only_to_work_in_progress() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input
        .tasks
        .push(task("T1", Some("R1"), "done", Some("dev")));
    input.reviews.push(review("rv1", "T1", "pass", 30_000));
    // 審查欄有進行中的審查任務：推得的是「全部通过」也讓位給進行中。
    add_running(&mut input, "T2", "R1", "rev");
    let t2 = input.tasks.pop().unwrap();
    input.tasks.push(staged(t2, "review", Some("复审")));
    let snapshot = project(&input, NOW);
    let review_stage = &req(&snapshot, "R1").stages.review;
    assert_eq!(review_stage.state, "running");
    assert_eq!(review_stage.nodes, ["review:rv1", "task:T2"]);
    // 推得的計數不含明確項目。
    assert_eq!(
        (
            review_stage.passed,
            review_stage.rework,
            review_stage.not_reviewed
        ),
        (Some(1), Some(0), Some(0))
    );

    // 推得的是返工：照舊是返工。
    input.reviews[0].verdict = "rework".into();
    let snapshot = project(&input, NOW);
    assert_eq!(req(&snapshot, "R1").stages.review.state, "rework");

    // 審查任務做完、還沒記審查結果：審查欄照推得的「返工」，不會變成完成。
    input.tasks[1].status = "done".into();
    let snapshot = project(&input, NOW);
    assert_eq!(req(&snapshot, "R1").stages.review.state, "rework");
}

#[test]
fn step_state_follows_the_task_and_its_rework() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "done"));
    // T1 做完了，返工 T2 還在做；T3 與它的返工 T4 都取消了。
    input
        .tasks
        .push(task("T1", Some("R1"), "done", Some("dev")));
    add_running(&mut input, "T2", "R1", "dev");
    input.tasks.last_mut().unwrap().rework_of = Some("T1".into());
    input
        .tasks
        .push(task("T3", Some("R1"), "cancelled", Some("dev")));
    let mut t4 = task("T4", Some("R1"), "cancelled", Some("dev"));
    t4.rework_of = Some("T3".into());
    input.tasks.push(t4);
    input
        .tasks
        .push(task("T5", Some("R2"), "done", Some("dev")));
    input.steps = vec![
        // 記錄是已完成，但接到的任務的返工還在做：以任務為準。
        step("S1", "R1", "develop", "done", Some("接口"), Some("t1")),
        step("S2", "R1", "verify", "planned", Some("安装"), Some("T99")),
        step("S3", "R1", "develop", "planned", Some("界面"), Some("T3")),
        step("S4", "R1", "deliver", "done", Some("发布说明"), None),
        // 接到的任務在已結束的需求裡：照任務狀態算，沒有節點可連。
        step("S5", "R1", "review", "planned", Some("复核"), Some("T5")),
        // 需求已結束的步驟不回。
        step("S6", "R2", "plan", "planned", Some("旧方案"), None),
    ];
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    let s1 = step_node(r1, "S1");
    assert_eq!(
        (s1.state, s1.state_reason),
        (NodeState::Running, Some("task"))
    );
    assert_eq!(s1.task_code.as_deref(), Some("T1"));
    let s2 = step_node(r1, "S2");
    assert_eq!(
        (
            s2.state,
            s2.state_reason,
            s2.task_code.as_deref(),
            s2.task_node.as_deref()
        ),
        (NodeState::Unknown, Some("taskUnknown"), None, None)
    );
    assert_eq!(step_node(r1, "S3").state, NodeState::Cancelled);
    assert_eq!(step_node(r1, "S4").state, NodeState::Done);
    let s5 = step_node(r1, "S5");
    assert_eq!((s5.state, s5.task_node.as_deref()), (NodeState::Done, None));
    assert!(r1
        .nodes
        .iter()
        .all(|n| !matches!(n, FlowNode::Step(s) if s.step_id == "S6")));
    // 找不到接到的任務：計入 unknownReference，只寫節點與欄位。
    let unknown = gap(&snapshot, "unknownReference").unwrap();
    assert_eq!(unknown.count, 1);
    assert_eq!(unknown.refs[0].node, "step:S2");
    assert_eq!(unknown.refs[0].field, "taskCode");
    // 沒有計畫中的步驟：省略「下一步」。
    assert!(r1.next.is_empty());
    let json = serde_json::to_value(&snapshot).unwrap();
    assert!(json["requirements"][0].get("next").is_none());
}

#[test]
fn dependencies_report_each_condition_and_wait_separately() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "done"));
    input.requirements.push(requirement("R3", "cancelled"));
    input.requirements.push(requirement("R4", "open"));
    input
        .batches
        .push(batch("B1", Some("R1"), "merged", 1_000, None));
    // T1：做完、審查通過、批次已合入。
    let mut t1 = task("T1", Some("R1"), "done", Some("dev"));
    t1.batch_id = Some("B1".into());
    input.tasks.push(t1);
    input.reviews.push(review("rv1", "T1", "pass", 30_000));
    // T2 做完了，返工 T3 還在做。
    input
        .tasks
        .push(task("T2", Some("R1"), "done", Some("dev")));
    add_running(&mut input, "T3", "R1", "dev");
    input.tasks.last_mut().unwrap().rework_of = Some("T2".into());
    input
        .tasks
        .push(task("T4", Some("R1"), "cancelled", Some("dev")));
    input.tasks.push(task("T6", Some("R1"), "pending", None));
    // 以需求為前置時，後續放在別的需求（等自己所屬的需求見下一個測試）。
    input.tasks.push(task("T8", Some("R4"), "pending", None));
    // 已結束的需求裡的任務：在團隊裡，但不在快照裡。
    input
        .tasks
        .push(task("T7", Some("R2"), "done", Some("dev")));
    input.steps = vec![
        step("S1", "R1", "verify", "skipped", None, None),
        step("S2", "R1", "plan", "planned", Some("方案"), None),
        step("S3", "R1", "plan", "cancelled", Some("旧方案"), None),
        step("S4", "R1", "deliver", "done", Some("发布说明"), None),
    ];
    input.dependencies = vec![
        // 同一個後續 T6 有兩筆依賴：只滿足一筆時另一筆照舊是 false。
        dep("L1", "task:T1", "task:T6", "done"),
        dep("L2", "task:T2", "task:T6", "done"),
        dep("L3", "task:T1", "step:S2", "passed"),
        dep("L4", "task:T1", "requirement:R1", "merged"),
        dep("L5", "task:T4", "task:T6", "done"),
        dep("L6", "step:S1", "task:T6", "merged"),
        dep("L7", "step:S2", "task:T6", "done"),
        dep("L8", "step:S3", "task:T6", "done"),
        dep("L9", "step:S4", "task:T6", "done"),
        dep("L10", "step:S4", "task:T6", "passed"),
        dep("L11", "requirement:R2", "task:T6", "merged"),
        dep("L12", "requirement:R3", "task:T6", "done"),
        dep("L13", "requirement:R1", "task:T8", "merged"),
        dep("L14", "requirement:R1", "task:T8", "passed"),
        dep("L15", "task:T7", "task:T6", "done"),
        dep("L16", "wait:D1", "task:T6", "decided"),
        dep("L17", "task:T1", "task:T6", "decided"),
        dep("L18", "task:T99", "task:T6", "done"),
        dep("L19", "task:T6", "garbage", "done"),
        DependencyRow {
            removed_at: Some(60_000),
            ..dep("L20", "task:T1", "task:T2", "done")
        },
    ];
    let snapshot = project(&input, NOW);
    assert!(snapshot.capabilities.explicit_dependencies);
    let satisfied = |id: &str| dependency(&snapshot, id).satisfied;
    let cases = [
        ("L1", Some(true)),
        ("L2", Some(false)),
        ("L3", Some(true)),
        ("L4", Some(true)),
        ("L5", Some(false)),
        ("L6", Some(true)),
        ("L7", Some(false)),
        ("L8", Some(false)),
        ("L9", Some(true)),
        ("L10", Some(false)),
        ("L11", Some(true)),
        ("L12", Some(false)),
        ("L13", Some(true)),
        ("L14", Some(false)),
        ("L15", Some(true)),
        ("L16", None),
        ("L17", None),
        ("L18", None),
        ("L19", Some(false)),
    ];
    for (id, expected) in cases {
        assert_eq!(satisfied(id), expected, "{id}");
    }
    // 已移除的不列，其餘照讀進來的順序（讀取時已照編號的數字排）。
    let ids: Vec<&str> = snapshot
        .dependencies
        .iter()
        .map(|d| d.id.as_str())
        .collect();
    assert_eq!(ids.len(), 19);
    assert_eq!(&ids[8..11], ["L9", "L10", "L11"]);
    assert!(!ids.contains(&"L20"));

    let l2 = dependency(&snapshot, "L2");
    assert_eq!(l2.before.as_deref(), Some("task:T2"));
    assert_eq!(l2.before_ref.as_deref(), Some("task:T2"));
    assert_eq!(l2.before_requirement_id.as_deref(), Some("R1"));
    // 前置的工作狀態含返工出來的任務。
    assert_eq!(l2.before_state.as_deref(), Some("running"));
    assert_eq!(l2.after.as_deref(), Some("task:T6"));
    assert_eq!(l2.after_requirement_id.as_deref(), Some("R1"));
    let l11 = dependency(&snapshot, "L11");
    assert_eq!(
        (l11.before.as_deref(), l11.before_state.as_deref()),
        (Some("requirement:R2"), Some("done"))
    );
    assert_eq!(
        dependency(&snapshot, "L12").before_state.as_deref(),
        Some("cancelled")
    );
    assert_eq!(
        dependency(&snapshot, "L8").before_state.as_deref(),
        Some("cancelled")
    );
    // 在團隊裡、不在快照裡：只有記錄的引用。
    let l15 = dependency(&snapshot, "L15");
    assert_eq!(
        (l15.before.as_deref(), l15.before_ref.as_deref()),
        (None, Some("task:T7"))
    );
    assert_eq!(l15.before_requirement_id.as_deref(), Some("R2"));
    // 等待與找不到的引用：兩端都是 null，計入 unknownReference（只寫節點與欄位）。
    let l16 = dependency(&snapshot, "L16");
    assert_eq!(
        (
            l16.before.as_deref(),
            l16.before_ref.as_deref(),
            l16.before_state.as_deref()
        ),
        (None, None, None)
    );
    let l17 = dependency(&snapshot, "L17");
    assert_eq!(l17.before_state.as_deref(), Some("done"));
    let unknown = gap(&snapshot, "unknownReference").unwrap();
    let refs: Vec<(&str, &str)> = unknown
        .refs
        .iter()
        .map(|r| (r.node.as_str(), r.field))
        .collect();
    assert_eq!(
        refs,
        [
            ("dependency:L16", "before"),
            ("dependency:L18", "before"),
            ("dependency:L19", "after"),
        ]
    );
    let json = serde_json::to_value(dependency(&snapshot, "L1")).unwrap();
    assert_eq!(
        json,
        json!({
            "id": "L1", "kind": "requires", "when": "done",
            "before": "task:T1", "beforeAnchor": "task:T1", "beforeRef": "task:T1",
            "beforeRequirementId": "R1", "beforeState": "done",
            "after": "task:T6", "afterAnchor": "task:T6", "afterRef": "task:T6", "afterRequirementId": "R1",
            "satisfied": true, "createdBy": "lead", "createdAt": 50_000
        })
    );
}

#[test]
fn dependency_anchors_point_at_the_drawn_node() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "done"));
    add_running(&mut input, "T1", "R1", "dev");
    let t1 = input.tasks.pop().unwrap();
    input.tasks.push(staged(t1, "develop", None));
    input.tasks.push(staged(
        task("T2", Some("R1"), "done", Some("dev")),
        "verify",
        None,
    ));
    // 已結束的需求裡做完的任務（不在快照裡）、沒有需求的任務、需求已結束而還沒結束的任務（後兩者在 unowned）。
    input
        .tasks
        .push(task("T7", Some("R2"), "done", Some("dev")));
    input.tasks.push(task("T8", None, "pending", None));
    input.tasks.push(task("T9", Some("R2"), "pending", None));
    input.steps = vec![
        // 接到同一欄的 T1：這一欄只列任務。
        step("S1", "R1", "develop", "planned", Some("接口"), Some("T1")),
        // 接到 T1、但在另一欄：步驟照常列出。
        step("S2", "R1", "verify", "planned", Some("回归"), Some("T1")),
        step("S3", "R1", "plan", "planned", Some("方案"), None),
        step("S4", "R1", "plan", "cancelled", Some("旧方案"), None),
        // 需求已結束的步驟接到 unowned 裡的 T9。
        step("S5", "R2", "develop", "planned", Some("收尾"), Some("T9")),
    ];
    input.dependencies = vec![
        dep("L1", "step:S1", "step:S3", "done"),
        dep("L2", "task:T2", "step:S2", "done"),
        dep("L3", "step:S4", "step:S3", "done"),
        dep("L4", "requirement:R1", "task:T8", "done"),
        dep("L5", "task:T7", "step:S3", "done"),
        dep("L6", "step:S5", "step:S3", "done"),
    ];
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(r1.stages.develop.nodes, ["task:T1"]);
    assert_eq!(r1.stages.verify.nodes, ["task:T2", "step:S2"]);
    let unowned: Vec<&str> = snapshot
        .unowned
        .nodes
        .iter()
        .map(|n| n.id.as_str())
        .collect();
    assert_eq!(unowned, ["task:T8", "task:T9"]);
    let ends = |id: &str| {
        let d = dependency(&snapshot, id);
        (
            d.before.as_deref(),
            d.before_anchor.as_deref(),
            d.after.as_deref(),
            d.after_anchor.as_deref(),
        )
    };
    // 步驟沒列在任何一欄：畫在接到的任務上。
    assert_eq!(
        ends("L1"),
        (
            Some("step:S1"),
            Some("task:T1"),
            Some("step:S3"),
            Some("step:S3")
        )
    );
    assert_eq!(
        ends("L2"),
        (
            Some("task:T2"),
            Some("task:T2"),
            Some("step:S2"),
            Some("step:S2")
        )
    );
    // 已取消的步驟不列、也沒接任務：沒有可畫的節點，用 beforeRef 寫字。
    assert_eq!(
        ends("L3"),
        (Some("step:S4"), None, Some("step:S3"), Some("step:S3"))
    );
    // 需求畫在需求行；unowned 的任務畫在未歸屬。
    assert_eq!(
        ends("L4"),
        (
            Some("requirement:R1"),
            Some("requirement:R1"),
            Some("task:T8"),
            Some("task:T8")
        )
    );
    assert_eq!(ends("L5"), (None, None, Some("step:S3"), Some("step:S3")));
    // 步驟不在快照裡，接到的任務在 unowned：畫在那個任務上。
    assert_eq!(
        ends("L6"),
        (None, Some("task:T9"), Some("step:S3"), Some("step:S3"))
    );
    assert!(gap(&snapshot, "selfDependency").is_none());
}

#[test]
fn dependencies_on_own_work_are_marked_and_not_evaluated() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R3", "open"));
    input.tasks.push(staged(
        task("T1", Some("R1"), "done", Some("dev")),
        "develop",
        None,
    ));
    add_running(&mut input, "T2", "R1", "dev");
    input.tasks.last_mut().unwrap().rework_of = Some("T1".into());
    input.tasks.push(task("T3", Some("R3"), "pending", None));
    // 返工任務沒記需求：沿用返工鏈最前面的 T1 的 R1。
    let mut t4 = task("T4", None, "pending", None);
    t4.rework_of = Some("T2".into());
    input.tasks.push(t4);
    input.steps = vec![
        step("S1", "R1", "develop", "planned", Some("接口"), Some("T1")),
        step("S2", "R1", "plan", "planned", Some("方案"), None),
        step("S3", "R1", "verify", "planned", Some("回归"), Some("T1")),
    ];
    input.dependencies = vec![
        // 等自己的工作：同一件工作、原任務的返工、需求底下的任務與步驟。
        dep("L1", "task:T1", "step:S1", "done"),
        dep("L2", "step:S1", "step:S3", "done"),
        dep("L3", "task:T1", "task:T2", "done"),
        dep("L4", "step:S1", "task:T4", "passed"),
        dep("L5", "requirement:R1", "task:T2", "merged"),
        dep("L6", "requirement:R1", "step:S2", "passed"),
        dep("L7", "step:S2", "step:S2", "done"),
        dep("L8", "requirement:R1", "task:T4", "done"),
        // 不是等自己：原任務等返工、等別的需求、需求等自己的任務、沒接任務的步驟與任務。
        dep("L9", "task:T2", "task:T1", "done"),
        dep("L10", "requirement:R3", "task:T1", "done"),
        dep("L11", "task:T3", "requirement:R1", "done"),
        dep("L12", "step:S2", "task:T1", "done"),
    ];
    let snapshot = project(&input, NOW);
    let own = gap(&snapshot, "selfDependency").unwrap();
    assert_eq!(own.count, 8);
    assert_eq!(
        own.nodes,
        [
            "dependency:L1",
            "dependency:L2",
            "dependency:L3",
            "dependency:L4",
            "dependency:L5",
            "dependency:L6",
            "dependency:L7",
            "dependency:L8",
        ]
    );
    for id in ["L1", "L2", "L3", "L4", "L5", "L6", "L7", "L8"] {
        assert_eq!(dependency(&snapshot, id).satisfied, None, "{id}");
    }
    for (id, expected) in [
        ("L9", false),
        ("L10", false),
        ("L11", false),
        ("L12", false),
    ] {
        assert_eq!(dependency(&snapshot, id).satisfied, Some(expected), "{id}");
    }
    // 接到同一個任務的兩端畫在同一個節點上：不畫箭頭，在那個節點上註明。
    let l1 = dependency(&snapshot, "L1");
    assert_eq!(
        (l1.before_anchor.as_deref(), l1.after_anchor.as_deref()),
        (Some("task:T1"), Some("task:T1"))
    );
    // 其餘欄位照常給。
    assert_eq!(l1.before_state.as_deref(), Some("running"));
    assert_eq!(
        dependency(&snapshot, "L8").after_requirement_id.as_deref(),
        Some("R1")
    );
}

#[test]
fn requirement_passed_and_merged_count_skipped_stages_as_met() {
    let mut input = base();
    for id in ["R1", "R2", "R3"] {
        input.requirements.push(requirement(id, "open"));
    }
    input.tasks.push(task("T1", Some("R3"), "pending", None));
    input.steps = vec![
        // R1：整合驗證與交付都記了不適用。
        step("S1", "R1", "verify", "skipped", None, None),
        step("S2", "R1", "deliver", "skipped", None, None),
        // R2：整合驗證還在計畫中，沒有批次。
        step("S3", "R2", "verify", "planned", Some("安装测试"), None),
    ];
    input.dependencies = vec![
        dep("L1", "requirement:R1", "task:T1", "passed"),
        dep("L2", "requirement:R1", "task:T1", "merged"),
        dep("L3", "requirement:R2", "task:T1", "passed"),
        dep("L4", "requirement:R2", "task:T1", "merged"),
        dep("L5", "requirement:R1", "task:T1", "done"),
    ];
    let snapshot = project(&input, NOW);
    let r1 = req(&snapshot, "R1");
    assert_eq!(
        (r1.stages.verify.state, r1.stages.deliver.state),
        ("notApplicable", "notApplicable")
    );
    let r2 = req(&snapshot, "R2");
    assert_eq!(r2.stages.verify.state, "planned");
    for (id, expected) in [
        ("L1", true),
        ("L2", true),
        ("L3", false),
        ("L4", false),
        // done 只看需求有沒有完成。
        ("L5", false),
    ] {
        assert_eq!(dependency(&snapshot, id).satisfied, Some(expected), "{id}");
    }
}

#[test]
fn teams_without_records_keep_the_first_step_snapshot() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    add_running(&mut input, "T1", "R1", "dev");
    input
        .tasks
        .push(task("T2", Some("R1"), "done", Some("dev")));
    let plain = project(&input, NOW);
    assert_eq!(plain.capabilities, FlowCapabilities::first_step());
    let json = serde_json::to_value(&plain).unwrap();
    assert!(json["requirements"][0].get("next").is_none());
    assert!(json["capabilities"].get("reviewTargets").is_none());
    assert!(json["capabilities"].get("blockedReasons").is_none());
    assert!(json["summary"].get("blocked").is_none());
    assert!(json["requirements"][0]["nodes"][0]
        .get("reviewOf")
        .is_none());
    assert!(json["requirements"][0]["nodes"][0]
        .get("reviewTargetSource")
        .is_none());
    assert_eq!(json["dependencies"], json!([]));
    assert_eq!(
        json["requirements"][0]["stages"]["plan"],
        json!({"state": "notRecorded", "nodes": []})
    );
    assert_eq!(
        json["requirements"][0]["stages"]["other"],
        json!({"state": "running", "nodes": ["task:T1", "task:T2"]})
    );

    // 只有已移除的依賴、認不得的階段值：照舊是第一步的快照。
    input.dependencies.push(DependencyRow {
        removed_at: Some(1),
        ..dep("L1", "task:T1", "task:T2", "done")
    });
    input.tasks[1].stage = Some("调研".into());
    assert_eq!(project(&input, NOW).digest, plain.digest);

    // 記了一個步驟：能力值與內容都變，`digest` 跟著變。
    input
        .steps
        .push(step("S1", "R1", "verify", "planned", Some("安装"), None));
    let staged = project(&input, NOW);
    assert_eq!(staged.capabilities.stages, "explicit");
    assert_ne!(staged.digest, plain.digest);
    // 步驟沒有共同等待時，不輸出 waitIds 鍵。
    let staged_json = serde_json::to_value(&staged).unwrap();
    let s1_json = staged_json["requirements"][0]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == "step:S1")
        .unwrap();
    assert!(s1_json.get("waitIds").is_none());
    // 只記了已取消的步驟也算有記錄。
    input.steps[0].state = "cancelled".into();
    assert_eq!(project(&input, NOW).capabilities.stages, "explicit");
}

#[test]
fn shared_waits_project_cross_requirement_direct_potential_and_step_transitions() {
    use crate::teams::flow_waits::{WaitOption, WaitResolution, WaitRow};

    let make_wait = |id: &str, state: &str, created_at: u64, targets: &[&str]| WaitRow {
        id: id.into(),
        kind: "decision".into(),
        question: format!("问题 {id}"),
        detail: Some(format!("说明 {id}")),
        options: vec![
            WaitOption {
                id: "o1".into(),
                label: "方案一".into(),
                description: None,
            },
            WaitOption {
                id: "o2".into(),
                label: "方案二".into(),
                description: None,
            },
        ],
        source_session_id: Some("lead".into()),
        source_seq: None,
        state: state.into(),
        resolution: (state == "resolved").then(|| WaitResolution {
            option_id: "o1".into(),
            label: "方案一".into(),
            via: "page".into(),
            comment: None,
            member_id: None,
        }),
        revision: if state == "open" { 1 } else { 2 },
        created_at,
        updated_at: created_at,
        resolved_at: (state != "open").then_some(created_at + 1000),
        resolved_by: (state != "open").then(|| "page".into()),
        gate_json: None,
        targets: targets.iter().map(|s| (*s).to_string()).collect(),
    };

    let mut input = base();
    input.team_id = "team-eng".into();
    for id in ["R1", "R2", "R3"] {
        input.requirements.push(requirement(id, "open"));
    }
    leader(&mut input);
    input.steps = vec![
        step("S3", "R1", "develop", "planned", Some("实现"), None),
        step("S5", "R2", "develop", "planned", Some("适配"), None),
        step("S8", "R3", "verify", "planned", Some("回归"), None),
        step("S9", "R3", "deliver", "done", Some("已完成步骤"), None),
        step("S10", "R3", "plan", "planned", Some("后续"), None),
    ];
    input.dependencies = vec![
        dep("L1", "wait:D17", "step:S3", "decided"),
        dep("L8", "step:S5", "step:S8", "done"),
        // 已滿足的依賴（S9 已完成）不往後算間接波及。
        dep("L9", "step:S9", "step:S10", "done"),
    ];
    // D17 等更久（since 更小），應排在 D18 前面。
    input.waits = vec![
        make_wait("D18", "open", 40_000, &[]),
        make_wait("D17", "open", 20_000, &["step:S3", "step:S5", "step:S9"]),
    ];

    let snap = project(&input, NOW);
    assert!(snap.capabilities.shared_waits);
    assert_eq!(snap.capabilities.decisions, "sharedWait");
    // D17（影響 S3、S5、S9 三個直接目標）+ D18（未知目標）= 2 件待決定、3 個直接目標、1 個未知目標。
    assert_eq!(snap.summary.user_pending.items, 2);
    assert_eq!(snap.summary.user_pending.targets, 3);
    assert_eq!(snap.summary.user_pending.unknown_targets, 1);

    // 照等待時長由久到近排序：D17 在 D18 前面。
    let wait_ids: Vec<&str> = snap.waits.iter().map(|w| w.id.as_str()).collect();
    assert_eq!(wait_ids, vec!["wait:D17", "wait:D18"]);

    let d17 = &snap.waits[0];
    assert_eq!(d17.kind, "shared");
    assert_eq!(d17.wait_id.as_deref(), Some("D17"));
    assert_eq!(d17.revision, Some(1));
    assert_eq!(d17.options[0].id.as_deref(), Some("o1"));
    assert_eq!(
        d17.action,
        Some(FlowAction::ResolveWait {
            path: "/teams/team-eng/waits/D17/resolve".into(),
            revision: 1,
        })
    );
    let direct: Vec<Option<&str>> = d17
        .targets
        .iter()
        .filter(|t| t.impact == "direct")
        .map(|t| t.node_id.as_deref())
        .collect();
    assert_eq!(
        direct,
        vec![Some("step:S3"), Some("step:S5"), Some("step:S9")]
    );
    // S8 經未滿足的 L8 間接波及；S10 因 L9 已滿足不列入。
    let potential: Vec<(Option<&str>, &[String])> = d17
        .targets
        .iter()
        .filter(|t| t.impact == "potential")
        .map(|t| (t.node_id.as_deref(), t.via.as_slice()))
        .collect();
    assert_eq!(potential, vec![(Some("step:S8"), &["L8".to_string()][..])]);

    // R1、R2 因直接目標升為 userPending，且計劃中的 S3、S5 轉為 waiting（sharedWait）；
    // S9 已完成不改狀態；R3 有直接目標 S9 也升為 userPending。
    let r1 = req(&snap, "R1");
    let r2 = req(&snap, "R2");
    assert_eq!(r1.attention, Attention::UserPending);
    assert_eq!(r2.attention, Attention::UserPending);
    assert_eq!(r1.wait_ids, vec!["wait:D17"]);
    assert_eq!(r2.wait_ids, vec!["wait:D17"]);
    let s3 = step_node(r1, "S3");
    assert_eq!(s3.state, NodeState::Waiting);
    assert_eq!(s3.state_reason, Some("sharedWait"));
    assert_eq!(s3.wait_ids, vec!["wait:D17"]);
    assert_eq!(r1.stages.develop.state, "waiting");
    let s9 = step_node(req(&snap, "R3"), "S9");
    assert_eq!(s9.state, NodeState::Done);

    // decided 依賴在 open 時 satisfied=false，before/beforeAnchor 是 wait:D17。
    let l1 = dependency(&snap, "L1");
    assert_eq!(l1.before.as_deref(), Some("wait:D17"));
    assert_eq!(l1.before_anchor.as_deref(), Some("wait:D17"));
    assert_eq!(l1.before_ref.as_deref(), Some("wait:D17"));
    assert_eq!(l1.before_state.as_deref(), Some("open"));
    assert_eq!(l1.satisfied, Some(false));

    // 只靠 potential 影響的需求不升為 userPending。
    input.waits[1].targets = vec!["step:S3".into(), "step:S5".into()];
    let snap_only_s3_s5 = project(&input, NOW);
    assert_ne!(
        req(&snap_only_s3_s5, "R3").attention,
        Attention::UserPending
    );
    assert!(req(&snap_only_s3_s5, "R3").wait_ids.is_empty());

    // 處理完 D17、取消 D18 後：waits 清空，能力旗標仍為 true／sharedWait，
    // S3／S5 回到 planned（不自動變成 running），L1 的 satisfied 變 true。
    input.waits[1] = make_wait("D17", "resolved", 20_000, &["step:S3", "step:S5"]);
    input.waits[0] = make_wait("D18", "cancelled", 40_000, &[]);
    input
        .dependencies
        .push(dep("L10", "wait:D18", "step:S5", "decided"));
    let after = project(&input, NOW);
    assert!(after.capabilities.shared_waits);
    assert_eq!(after.capabilities.decisions, "sharedWait");
    assert!(after.waits.is_empty());
    assert_eq!(after.summary.user_pending.items, 0);
    assert_eq!(after.summary.user_pending.targets, 0);
    let s3_after = step_node(req(&after, "R1"), "S3");
    assert_eq!(s3_after.state, NodeState::Planned);
    assert_eq!(s3_after.state_reason, None);
    assert!(s3_after.wait_ids.is_empty());
    let l1_after = dependency(&after, "L1");
    assert_eq!(l1_after.before, None);
    assert_eq!(l1_after.before_anchor, None);
    assert_eq!(l1_after.before_ref.as_deref(), Some("wait:D17"));
    assert_eq!(l1_after.before_state.as_deref(), Some("resolved"));
    assert_eq!(l1_after.satisfied, Some(true));
    let l10_after = dependency(&after, "L10");
    assert_eq!(l10_after.before_state.as_deref(), Some("cancelled"));
    assert_eq!(l10_after.satisfied, Some(false));
}

#[test]
fn review_of_places_review_task_in_review_column_and_keeps_verdict_from_reviews() {
    let mut input = base();
    input.requirements.push(requirement("R1", "open"));
    input.requirements.push(requirement("R2", "done"));
    // 被審開發任務 T1（R1）、已結束需求裡的 T_OLD（R2）。
    input.tasks.push(staged(
        task("T1", Some("R1"), "done", Some("dev")),
        "develop",
        None,
    ));
    input
        .tasks
        .push(task("T_OLD", Some("R2"), "done", Some("dev")));

    // 審查任務 T2 沒寫 stage，但寫了 review_of = "T1"，排隊中。
    let mut r_queued = task("T2", Some("R1"), "pending", Some("rev"));
    r_queued.queue_id = Some("q-rev".into());
    r_queued.review_of = Some("T1".into());
    input.tasks.push(r_queued);
    // 審查任務 T3 指向已結束需求裡的任務（outsideSnapshot）。
    let mut r_old = task("T3", Some("R1"), "done", Some("rev"));
    r_old.review_of = Some("T_OLD".into());
    input.tasks.push(r_old);
    // 審查任務 T4 指向自己或不存在（unknown -> unknownReference）。
    let mut r_bad = task("T4", Some("R1"), "done", Some("rev"));
    r_bad.review_of = Some("T4".into());
    input.tasks.push(r_bad);
    // 沒寫 review_of 與 stage 的舊任務 T5 照舊放「其他」，不猜它審誰。
    input
        .tasks
        .push(task("T5", Some("R1"), "done", Some("rev")));

    let snap = project(&input, NOW);
    assert!(snap.capabilities.review_targets);
    assert_eq!(snap.capabilities.stages, "explicit");
    let r1 = req(&snap, "R1");
    // T2 排隊中，審查欄應是 queued，且 T2/T3/T4 都在審查欄。
    assert_eq!(r1.stages.review.state, "queued");
    assert_eq!(
        r1.stages.review.nodes,
        vec!["task:T2", "task:T3", "task:T4"]
    );
    assert_eq!(r1.stages.other.nodes, vec!["task:T5"]);
    // 只有 T1 與 T5 是可審分支（T2/T3/T4 不算被審分支）。
    assert_eq!(r1.branches.len(), 2);

    let t2 = task_node(r1, "T2");
    assert_eq!(t2.stage, "review");
    assert_eq!(t2.stage_source, "explicit");
    assert_eq!(t2.state, NodeState::Queued);
    assert_eq!(t2.review_of.as_deref(), Some("task:T1"));
    assert_eq!(t2.review_of_code.as_deref(), Some("T1"));
    assert_eq!(t2.review_target_source, Some("recorded"));

    let t3 = task_node(r1, "T3");
    assert_eq!(t3.review_of, None);
    assert_eq!(t3.review_of_code.as_deref(), Some("T_OLD"));
    assert_eq!(t3.review_target_source, Some("outsideSnapshot"));

    let t4 = task_node(r1, "T4");
    assert_eq!(t4.review_of, None);
    assert_eq!(t4.review_of_code, None);
    assert_eq!(t4.review_target_source, Some("unknown"));
    let refs = &gap(&snap, "unknownReference").unwrap().refs;
    assert!(refs.contains(&FlowGapRef {
        node: "task:T4".into(),
        field: "reviewOf",
    }));

    // T2 開始執行：審查欄變成 running。
    input.tasks[2].status = "running".into();
    input.tasks[2].queue_id = None;
    input.attempts.push(FlowAttempt {
        task_id: "id-T2".into(),
        id: "at-T2".into(),
        session_id: "rev".into(),
        kind: "assign".into(),
        write_state: "written".into(),
        written_at: Some(25_000),
        confirmed_at: Some(25_500),
        turn_open: true,
        concluded_at: None,
    });
    input.members.push(FlowMember {
        session_id: "rev".into(),
        name: "审查".into(),
        role: "member".into(),
        agent: "claude".into(),
        color_index: Some(1),
        live_state: "running".into(),
        cli: FlowCli::Busy,
        turn_task_id: Some("id-T2".into()),
    });
    let running_snap = project(&input, NOW);
    assert_eq!(
        task_node(req(&running_snap, "R1"), "T2").state,
        NodeState::Running
    );
    assert_eq!(req(&running_snap, "R1").stages.review.state, "running");

    // T2 做完（done）但還沒登記 team_task_reviews：結果仍以審查記錄為準（notRecorded，不會變 done）。
    input.tasks[2].status = "done".into();
    let done_no_verdict = project(&input, NOW);
    assert_eq!(
        req(&done_no_verdict, "R1").stages.review.state,
        "notRecorded"
    );

    // 補上審查記錄後，審查欄依審查記錄算出結果。
    input.reviews.push(review("rv1", "T1", "pass", 30_000));
    input.reviews.push(review("rv2", "T5", "pass", 31_000));
    let passed = project(&input, NOW);
    assert_eq!(req(&passed, "R1").stages.review.state, "done");
}

#[test]
fn blocked_waiting_on_separates_user_pending_from_explicit_and_unclassified() {
    let mut input = base();
    let cases = [
        ("R1", "T1", Some("user")),
        ("R2", "T2", Some("leader")),
        ("R3", "T3", Some("member")),
        ("R4", "T4", Some("external")),
        ("R5", "T5", Some("resource")),
        ("R6", "T6", None),
    ];
    for (i, (rid, code, waiting_on)) in cases.iter().enumerate() {
        input.requirements.push(requirement(rid, "open"));
        input
            .tasks
            .push(task(code, Some(rid), "blocked", Some("dev")));
        input.blocked_reports.push(FlowBlockedReport {
            task_id: format!("id-{code}"),
            seq: 100 + i as i64,
            session_id: Some("dev".into()),
            summary: Some(format!("受阻 {code}")),
            waiting_on: waiting_on.map(str::to_string),
            at: 20_000 + i as u64,
        });
    }

    let snap = project(&input, NOW);
    assert!(snap.capabilities.blocked_reasons);
    // 只有 user 計入「待你处理」。
    assert_eq!(snap.summary.user_pending.items, 1);
    assert_eq!(snap.summary.user_pending.targets, 1);
    assert_eq!(snap.summary.user_pending.unknown_targets, 0);
    assert_eq!(
        snap.summary.blocked,
        Some(FlowBlockedSummary {
            explicit: 5,
            unclassified: 1,
            waiting_user: 1,
        })
    );
    // R1 升為 userPending；R2..R6 維持 blocked。
    assert_eq!(req(&snap, "R1").attention, Attention::UserPending);
    for rid in ["R2", "R3", "R4", "R5", "R6"] {
        assert_eq!(req(&snap, rid).attention, Attention::Blocked, "{rid}");
    }
    let w_user = snap.waits.iter().find(|w| w.id == "blocked:T1").unwrap();
    assert!(w_user.user_pending);
    assert_eq!(w_user.waiting_on.as_deref(), Some("user"));
    let w_leader = snap.waits.iter().find(|w| w.id == "blocked:T2").unwrap();
    assert!(!w_leader.user_pending);
    assert_eq!(w_leader.waiting_on.as_deref(), Some("leader"));
    let w_unclassified = snap.waits.iter().find(|w| w.id == "blocked:T6").unwrap();
    assert!(!w_unclassified.user_pending);
    assert_eq!(w_unclassified.waiting_on, None);
    // 未分類受阻在 JSON 裡省略 waitingOn。
    let json = serde_json::to_value(&snap).unwrap();
    let j6 = json["waits"]
        .as_array()
        .unwrap()
        .iter()
        .find(|w| w["id"] == "blocked:T6")
        .unwrap();
    assert!(j6.get("waitingOn").is_none());
}
