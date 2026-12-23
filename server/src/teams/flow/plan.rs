//! 統筹記下的計畫步驟與依賴的投影：步驟節點的狀態、各階段欄的明確項目與依賴是否已滿足。
//!
//! 只照記錄算，不推斷：沒有記錄的團隊不會走到這裡的任何一條路，快照與第一步的核心逐字相同。

use super::*;
use crate::teams::flow_records::{split_ref, stored_stage, RefKind, STAGE_ORDER};

/// 計畫步驟節點。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(in crate::teams) struct StepNode {
    pub id: String,
    pub kind: &'static str,
    pub step_id: String,
    pub requirement_id: String,
    pub stage: &'static str,
    pub stage_source: &'static str,
    pub name: Option<String>,
    pub state: NodeState,
    pub state_reason: Option<&'static str>,
    pub status: String,
    pub task_code: Option<String>,
    pub task_node: Option<String>,
    /// 直接影響這個步驟且仍開著的共同等待 ID（`wait:D17`）；沒有時省略。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub wait_ids: Vec<String>,
    pub created_by: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

/// 一筆依賴。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(in crate::teams) struct FlowDependency {
    pub id: String,
    pub kind: &'static str,
    pub when: String,
    pub before: Option<String>,
    /// 畫這一端的節點：一定是某一欄的 `nodes`、`unowned` 的節點或快照裡的需求；不在時是 `None`。
    pub before_anchor: Option<String>,
    pub before_ref: Option<String>,
    pub before_requirement_id: Option<String>,
    pub before_state: Option<String>,
    pub after: Option<String>,
    pub after_anchor: Option<String>,
    pub after_ref: Option<String>,
    pub after_requirement_id: Option<String>,
    pub satisfied: Option<bool>,
    pub created_by: Option<String>,
    pub created_at: u64,
}

/// 階段在 [`STAGE_ORDER`] 裡的位置；認不得的算「其他」。
pub(super) fn stage_index(stage: &str) -> usize {
    STAGE_ORDER
        .iter()
        .position(|s| *s == stage)
        .unwrap_or(STAGE_ORDER.len() - 1)
}

/// 任務記的階段：認得時是（階段, 原名），沒記或認不得時看是否記了審查對象（有審查對象時直接放審查欄），都沒有才是 `None`（放「其他」，計入 `stageNotRecorded`）。
pub(super) fn task_stage(task: &FlowTask) -> Option<(&'static str, Option<String>)> {
    if let Some(stage) = stored_stage(task.stage.as_deref()) {
        return Some((stage, nonempty(&task.stage_name).map(str::to_string)));
    }
    nonempty(&task.review_of).map(|_| ("review", None))
}

/// 會成為審查分支的任務：沒記階段，或記成開發、其他。
pub(super) fn is_branch_stage(task: &FlowTask) -> bool {
    matches!(task_stage(task), None | Some(("develop" | "other", _)))
}

/// 進行中的狀態：明確項目有這些時，推得的欄位狀態讓位。
const ACTIVE_STATES: [NodeState; 6] = [
    NodeState::Running,
    NodeState::Waiting,
    NodeState::Blocked,
    NodeState::Unknown,
    NodeState::Assigned,
    NodeState::Queued,
];

/// 一欄明確項目合起來的狀態；沒有項目時是 `None`。只有任務節點時與第一步「其他」欄的順序相同。
pub(super) fn explicit_state(states: &[NodeState]) -> Option<&'static str> {
    if let Some(state) = ACTIVE_STATES.iter().find(|s| states.contains(s)) {
        return Some(state.as_str());
    }
    if states.contains(&NodeState::Planned) && states.contains(&NodeState::Done) {
        return Some("partial");
    }
    [
        NodeState::Planned,
        NodeState::Done,
        NodeState::NotApplicable,
        NodeState::Cancelled,
    ]
    .iter()
    .find(|s| states.contains(s))
    .map(|s| s.as_str())
}

/// 審查、整合驗證、交付欄：推得的狀態與明確項目的狀態合起來。
pub(super) fn combine_derived(
    derived: &'static str,
    explicit: Option<&'static str>,
) -> &'static str {
    let Some(explicit) = explicit else {
        return derived;
    };
    if matches!(derived, "notRecorded" | "none") {
        return explicit;
    }
    let active = ACTIVE_STATES.iter().any(|s| s.as_str() == explicit);
    if active && !matches!(derived, "failed" | "rework" | "interrupted" | "running") {
        return explicit;
    }
    derived
}

/// 投影時要用的任務資料（`project` 前半段算好的）。
pub(super) struct Tasks<'a> {
    pub tasks: &'a [FlowTask],
    pub place: &'a [Place],
    pub req_of: &'a [Option<usize>],
    pub eff_batch: &'a [Option<&'a str>],
    pub node_ids: &'a [String],
    pub task_nodes: &'a [Option<TaskNode>],
    pub code_to_idx: &'a HashMap<String, usize>,
    pub batch_index: &'a HashMap<&'a str, usize>,
    pub reviews_by: &'a HashMap<&'a str, Vec<&'a FlowReview>>,
    /// 直接從這個任務返工出來的任務。
    pub children: Vec<Vec<usize>>,
}

/// 工作狀態的順序：都沒有時（全都取消）是 cancelled。
const WORK_STATE_ORDER: [NodeState; 7] = [
    NodeState::Running,
    NodeState::Waiting,
    NodeState::Blocked,
    NodeState::Unknown,
    NodeState::Assigned,
    NodeState::Queued,
    NodeState::Done,
];

impl Tasks<'_> {
    pub(super) fn children_of(tasks: &[FlowTask], chains: &[Chain]) -> Vec<Vec<usize>> {
        let mut children = vec![Vec::new(); tasks.len()];
        for (idx, chain) in chains.iter().enumerate() {
            if let Some(parent) = chain.parent {
                children[parent].push(idx);
            }
        }
        children
    }

    pub(super) fn find(&self, code: &str) -> Option<usize> {
        self.code_to_idx.get(&code_key(code)).copied()
    }

    /// 任務的節點狀態；不在快照裡的任務（一定已結束）照任務狀態算。
    fn node_state(&self, idx: usize) -> NodeState {
        match &self.task_nodes[idx] {
            Some(node) => node.state,
            None => match self.tasks[idx].status.as_str() {
                "done" => NodeState::Done,
                "cancelled" => NodeState::Cancelled,
                _ => NodeState::Unknown,
            },
        }
    }

    /// 工作範圍：這個任務加上從它返工出來的任務（沿返工鏈往後），不含已取消的。
    fn scope(&self, idx: usize) -> Vec<usize> {
        let mut seen = HashSet::from([idx]);
        let mut queue = std::collections::VecDeque::from([idx]);
        let mut scope = Vec::new();
        while let Some(cur) = queue.pop_front() {
            if self.tasks[cur].status != "cancelled" {
                scope.push(cur);
            }
            for &child in &self.children[cur] {
                if seen.insert(child) {
                    queue.push_back(child);
                }
            }
        }
        scope
    }

    /// 這個任務與從它返工出來的全部任務（沿返工鏈往後，含已取消的）：判斷依賴是不是等自己的工作用。
    fn lineage(&self, idx: usize) -> HashSet<usize> {
        let mut seen = HashSet::from([idx]);
        let mut queue = std::collections::VecDeque::from([idx]);
        while let Some(cur) = queue.pop_front() {
            for &child in &self.children[cur] {
                if seen.insert(child) {
                    queue.push_back(child);
                }
            }
        }
        seen
    }

    /// 任務的工作狀態：返工還在做時不算完成。
    pub(super) fn work_state(&self, idx: usize) -> NodeState {
        let states: Vec<NodeState> = self
            .scope(idx)
            .into_iter()
            .map(|i| self.node_state(i))
            .collect();
        WORK_STATE_ORDER
            .iter()
            .copied()
            .find(|s| states.contains(s))
            .unwrap_or(NodeState::Cancelled)
    }

    /// 前置是任務時，依賴是否已滿足；`decided` 與認不得的條件是 `None`。
    fn satisfied(&self, idx: usize, when: &str, batches: &[TeamBatch]) -> Option<bool> {
        let scope = self.scope(idx);
        if !matches!(when, "done" | "passed" | "merged") {
            return None;
        }
        if scope.is_empty() {
            return Some(false);
        }
        let ok = match when {
            "done" => scope.iter().all(|&i| self.tasks[i].status == "done"),
            "passed" => {
                // 分支末端：沒有被範圍裡其他（沒取消的）返工任務指向的。
                let in_scope: HashSet<usize> = scope.iter().copied().collect();
                scope
                    .iter()
                    .filter(|&&i| !self.children[i].iter().any(|c| in_scope.contains(c)))
                    .all(|&i| {
                        self.reviews_by
                            .get(self.tasks[i].id.as_str())
                            .and_then(|list| list.last())
                            .is_some_and(|review| review.verdict == "pass")
                    })
            }
            _ => scope.iter().all(|&i| {
                self.eff_batch[i]
                    .and_then(|bid| self.batch_index.get(bid))
                    .is_some_and(|&bi| batches[bi].status == "merged")
            }),
        };
        Some(ok)
    }
}

/// 一個計畫步驟投影出來的樣子。
pub(super) struct StepView {
    pub node: StepNode,
    /// 步驟的需求在 `input.requirements` 裡的索引。
    pub requirement: Option<usize>,
    /// 接到的任務（團隊裡找得到時）。
    pub task: Option<usize>,
    /// 步驟節點在快照裡（需求開著）。
    pub shown: bool,
}

/// 全部步驟的投影（含需求已結束的，依賴要看它們的狀態），照編號排。
/// `step_waits` 是每個步驟（與 `input.steps` 同索引）被仍開著的共同等待直接影響的等待 ID。
pub(super) fn step_views(
    input: &FlowInput,
    work: &Tasks,
    step_waits: &[Vec<String>],
    gaps: &mut Gaps,
) -> Vec<StepView> {
    input
        .steps
        .iter()
        .enumerate()
        .map(|(si, step)| {
            let id = format!("step:{}", step.id);
            let requirement = input
                .requirements
                .iter()
                .position(|r| r.id.eq_ignore_ascii_case(&step.requirement_id));
            let shown = requirement.is_some_and(|ri| input.requirements[ri].status == "open");
            if requirement.is_none() {
                gaps.reference(&id, "requirementId");
            }
            let wait_ids = step_waits.get(si).cloned().unwrap_or_default();
            let task = nonempty(&step.task_code).and_then(|code| work.find(code));
            let (state, reason) = match step.state.as_str() {
                "cancelled" => (NodeState::Cancelled, None),
                "skipped" => (NodeState::NotApplicable, None),
                _ if nonempty(&step.task_code).is_some() => match task {
                    Some(idx) => (work.work_state(idx), Some("task")),
                    None => {
                        if shown {
                            gaps.reference(&id, "taskCode");
                        }
                        (NodeState::Unknown, Some("taskUnknown"))
                    }
                },
                "done" => (NodeState::Done, None),
                _ if !wait_ids.is_empty() => (NodeState::Waiting, Some("sharedWait")),
                _ => (NodeState::Planned, None),
            };
            let node = StepNode {
                id,
                kind: "step",
                step_id: step.id.clone(),
                requirement_id: step.requirement_id.clone(),
                stage: stored_stage(Some(&step.stage)).unwrap_or("other"),
                stage_source: "explicit",
                name: nonempty(&step.name).map(str::to_string),
                state,
                state_reason: reason,
                status: step.state.clone(),
                task_code: task.map(|idx| work.tasks[idx].code.clone()),
                task_node: task
                    .filter(|&idx| work.place[idx].displayed())
                    .map(|idx| work.node_ids[idx].clone()),
                wait_ids,
                created_by: step.created_by.clone(),
                created_at: step.created_at,
                updated_at: step.updated_at,
            };
            StepView {
                node,
                requirement,
                task,
                shown,
            }
        })
        .collect()
}

/// 需求行的「下一步」：計畫中的步驟，照階段、再照編號排（`steps` 已照編號排）。
pub(super) fn next_steps(steps: &[&StepView]) -> Vec<String> {
    let mut planned: Vec<&StepView> = steps
        .iter()
        .copied()
        .filter(|view| view.node.state == NodeState::Planned)
        .collect();
    planned.sort_by_key(|view| stage_index(view.node.stage));
    planned
        .into_iter()
        .map(|view| view.node.id.clone())
        .collect()
}

/// 依賴的一端。
#[derive(Clone, Copy)]
enum End {
    Task(usize),
    Step(usize),
    Requirement(usize),
    Wait(usize),
    /// 格式認不得或團隊裡找不到。
    Unknown,
}

/// 依賴一端的投影：（快照裡的引用, 記錄的引用, 所屬需求, 狀態）。
type EndView = (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
);

/// 已結束、列在 `ended.requirements` 的需求，與開放需求的階段（照需求 ID）。
pub(super) struct Requirements<'a> {
    pub shown_ended: HashSet<&'a str>,
    pub open: HashMap<&'a str, &'a FlowStages>,
    /// 畫在畫面上的節點：開放需求各欄的 `nodes` 與 `unowned` 的節點。
    pub drawn: HashSet<&'a str>,
}

/// 明確記錄的依賴，照編號排；指不到的一端計入 `unknownReference`，
/// `after` 落在 `before` 的工作範圍裡的（等自己的工作）計入 `selfDependency`。
pub(super) fn dependencies(
    input: &FlowInput,
    work: &Tasks,
    steps: &[StepView],
    reqs: &Requirements,
    gaps: &mut Gaps,
) -> Vec<FlowDependency> {
    let resolve = |stored: &str| -> End {
        let Some((kind, id)) = split_ref(stored) else {
            return End::Unknown;
        };
        let found = match kind {
            RefKind::Task => work.find(id).map(End::Task),
            RefKind::Step => steps
                .iter()
                .position(|view| view.node.step_id.eq_ignore_ascii_case(id))
                .map(End::Step),
            RefKind::Requirement => input
                .requirements
                .iter()
                .position(|r| r.id.eq_ignore_ascii_case(id))
                .map(End::Requirement),
            RefKind::Wait => input
                .waits
                .iter()
                .position(|w| w.id.eq_ignore_ascii_case(id))
                .map(End::Wait),
        };
        found.unwrap_or(End::Unknown)
    };
    let view = |end: &End| -> EndView {
        match *end {
            End::Task(idx) => (
                work.place[idx]
                    .displayed()
                    .then(|| work.node_ids[idx].clone()),
                Some(format!("task:{}", work.tasks[idx].code)),
                work.req_of[idx].map(|ri| input.requirements[ri].id.clone()),
                Some(work.work_state(idx).as_str().to_string()),
            ),
            End::Step(si) => {
                let node = &steps[si].node;
                (
                    steps[si].shown.then(|| node.id.clone()),
                    Some(node.id.clone()),
                    steps[si]
                        .requirement
                        .map(|ri| input.requirements[ri].id.clone()),
                    Some(node.state.as_str().to_string()),
                )
            }
            End::Requirement(ri) => {
                let requirement = &input.requirements[ri];
                let id = requirement.id.as_str();
                let shown = reqs.open.contains_key(id) || reqs.shown_ended.contains(id);
                (
                    shown.then(|| format!("requirement:{id}")),
                    Some(format!("requirement:{id}")),
                    Some(id.to_string()),
                    Some(requirement.status.clone()),
                )
            }
            End::Wait(wi) => {
                let wait = &input.waits[wi];
                let id = format!("wait:{}", wait.id);
                let open = wait.state == "open";
                (
                    open.then(|| id.clone()),
                    Some(id),
                    None,
                    Some(wait.state.clone()),
                )
            }
            End::Unknown => (None, None, None, None),
        }
    };
    // 畫這一端的節點：任務、步驟要在某一欄或 `unowned` 裡；步驟沒列出（接到的任務在同一欄、已取消）時畫在接到的任務上。
    let anchor = |end: &End, shown: &Option<String>| -> Option<String> {
        let drawn = |id: &Option<String>| id.clone().filter(|id| reqs.drawn.contains(id.as_str()));
        match *end {
            End::Task(_) => drawn(shown),
            End::Step(si) => drawn(shown).or_else(|| drawn(&steps[si].node.task_node)),
            End::Requirement(_) | End::Wait(_) => shown.clone(),
            End::Unknown => None,
        }
    };
    // 依賴的一端是哪一件工作：任務、接到任務的步驟是那個任務；沒接任務的步驟是它自己。
    let task_of = |end: &End| -> Option<usize> {
        match *end {
            End::Task(idx) => Some(idx),
            End::Step(si) => steps[si].task,
            _ => None,
        }
    };
    let requirement_of = |end: &End| -> Option<usize> {
        match *end {
            End::Task(idx) => work.req_of[idx],
            End::Step(si) => steps[si].requirement,
            End::Requirement(ri) => Some(ri),
            End::Wait(_) | End::Unknown => None,
        }
    };
    // `after` 落在 `before` 的工作範圍裡：同一件工作、`before` 的返工、`before` 這個需求底下的任務與步驟。
    // 寫入時已拒絕，舊資料裡有的照這裡呈現。
    let within = |before: &End, after: &End| -> bool {
        match (*before, *after) {
            (End::Requirement(ri), _) => requirement_of(after) == Some(ri),
            (End::Step(b), End::Step(a)) if a == b => true,
            _ => match (task_of(before), task_of(after)) {
                (Some(b), Some(a)) => work.lineage(b).contains(&a),
                _ => false,
            },
        }
    };
    let satisfied = |end: &End, when: &str| -> Option<bool> {
        if !matches!(when, "done" | "passed" | "merged" | "decided") {
            return None;
        }
        match *end {
            End::Wait(wi) => (when == "decided").then(|| input.waits[wi].state == "resolved"),
            _ if when == "decided" => None,
            End::Task(idx) => work.satisfied(idx, when, &input.batches),
            End::Step(si) => {
                let view = &steps[si];
                match view.node.state {
                    NodeState::NotApplicable => Some(true),
                    NodeState::Cancelled if view.node.status == "cancelled" => Some(false),
                    _ if view.node.state_reason == Some("taskUnknown") => None,
                    _ => match view.task {
                        Some(idx) => work.satisfied(idx, when, &input.batches),
                        None => Some(when == "done" && view.node.state == NodeState::Done),
                    },
                }
            }
            End::Requirement(ri) => {
                let requirement = &input.requirements[ri];
                Some(match requirement.status.as_str() {
                    "done" => true,
                    "open" if when != "done" => {
                        reqs.open
                            .get(requirement.id.as_str())
                            .is_some_and(|stages| {
                                // 統筹記了這一階段不適用時沒有東西要等，與不適用的步驟相同。
                                if when == "passed" {
                                    matches!(stages.verify.state, "passed" | "notApplicable")
                                } else {
                                    matches!(stages.deliver.state, "done" | "notApplicable")
                                }
                            })
                    }
                    _ => false,
                })
            }
            End::Unknown => None,
        }
    };
    input
        .dependencies
        .iter()
        .filter(|dep| dep.removed_at.is_none())
        .map(|dep| {
            let node = format!("dependency:{}", dep.id);
            let before = resolve(&dep.before_ref);
            let after = resolve(&dep.after_ref);
            if matches!(before, End::Unknown) {
                gaps.reference(&node, "before");
            }
            if matches!(after, End::Unknown) {
                gaps.reference(&node, "after");
            }
            let (before_node, before_ref, before_requirement, before_state) = view(&before);
            let (after_node, after_ref, after_requirement, _) = view(&after);
            let own_work = within(&before, &after);
            if own_work {
                gaps.node("selfDependency", &node);
            }
            FlowDependency {
                id: dep.id.clone(),
                kind: "requires",
                when: dep.when_cond.clone(),
                before_anchor: anchor(&before, &before_node),
                before: before_node,
                before_ref,
                before_requirement_id: before_requirement,
                before_state,
                after_anchor: anchor(&after, &after_node),
                after: after_node,
                after_ref,
                after_requirement_id: after_requirement,
                satisfied: if own_work {
                    None
                } else {
                    satisfied(&before, &dep.when_cond)
                },
                created_by: dep.created_by.clone(),
                created_at: dep.created_at,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests;
