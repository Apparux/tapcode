//! 團隊需求流程圖視圖：`GET /teams/{id}/flow?view=diagram&requirement=<id>&ended=<limit>`。
//!
//! - 與舊 `/flow` 共用任務歸屬（直接、批次、返工鏈根）、批次驗證輪次／時間窗比對與開放等待去重規則，不另建流程引擎。
//! - 針對正式規模（上千任務、上百批次）做兩層增量快取（綁定在 `Store` 實例上，測試之間完全隔離）：
//!   1. `team_events` 依 `seq > scanned_seq` 增量掃描（本次啟動後的開放 `approval` 走 `(team_id, kind, created_at)` 索引即時讀取以反映原地更新）。
//!   2. 每個需求的摘要列 `DiagramRequirementRow` 依該需求自身的輸入指紋快取：更新單一需求時只重算該需求，不重算其他需求；
//!      `selected` 的節點、分列、邊與詳情（含派工指令與最近 20 筆事件）只對當前選中的那一筆需求計算。

use super::*;
use axum::response::{IntoResponse, Response};
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

// ───────────────────────────── 輸出 DTO ─────────────────────────────

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramSnapshot {
    pub schema: u64,
    pub team_id: String,
    pub revision: u64,
    pub as_of: u64,
    pub pending_count: usize,
    pub members: Vec<DiagramMember>,
    pub requirements: Vec<DiagramRequirementRow>,
    pub ended: DiagramEnded,
    pub selected: Option<DiagramSelected>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramMember {
    pub id: String,
    pub name: String,
    pub agent: String,
    pub model: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramRequirementRow {
    pub id: String,
    pub title: String,
    pub status: String,
    pub created_at: u64,
    pub updated_at: u64,
    pub pending_wait_ids: Vec<String>,
    pub quota_resets_at: Option<u64>,
    pub quota_count: usize,
    pub active_count: usize,
    pub done_count: usize,
    pub task_count: usize,
    pub summary: Option<String>,
    pub finished_at: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramEnded {
    pub total: usize,
    pub items: Vec<DiagramRequirementRow>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramSelected {
    pub id: String,
    pub original: Option<String>,
    pub next: Option<String>,
    pub nodes: Vec<DiagramNode>,
    pub rows: Vec<Vec<String>>,
    pub edges: Vec<DiagramEdge>,
    pub details: BTreeMap<String, DiagramDetail>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub(super) enum DiagramNode {
    Task(DiagramTaskNode),
    Step(DiagramStepNode),
    Review(DiagramReviewNode),
    Verify(DiagramVerifyNode),
    Merge(DiagramMergeNode),
    Wait(DiagramWaitNode),
}

impl DiagramNode {
    pub(super) fn id(&self) -> &str {
        match self {
            Self::Task(n) => &n.id,
            Self::Step(n) => &n.id,
            Self::Review(n) => &n.id,
            Self::Verify(n) => &n.id,
            Self::Merge(n) => &n.id,
            Self::Wait(n) => &n.id,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramTaskNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: &'static str,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
    pub task_code: String,
    pub batch_id: Option<String>,
    pub round: Option<u32>,
    pub rework_of: Option<String>,
    pub review_of: Option<String>,
    pub quota: Option<DiagramQuota>,
    pub changes: Option<DiagramChanges>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting_for_task: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramQuota {
    pub exhausted: bool,
    pub resets_at: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramChanges {
    pub added: u64,
    pub removed: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramStepNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: &'static str,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramReviewNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: String,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
    pub of: String,
    pub counts: DiagramReviewCounts,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramReviewCounts {
    pub must: u64,
    pub should: u64,
    pub optional: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramVerifyNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: &'static str,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
    pub batch_id: Option<String>,
    pub job_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramMergeNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: &'static str,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
    pub batch_id: Option<String>,
    pub merged_commit: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramWaitNode {
    pub id: String,
    pub kind: &'static str,
    pub title: String,
    pub stage: &'static str,
    pub state: String,
    pub owner_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub result: Option<String>,
    pub wait_id: String,
    pub revision: u64,
    pub gate_type: Option<String>,
    pub resolution: Option<flow_waits::WaitResolution>,
    pub options: Vec<flow_waits::WaitOption>,
    pub document: Option<DiagramDocument>,
    pub returns: Vec<String>,
    pub candidate_ids: Vec<String>,
    pub target: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramDocument {
    pub name: String,
    pub markdown: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramEdge {
    pub kind: &'static str,
    pub source: String,
    pub target: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramDetail {
    pub instruction: Option<String>,
    pub current_action: Option<String>,
    pub events: Vec<DiagramDetailEvent>,
    pub files: Vec<DiagramFileChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramDetailEvent {
    pub at: u64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct DiagramFileChange {
    pub path: String,
    pub added: u64,
    pub removed: u64,
}

// ───────────────────────────── 輸入與快取 ─────────────────────────────

#[derive(Debug, Clone, Default)]
pub(super) struct DiagramTaskRow {
    pub base: FlowTask,
    pub next_hint: Option<String>,
    pub assigned_model: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct DiagramReviewRow {
    pub base: FlowReview,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct DiagramMemberInput {
    pub id: String,
    pub name: String,
    pub role: String,
    pub agent: String,
    pub model: Option<String>,
    pub live_state: String,
    pub on_vacation: bool,
    pub quota: Option<quota::MemberQuota>,
    pub turn_task_id: Option<String>,
    pub current_action: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct TaskEventSummary {
    pub last_seq: i64,
    pub last_at: u64,
    pub done_result: Option<String>,
    pub done_changes: Option<DiagramChanges>,
    pub done_files: Vec<DiagramFileChange>,
    pub latest_blocked: Option<FlowBlockedReport>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct SelectedTaskDetailInput {
    pub prompt: Option<String>,
    pub dispatch_prompt: Option<String>,
    pub events: Vec<DiagramDetailEvent>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct DiagramInput {
    pub team_id: String,
    pub revision: u64,
    pub ended_limit: usize,
    pub selected_hint: Option<String>,
    pub members: Vec<DiagramMemberInput>,
    pub leader_sessions: Vec<String>,
    pub verify_names: Vec<String>,
    pub requirements: Vec<TeamRequirement>,
    pub batches: Vec<TeamBatch>,
    pub tasks: Vec<DiagramTaskRow>,
    pub first_written_at: HashMap<String, u64>,
    pub attempts: Vec<FlowAttempt>,
    pub reviews: Vec<DiagramReviewRow>,
    pub steps: Vec<StepRow>,
    pub dependencies: Vec<DependencyRow>,
    pub waits: Vec<WaitRow>,
    pub deliveries: Vec<DeliveryRow>,
    pub verifies: Vec<FlowVerify>,
    pub incidents: Vec<IncidentRow>,
    pub approvals: Vec<FlowApproval>,
    pub task_events: HashMap<String, TaskEventSummary>,
    pub requirement_events: BTreeMap<String, (i64, u64)>,
    pub batch_events: BTreeMap<String, (i64, u64)>,
    /// 只對當前選中需求載入的派工內容與最近 20 筆可見事件。
    pub selected_task_details: HashMap<String, SelectedTaskDetailInput>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct DiagramPendingSummary {
    /// 開放需求內需使用者處理的去重等待總數（即 `stats.flowPendingCount`）。
    pub flow_pending_count: usize,
    /// 開放需求內開啟的方案確認、返工決定與共同等待數（`team_waits`，`pendingItems` 未計入的部分）。
    pub open_requirement_waits: usize,
    /// 開放需求內計入 `flowPendingCount` 的事件審批（`(approval_id, session_id, task_id)`），
    /// 供無即時 Runtime 時與 `pendingItems` 對齊去重，確保 `attentionCount >= flowPendingCount`。
    pub open_requirement_approvals: Vec<(String, Option<String>, String)>,
}

#[derive(Default)]
pub(crate) struct DiagramCache(Mutex<HashMap<String, TeamDiagramCache>>);

#[derive(Default)]
struct TeamDiagramCache {
    team_created_at: u64,
    scanned_seq: i64,
    task_events: HashMap<String, TaskEventSummary>,
    blocked_waiting_user_tasks: HashSet<String>,
    requirement_events: BTreeMap<String, (i64, u64)>,
    batch_events: BTreeMap<String, (i64, u64)>,
    requirement_rows: HashMap<String, (u64, DiagramRequirementRow)>,
    last_recomputed_requirements: usize,
    pending_cache: Option<(u64, u64, DiagramPendingSummary)>,
}

pub(crate) fn invalidate_diagram_cache(store: &Store, team_id: &str) {
    store.10 .0.lock().unwrap().remove(team_id);
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum DiagramError {
    RequirementNotFound(String),
}

const DETAIL_EVENTS_LIMIT: usize = 20;

// ───────────────────────────── 純函式投影 ─────────────────────────────

#[derive(Debug, Clone)]
struct ParsedGate {
    gate_type: String,
    document: Option<DiagramDocument>,
    rework_task_hint: Option<String>,
    rework_review_id: Option<String>,
}

fn parse_gate_json(raw: Option<&str>) -> Option<ParsedGate> {
    let raw = raw?.trim();
    if raw.is_empty() {
        return None;
    }
    let val: Value = serde_json::from_str(raw).ok()?;
    let gate_type = val.get("type")?.as_str()?.trim();
    match gate_type {
        "plan" => {
            let name = val
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let markdown = val
                .get("markdown")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty());
            let document = name.zip(markdown).map(|(n, m)| DiagramDocument {
                name: n.to_string(),
                markdown: m.to_string(),
            });
            Some(ParsedGate {
                gate_type: "plan".to_string(),
                document,
                rework_task_hint: None,
                rework_review_id: None,
            })
        }
        "rework" => Some(ParsedGate {
            gate_type: "rework".to_string(),
            document: None,
            rework_task_hint: val
                .get("taskId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            rework_review_id: val
                .get("reviewId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
        }),
        _ => None,
    }
}

fn verify_state_str(status: &str) -> &'static str {
    match verify_node_state(status) {
        NodeState::Queued => "queued",
        NodeState::Running => "running",
        NodeState::Done => "done",
        NodeState::Failed => "failed",
        NodeState::Interrupted => "interrupted",
        _ => "unknown",
    }
}

/// 單一任務在流程圖裡的狀態與額度欄位。只標記目前確因額度等待的未結束任務，絕不回灌到已完成／已取消的歷史任務。
fn diagram_task_state(
    task: &FlowTask,
    attempts: &[&FlowAttempt],
    has_recorded_write: bool,
    member: Option<&DiagramMemberInput>,
    has_blocked_report: bool,
    has_stall_incident: bool,
) -> (&'static str, Option<DiagramQuota>) {
    match task.status.as_str() {
        "done" => ("done", None),
        "cancelled" => ("cancelled", None),
        "blocked" => {
            if !has_blocked_report && !has_stall_incident {
                if let Some(m) = member.filter(|m| {
                    m.live_state == "quota_exhausted"
                        && m.turn_task_id.as_deref() == Some(task.id.as_str())
                }) {
                    if let Some(q) = &m.quota {
                        return (
                            "quota",
                            Some(DiagramQuota {
                                exhausted: true,
                                resets_at: q.resets_at,
                            }),
                        );
                    }
                }
            }
            ("blocked", None)
        }
        "pending" => {
            if let Some(m) = member.filter(|m| m.live_state == "quota_exhausted") {
                if m.turn_task_id.as_deref() == Some(task.id.as_str()) || m.turn_task_id.is_none() {
                    if let Some(q) = &m.quota {
                        return (
                            "quota",
                            Some(DiagramQuota {
                                exhausted: true,
                                resets_at: q.resets_at,
                            }),
                        );
                    }
                }
            }
            let has_written =
                has_recorded_write || attempts.iter().any(|a| a.write_state == "written");
            if task.delivered_at.is_some() || has_written {
                ("running", None)
            } else {
                ("queued", None)
            }
        }
        "running" | "waiting_approval" => {
            if let Some(m) = member.filter(|m| {
                m.live_state == "quota_exhausted"
                    && (m.turn_task_id.as_deref() == Some(task.id.as_str())
                        || m.turn_task_id.is_none())
            }) {
                if let Some(q) = &m.quota {
                    return (
                        "quota",
                        Some(DiagramQuota {
                            exhausted: true,
                            resets_at: q.resets_at,
                        }),
                    );
                }
            }
            if has_stall_incident {
                return ("blocked", None);
            }
            let has_written_attempt =
                has_recorded_write || attempts.iter().any(|a| a.write_state == "written");
            if task.delivered_at.is_none() && !has_written_attempt && task.status == "running" {
                ("queued", None)
            } else {
                ("running", None)
            }
        }
        _ => ("unknown", None),
    }
}

fn task_first_written_at(
    task_id: &str,
    input: &DiagramInput,
    attempts: &[&FlowAttempt],
) -> Option<u64> {
    let from_map = input.first_written_at.get(task_id).copied();
    let from_live = attempts
        .iter()
        .filter(|a| a.write_state == "written")
        .filter_map(|a| a.written_at)
        .min();
    match (from_map, from_live) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    }
}

/// 沿同團隊同需求的 `rework_of` 鏈往回走，收集連續 `rework` 的各輪最新審查 ID（按時間由舊到新）。
fn consecutive_rework_review_ids(
    tip_idx: usize,
    req_idx: usize,
    req_of: &[Option<usize>],
    chains: &[Chain],
    tasks: &[DiagramTaskRow],
    reviews_by: &HashMap<&str, Vec<&DiagramReviewRow>>,
    cap_review_id: Option<&str>,
) -> Vec<String> {
    let cap_pos = cap_review_id.and_then(|rid| {
        reviews_by
            .values()
            .flat_map(|list| list.iter())
            .find(|rev| rev.base.id == rid)
            .map(|rev| rev.base.created_at)
    });
    let mut out = Vec::new();
    let mut cur = Some(tip_idx);
    let mut seen = HashSet::new();
    while let Some(idx) = cur {
        if !seen.insert(idx) || req_of[idx] != Some(req_idx) {
            break;
        }
        let latest = reviews_by
            .get(tasks[idx].base.id.as_str())
            .and_then(|list| {
                list.iter()
                    .rev()
                    .find(|rev| match (cap_review_id, cap_pos) {
                        (Some(cid), _) if rev.base.id == cid => true,
                        (_, Some(max_at)) => rev.base.created_at <= max_at,
                        _ => true,
                    })
                    .copied()
            });
        let Some(rev) = latest else {
            break;
        };
        if rev.base.verdict != "rework" {
            break;
        }
        out.push(format!("review:{}", rev.base.id));
        if chains[idx].broken {
            break;
        }
        cur = chains[idx].parent;
    }
    out.reverse();
    out
}

struct AttributedData<'a> {
    node_ids: Vec<String>,
    code_to_idx: HashMap<String, usize>,
    id_to_idx: HashMap<&'a str, usize>,
    chains: Vec<Chain>,
    eff_batch: Vec<Option<&'a str>>,
    req_of: Vec<Option<usize>>,
    by_req: HashMap<usize, Vec<usize>>,
    batches_by_req: HashMap<usize, Vec<usize>>,
    reviews_by_task: HashMap<&'a str, Vec<&'a DiagramReviewRow>>,
    attempts_by_task: HashMap<&'a str, Vec<&'a FlowAttempt>>,
    steps_by_req: HashMap<usize, Vec<&'a StepRow>>,
    deliveries_by_req: HashMap<usize, Vec<&'a DeliveryRow>>,
    waits_by_req: HashMap<usize, Vec<&'a WaitRow>>,
    pending_by_req: HashMap<usize, Vec<String>>,
    stall_incident_tasks: HashSet<&'a str>,
    members_map: HashMap<&'a str, &'a DiagramMemberInput>,
    leaders: HashSet<&'a str>,
}

fn attribute<'a>(input: &'a DiagramInput) -> AttributedData<'a> {
    let n = input.tasks.len();
    let tasks: Vec<&FlowTask> = input.tasks.iter().map(|t| &t.base).collect();
    let req_index: HashMap<String, usize> = input
        .requirements
        .iter()
        .enumerate()
        .map(|(i, r)| (r.id.to_ascii_uppercase(), i))
        .collect();
    let batch_index: HashMap<&str, usize> = input
        .batches
        .iter()
        .enumerate()
        .map(|(i, b)| (b.id.as_str(), i))
        .collect();
    let members_map: HashMap<&str, &DiagramMemberInput> =
        input.members.iter().map(|m| (m.id.as_str(), m)).collect();
    let mut leaders: HashSet<&str> = input.leader_sessions.iter().map(String::as_str).collect();
    for m in &input.members {
        if matches!(m.role.as_str(), "leader" | "acting_leader") {
            leaders.insert(&m.id);
        }
    }

    let mut code_count: HashMap<String, usize> = HashMap::new();
    for task in &tasks {
        *code_count.entry(code_key(&task.code)).or_default() += 1;
    }
    let node_ids: Vec<String> = tasks
        .iter()
        .map(|task| {
            if code_count[&code_key(&task.code)] > 1 {
                format!("task:{}#{}", task.code, task.id)
            } else {
                format!("task:{}", task.code)
            }
        })
        .collect();
    let code_to_idx: HashMap<String, usize> = tasks
        .iter()
        .enumerate()
        .map(|(i, task)| (code_key(&task.code), i))
        .collect();
    let id_to_idx: HashMap<&str, usize> = tasks
        .iter()
        .enumerate()
        .map(|(i, task)| (task.id.as_str(), i))
        .collect();

    let chains: Vec<Chain> = (0..n)
        .map(|idx| {
            // resolve_chain 需要 &[FlowTask]；此處與 flow.rs 同規則計算。
            let parent_of = |i: usize| -> Option<Option<usize>> {
                nonempty(&tasks[i].rework_of).map(|code| {
                    code_to_idx
                        .get(&code_key(code))
                        .copied()
                        .filter(|&parent| parent != i)
                })
            };
            let parent = parent_of(idx).flatten();
            let recorded = nonempty(&tasks[idx].rework_of).is_some();
            let mut cur = idx;
            let mut depth = 0;
            let mut broken = false;
            let mut seen = HashSet::from([idx]);
            while let Some(next) = parent_of(cur) {
                match next {
                    Some(p) if seen.insert(p) => {
                        cur = p;
                        depth += 1;
                    }
                    _ => {
                        broken = true;
                        break;
                    }
                }
            }
            Chain {
                root: cur,
                parent,
                depth,
                broken,
                recorded,
            }
        })
        .collect();

    let mut eff_req: Vec<Option<&str>> = Vec::with_capacity(n);
    let mut eff_batch: Vec<Option<&str>> = Vec::with_capacity(n);
    for (idx, task) in tasks.iter().enumerate() {
        let chain = &chains[idx];
        let root = tasks[chain.root];
        let is_rework = chain.root != idx || chain.recorded;
        eff_req.push(
            direct_requirement(task, &input.batches, &batch_index).or_else(|| {
                is_rework
                    .then(|| direct_requirement(root, &input.batches, &batch_index))
                    .flatten()
            }),
        );
        eff_batch.push(
            nonempty(&task.batch_id)
                .or_else(|| is_rework.then(|| nonempty(&root.batch_id)).flatten()),
        );
    }

    let mut req_of: Vec<Option<usize>> = Vec::with_capacity(n);
    let mut by_req: HashMap<usize, Vec<usize>> = HashMap::new();
    for (idx, rid) in eff_req.iter().enumerate() {
        let found = rid.and_then(|r| req_index.get(&r.to_ascii_uppercase()).copied());
        req_of.push(found);
        if let Some(ri) = found {
            by_req.entry(ri).or_default().push(idx);
        }
    }

    let mut first_task_req: HashMap<&str, usize> = HashMap::new();
    for idx in 0..n {
        if let (Some(bid), Some(ri)) = (eff_batch[idx], req_of[idx]) {
            first_task_req.entry(bid).or_insert(ri);
        }
    }
    let mut batches_by_req: HashMap<usize, Vec<usize>> = HashMap::new();
    for (bi, batch) in input.batches.iter().enumerate() {
        let home = nonempty(&batch.requirement_id)
            .and_then(|rid| req_index.get(&rid.to_ascii_uppercase()).copied())
            .or_else(|| first_task_req.get(batch.id.as_str()).copied());
        if let Some(ri) = home {
            batches_by_req.entry(ri).or_default().push(bi);
        }
    }

    let mut reviews_by_task: HashMap<&str, Vec<&DiagramReviewRow>> = HashMap::new();
    for rev in &input.reviews {
        reviews_by_task
            .entry(rev.base.task_id.as_str())
            .or_default()
            .push(rev);
    }
    let mut attempts_by_task: HashMap<&str, Vec<&FlowAttempt>> = HashMap::new();
    for att in &input.attempts {
        attempts_by_task
            .entry(att.task_id.as_str())
            .or_default()
            .push(att);
    }

    let mut steps_by_req: HashMap<usize, Vec<&StepRow>> = HashMap::new();
    for step in &input.steps {
        if let Some(&ri) = req_index.get(&step.requirement_id.to_ascii_uppercase()) {
            steps_by_req.entry(ri).or_default().push(step);
        }
    }
    let mut deliveries_by_req: HashMap<usize, Vec<&DeliveryRow>> = HashMap::new();
    for del in &input.deliveries {
        if let Some(&ri) = req_index.get(&del.requirement_id.to_ascii_uppercase()) {
            deliveries_by_req.entry(ri).or_default().push(del);
        }
    }

    // 共同等待與關卡歸屬（含開啟與歷史記錄）：直接目標 + 以該等待為前置的未移除依賴。
    let mut waits_by_req: HashMap<usize, Vec<&WaitRow>> = HashMap::new();
    let mut pending_by_req: HashMap<usize, Vec<String>> = HashMap::new();
    let push_pending = |map: &mut HashMap<usize, Vec<String>>, ri: usize, wid: String| {
        if input.requirements[ri].status != "open" {
            return;
        }
        let entry = map.entry(ri).or_default();
        if !entry.contains(&wid) {
            entry.push(wid);
        }
    };

    for wait in &input.waits {
        let mut target_reqs: Vec<usize> = Vec::new();
        let mut add_req = |ri: usize| {
            if !target_reqs.contains(&ri) {
                target_reqs.push(ri);
            }
        };
        let mut raw_refs: Vec<&str> = wait.targets.iter().map(String::as_str).collect();
        for dep in &input.dependencies {
            if dep.removed_at.is_none()
                && matches!(
                    split_ref(&dep.before_ref),
                    Some((RefKind::Wait, id)) if id.eq_ignore_ascii_case(&wait.id)
                )
            {
                raw_refs.push(dep.after_ref.as_str());
            }
        }
        for raw in raw_refs {
            let Some((kind, id)) = split_ref(raw) else {
                continue;
            };
            match kind {
                RefKind::Requirement => {
                    if let Some(&ri) = req_index.get(&id.to_ascii_uppercase()) {
                        add_req(ri);
                    }
                }
                RefKind::Task => {
                    if let Some(&ti) = code_to_idx.get(&code_key(id)) {
                        if let Some(ri) = req_of[ti] {
                            add_req(ri);
                        }
                    }
                }
                RefKind::Step => {
                    if let Some(step) = input.steps.iter().find(|s| s.id.eq_ignore_ascii_case(id)) {
                        if let Some(&ri) = req_index.get(&step.requirement_id.to_ascii_uppercase())
                        {
                            add_req(ri);
                        }
                    }
                }
                RefKind::Wait => {}
            }
        }
        if let Some(gate) = parse_gate_json(wait.gate_json.as_deref()) {
            if let Some(hint) = gate.rework_task_hint.as_deref() {
                if let Some(&ti) = id_to_idx
                    .get(hint)
                    .or_else(|| code_to_idx.get(&code_key(hint)))
                {
                    if let Some(ri) = req_of[ti] {
                        add_req(ri);
                    }
                }
            }
        }
        for ri in target_reqs {
            waits_by_req.entry(ri).or_default().push(wait);
            if wait.state == "open" {
                push_pending(&mut pending_by_req, ri, wait.id.clone());
            }
        }
    }

    // 指向開放需求底下任務的審批、受阻（waiting_on=user）與等待型看守事故（與原會話審批去重）。
    // 無需求歸屬的舊審批保留原會話入口，不計入需求待處理數。
    let mut approval_sessions: HashSet<&str> = HashSet::new();
    let mut seen_approvals: HashSet<&str> = HashSet::new();
    for approval in &input.approvals {
        if approval.approval_id.is_empty() || !seen_approvals.insert(&approval.approval_id) {
            continue;
        }
        if let Some(sid) = nonempty(&approval.session_id) {
            approval_sessions.insert(sid);
        }
        // 提問卡未記錄影響範圍時不綁節點；有明確 task_id 且非提問卡、或透過 turn_task 指向唯一開放需求任務的審批才歸入該需求。
        if approval.question.is_none() {
            if let Some(tid) = nonempty(&approval.task_id) {
                if let Some(&ti) = id_to_idx.get(tid) {
                    if is_open_task(tasks[ti]) {
                        if let Some(ri) = req_of[ti] {
                            push_pending(
                                &mut pending_by_req,
                                ri,
                                format!("approval:{}", approval.approval_id),
                            );
                        }
                    }
                }
            }
        }
    }

    for (idx, task) in tasks.iter().enumerate() {
        if task.status != "blocked" {
            continue;
        }
        let Some(ri) = req_of[idx] else {
            continue;
        };
        let waiting_user = input
            .task_events
            .get(&task.id)
            .and_then(|ev| ev.latest_blocked.as_ref())
            .and_then(|r| r.waiting_on.as_deref())
            == Some("user");
        if waiting_user {
            push_pending(
                &mut pending_by_req,
                ri,
                format!("blocked:{}", node_ids[idx].trim_start_matches("task:")),
            );
        }
    }

    let mut stall_incident_tasks: HashSet<&str> = HashSet::new();
    let mut seen_waiting_incident_tasks: HashSet<usize> = HashSet::new();
    let mut sorted_incidents: Vec<&IncidentRow> = input.incidents.iter().collect();
    sorted_incidents
        .sort_by(|a, b| (a.priority, a.since, &a.id).cmp(&(b.priority, b.since, &b.id)));
    for incident in sorted_incidents {
        let Some(&ti) = id_to_idx.get(incident.task_id.as_str()) else {
            continue;
        };
        let waiting = is_waiting_incident_kind(&incident.kind);
        if !waiting && incident.kind != "awaitingInstruction" {
            stall_incident_tasks.insert(tasks[ti].id.as_str());
        }
        if waiting && is_open_task(tasks[ti]) {
            let assignee = nonempty(&tasks[ti].assignee);
            if assignee.is_some_and(|sid| approval_sessions.contains(sid)) {
                continue;
            }
            if seen_waiting_incident_tasks.insert(ti) {
                if let Some(ri) = req_of[ti] {
                    push_pending(&mut pending_by_req, ri, format!("watchdog:{}", incident.id));
                }
            }
        }
    }

    AttributedData {
        node_ids,
        code_to_idx,
        id_to_idx,
        chains,
        eff_batch,
        req_of,
        by_req,
        batches_by_req,
        reviews_by_task,
        attempts_by_task,
        steps_by_req,
        deliveries_by_req,
        waits_by_req,
        pending_by_req,
        stall_incident_tasks,
        members_map,
        leaders,
    }
}

fn match_batch_verify_jobs<'a>(
    batch: &TeamBatch,
    verifies: &'a [FlowVerify],
    verify_names: &[String],
    leaders: &HashSet<&str>,
) -> Vec<&'a FlowVerify> {
    if matches!(batch.status.as_str(), "running" | "cancelled") {
        return Vec::new();
    }
    let is_leader = |who: &str| leaders.contains(who);
    let tagged: Vec<&FlowVerify> = verifies
        .iter()
        .filter(|job| job.batches.contains_key(&batch.id))
        .collect();
    let team_tagged = verifies.iter().any(|job| !job.batches.is_empty());
    let untagged: Vec<&FlowVerify> = verifies
        .iter()
        .filter(|job| !team_tagged || job.batches.is_empty())
        .collect();
    let current_round: Vec<&FlowVerify> = tagged
        .iter()
        .copied()
        .filter(|job| job.batches.get(&batch.id) == Some(&batch.integration_round))
        .collect();
    let matched = match_batch_round(&current_round, verify_names, &is_leader)
        .or_else(|| match_batch_verify(batch, &untagged, verify_names, &is_leader));
    matched.map(|m| m.latest).unwrap_or_default()
}

fn requirement_fingerprint(ri: usize, input: &DiagramInput, attr: &AttributedData<'_>) -> u64 {
    let mut h = DefaultHasher::new();
    let req = &input.requirements[ri];
    req.id.hash(&mut h);
    req.title.hash(&mut h);
    req.status.hash(&mut h);
    req.created_at.hash(&mut h);
    req.updated_at.hash(&mut h);
    req.finished_at.hash(&mut h);
    input.requirement_events.get(&req.id).hash(&mut h);
    attr.pending_by_req.get(&ri).hash(&mut h);

    if let Some(tidxs) = attr.by_req.get(&ri) {
        tidxs.len().hash(&mut h);
        for &ti in tidxs {
            let row = &input.tasks[ti];
            let t = &row.base;
            t.id.hash(&mut h);
            t.code.hash(&mut h);
            t.status.hash(&mut h);
            t.assignee.hash(&mut h);
            t.batch_id.hash(&mut h);
            t.rework_of.hash(&mut h);
            t.stage.hash(&mut h);
            t.review_of.hash(&mut h);
            t.created_at.hash(&mut h);
            t.updated_at.hash(&mut h);
            t.delivered_at.hash(&mut h);
            t.finished_at.hash(&mut h);
            if let Some(ev) = input.task_events.get(&t.id) {
                ev.last_seq.hash(&mut h);
                ev.last_at.hash(&mut h);
            }
            if is_open_task(t) {
                attr.stall_incident_tasks
                    .contains(t.id.as_str())
                    .hash(&mut h);
                let first_written = input.first_written_at.get(&t.id).copied();
                first_written.hash(&mut h);
                if let Some(atts) = attr.attempts_by_task.get(t.id.as_str()) {
                    atts.iter().any(|a| a.write_state == "written").hash(&mut h);
                    atts.iter()
                        .filter(|a| a.write_state == "written")
                        .filter_map(|a| a.written_at)
                        .min()
                        .hash(&mut h);
                }
                if let Some(m) = nonempty(&t.assignee).and_then(|s| attr.members_map.get(s)) {
                    m.live_state.hash(&mut h);
                    m.turn_task_id.hash(&mut h);
                    if let Some(other_idx) =
                        nonempty(&m.turn_task_id).and_then(|tid| attr.id_to_idx.get(tid).copied())
                    {
                        let other = &input.tasks[other_idx].base;
                        other.code.hash(&mut h);
                        other.status.hash(&mut h);
                    }
                    if let Some(q) = &m.quota {
                        q.exhausted.hash(&mut h);
                        q.resets_at.hash(&mut h);
                    }
                }
            }
            if let Some(revs) = attr.reviews_by_task.get(t.id.as_str()) {
                revs.len().hash(&mut h);
                for rev in revs {
                    rev.base.id.hash(&mut h);
                    rev.base.verdict.hash(&mut h);
                    rev.base.created_at.hash(&mut h);
                }
            }
        }
    }
    if let Some(bidxs) = attr.batches_by_req.get(&ri) {
        bidxs.len().hash(&mut h);
        let mut any_integrating_or_done = false;
        for &bi in bidxs {
            let b = &input.batches[bi];
            b.id.hash(&mut h);
            b.status.hash(&mut h);
            b.updated_at.hash(&mut h);
            b.ended_at.hash(&mut h);
            b.integrating_at.hash(&mut h);
            b.integration_round.hash(&mut h);
            input.batch_events.get(&b.id).hash(&mut h);
            if !matches!(b.status.as_str(), "running" | "cancelled") {
                any_integrating_or_done = true;
            }
        }
        if any_integrating_or_done {
            input.verify_names.hash(&mut h);
            for v in &input.verifies {
                v.id.hash(&mut h);
                v.status.hash(&mut h);
                v.queued_at.hash(&mut h);
                v.finished_at.hash(&mut h);
                v.batches.hash(&mut h);
            }
        }
    }
    if let Some(steps) = attr.steps_by_req.get(&ri) {
        for s in steps {
            s.id.hash(&mut h);
            s.state.hash(&mut h);
            s.updated_at.hash(&mut h);
        }
    }
    if let Some(dels) = attr.deliveries_by_req.get(&ri) {
        for d in dels {
            d.id.hash(&mut h);
            d.created_at.hash(&mut h);
        }
    }
    if let Some(waits) = attr.waits_by_req.get(&ri) {
        for w in waits {
            w.id.hash(&mut h);
            w.state.hash(&mut h);
            w.revision.hash(&mut h);
            w.updated_at.hash(&mut h);
            w.resolved_at.hash(&mut h);
            w.gate_json.hash(&mut h);
        }
    }
    h.finish()
}

fn build_requirement_row(
    ri: usize,
    input: &DiagramInput,
    attr: &AttributedData<'_>,
) -> DiagramRequirementRow {
    let req = &input.requirements[ri];
    let mut updated_at = req.updated_at.max(req.created_at);
    if let Some(fin) = req.finished_at {
        updated_at = updated_at.max(fin);
    }
    if let Some(&(_, ev_at)) = input.requirement_events.get(&req.id) {
        updated_at = updated_at.max(ev_at);
    }

    let pending_wait_ids = if req.status == "open" {
        attr.pending_by_req.get(&ri).cloned().unwrap_or_default()
    } else {
        Vec::new()
    };

    let mut task_count = 0usize;
    let mut done_count = 0usize;
    let mut active_count = 0usize;
    let mut queued_count = 0usize;
    let mut blocked_count = 0usize;
    let mut quota_count = 0usize;
    let mut quota_unknown_reset = false;
    let mut quota_max_reset: Option<u64> = None;
    let mut single_active_idx: Option<usize> = None;

    let tidxs = attr.by_req.get(&ri).map(Vec::as_slice).unwrap_or(&[]);
    for &ti in tidxs {
        let task = &input.tasks[ti].base;
        updated_at = updated_at.max(task.updated_at).max(task.created_at);
        if let Some(del) = task.delivered_at {
            updated_at = updated_at.max(del);
        }
        if let Some(fin) = task.finished_at {
            updated_at = updated_at.max(fin);
        }
        if let Some(ev) = input.task_events.get(&task.id) {
            updated_at = updated_at.max(ev.last_at);
        }
        if let Some(revs) = attr.reviews_by_task.get(task.id.as_str()) {
            for rev in revs {
                updated_at = updated_at.max(rev.base.created_at);
            }
        }
        if task.status == "cancelled" {
            continue;
        }
        task_count += 1;
        let attempts = attr
            .attempts_by_task
            .get(task.id.as_str())
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let owner = nonempty(&task.assignee)
            .and_then(|sid| attr.members_map.get(sid))
            .copied();
        let has_blocked_report = input
            .task_events
            .get(&task.id)
            .is_some_and(|ev| ev.latest_blocked.is_some());
        let has_stall = attr.stall_incident_tasks.contains(task.id.as_str());
        let has_recorded_write = input.first_written_at.contains_key(&task.id);
        let (state, quota) = diagram_task_state(
            task,
            attempts,
            has_recorded_write,
            owner,
            has_blocked_report,
            has_stall,
        );
        match state {
            "done" => done_count += 1,
            "quota" => {
                quota_count += 1;
                match quota.and_then(|q| q.resets_at) {
                    Some(at) => {
                        quota_max_reset = Some(quota_max_reset.map_or(at, |cur| cur.max(at)));
                    }
                    None => quota_unknown_reset = true,
                }
            }
            "running" => {
                active_count += 1;
                if active_count == 1 {
                    single_active_idx = Some(ti);
                } else {
                    single_active_idx = None;
                }
            }
            "queued" => queued_count += 1,
            "blocked" => blocked_count += 1,
            _ => {}
        }
    }

    let mut verify_running = false;
    let mut verify_failed = false;
    let mut any_batch_merged = false;
    if let Some(bidxs) = attr.batches_by_req.get(&ri) {
        for &bi in bidxs {
            let batch = &input.batches[bi];
            updated_at = updated_at.max(batch.updated_at).max(batch.started_at);
            if let Some(end) = batch.ended_at {
                updated_at = updated_at.max(end);
            }
            if let Some(&(_, ev_at)) = input.batch_events.get(&batch.id) {
                updated_at = updated_at.max(ev_at);
            }
            if batch.status == "merged" {
                any_batch_merged = true;
            }
            for job in
                match_batch_verify_jobs(batch, &input.verifies, &input.verify_names, &attr.leaders)
            {
                updated_at = updated_at.max(job.queued_at);
                if let Some(fin) = job.finished_at {
                    updated_at = updated_at.max(fin);
                }
                match verify_state_str(&job.status) {
                    "queued" | "running" => verify_running = true,
                    "failed" => verify_failed = true,
                    _ => {}
                }
            }
        }
    }

    if let Some(steps) = attr.steps_by_req.get(&ri) {
        for s in steps {
            updated_at = updated_at.max(s.updated_at).max(s.created_at);
        }
    }
    if let Some(dels) = attr.deliveries_by_req.get(&ri) {
        for d in dels {
            updated_at = updated_at.max(d.created_at);
        }
    }

    let mut open_plan_gate = false;
    let mut open_rework_returns: Option<usize> = None;
    let mut open_shared_decision = false;
    if let Some(waits) = attr.waits_by_req.get(&ri) {
        for w in waits {
            updated_at = updated_at.max(w.updated_at).max(w.created_at);
            if let Some(res) = w.resolved_at {
                updated_at = updated_at.max(res);
            }
            if w.state == "open" && req.status == "open" {
                match parse_gate_json(w.gate_json.as_deref()) {
                    Some(gate) if gate.gate_type == "plan" => open_plan_gate = true,
                    Some(gate) if gate.gate_type == "rework" => {
                        let target_ti = gate
                            .rework_task_hint
                            .as_deref()
                            .and_then(|hint| {
                                attr.id_to_idx
                                    .get(hint)
                                    .or_else(|| attr.code_to_idx.get(&code_key(hint)))
                                    .copied()
                            })
                            .or_else(|| {
                                w.targets.iter().find_map(|raw| {
                                    let (RefKind::Task, id) = split_ref(raw)? else {
                                        return None;
                                    };
                                    attr.code_to_idx.get(&code_key(id)).copied()
                                })
                            });
                        let count = target_ti
                            .map(|ti| {
                                consecutive_rework_review_ids(
                                    ti,
                                    ri,
                                    &attr.req_of,
                                    &attr.chains,
                                    &input.tasks,
                                    &attr.reviews_by_task,
                                    gate.rework_review_id.as_deref(),
                                )
                                .len()
                            })
                            .unwrap_or(0)
                            .max(1);
                        open_rework_returns =
                            Some(open_rework_returns.map_or(count, |c| c.max(count)));
                    }
                    _ => open_shared_decision = true,
                }
            }
        }
    }

    let quota_resets_at = if quota_count == 0 || quota_unknown_reset {
        None
    } else {
        quota_max_reset
    };

    let summary = compute_requirement_summary(
        req,
        ri,
        tidxs,
        input,
        attr,
        open_rework_returns,
        open_plan_gate,
        open_shared_decision,
        &pending_wait_ids,
        active_count,
        single_active_idx,
        verify_running,
        verify_failed,
        blocked_count,
        quota_count,
        queued_count,
        done_count,
        task_count,
        any_batch_merged,
    );

    DiagramRequirementRow {
        id: req.id.clone(),
        title: req.title.clone(),
        status: req.status.clone(),
        created_at: req.created_at,
        updated_at,
        pending_wait_ids,
        quota_resets_at,
        quota_count,
        active_count,
        done_count,
        task_count,
        summary,
        finished_at: req.finished_at,
    }
}

#[allow(clippy::too_many_arguments)]
fn compute_requirement_summary(
    req: &TeamRequirement,
    ri: usize,
    tidxs: &[usize],
    input: &DiagramInput,
    attr: &AttributedData<'_>,
    open_rework_returns: Option<usize>,
    open_plan_gate: bool,
    open_shared_decision: bool,
    pending_wait_ids: &[String],
    active_count: usize,
    single_active_idx: Option<usize>,
    verify_running: bool,
    verify_failed: bool,
    blocked_count: usize,
    quota_count: usize,
    queued_count: usize,
    done_count: usize,
    task_count: usize,
    any_batch_merged: bool,
) -> Option<String> {
    if req.status != "open" {
        return match req.status.as_str() {
            "done" => Some("已完成".to_string()),
            "cancelled" => Some("已关闭".to_string()),
            _ => None,
        };
    }
    if let Some(n) = open_rework_returns {
        return Some(format!("退回第 {n} 次"));
    }
    if open_plan_gate {
        return Some("方案确认".to_string());
    }
    if !pending_wait_ids.is_empty() {
        return Some(if open_shared_decision {
            "等待决定".to_string()
        } else {
            "等待确认".to_string()
        });
    }
    if active_count >= 2 {
        return Some(if queued_count > 0 {
            format!("同时进行 {active_count} 项 · 排队 {queued_count} 项")
        } else {
            format!("同时进行 {active_count} 项")
        });
    }
    if let Some(ti) = single_active_idx {
        let task = &input.tasks[ti].base;
        let stage = plan::task_stage(task).map_or("other", |(s, _)| s);
        let label = match stage {
            "review" => {
                let is_recheck = nonempty(&task.review_of)
                    .and_then(|raw| {
                        let hint = flow_records::strip_task_prefix(raw);
                        attr.code_to_idx
                            .get(&code_key(hint))
                            .or_else(|| attr.id_to_idx.get(hint))
                            .copied()
                    })
                    .filter(|&target| attr.req_of[target] == Some(ri))
                    .is_some_and(|target| {
                        attr.chains[target].depth >= 1
                            || attr.chains[target].recorded
                            || attr
                                .reviews_by_task
                                .get(input.tasks[target].base.id.as_str())
                                .is_some_and(|revs| !revs.is_empty())
                    })
                    || attr.chains[ti].depth >= 1
                    || attr.chains[ti].recorded;
                if is_recheck {
                    "复审中"
                } else {
                    "审查中"
                }
            }
            "plan" => "方案中",
            "verify" => "验证中",
            "deliver" => "交付中",
            _ => "开发中",
        };
        return Some(if queued_count > 0 {
            format!("{label} · 排队 {queued_count} 项")
        } else {
            label.to_string()
        });
    }
    if verify_running {
        return Some("验证中".to_string());
    }
    if blocked_count > 0 {
        return Some("受阻".to_string());
    }
    if verify_failed {
        return Some("验证失败".to_string());
    }
    if quota_count > 0 {
        return Some("等待额度恢复".to_string());
    }
    if queued_count >= 2 {
        return Some(format!("排队 {queued_count} 项"));
    }
    if queued_count > 0 {
        return Some("排队中".to_string());
    }
    // 檢查末端未取消開發分支是否最新審查為 rework（待派返工）。
    let reworked_parents: HashSet<usize> = tidxs
        .iter()
        .copied()
        .filter(|&i| input.tasks[i].base.status != "cancelled")
        .filter_map(|i| attr.chains[i].parent)
        .collect();
    let has_open_rework = tidxs.iter().copied().any(|ti| {
        let t = &input.tasks[ti].base;
        t.status != "cancelled"
            && !reworked_parents.contains(&ti)
            && plan::is_branch_stage(t)
            && attr
                .reviews_by_task
                .get(t.id.as_str())
                .and_then(|revs| revs.last())
                .is_some_and(|rev| rev.base.verdict == "rework")
    });
    if has_open_rework {
        return Some("待返工".to_string());
    }
    if any_batch_merged {
        return Some("已合入".to_string());
    }
    if task_count > 0 && done_count == task_count {
        return Some("已完成".to_string());
    }
    None
}

struct TimedNodeEntry {
    sort_time: u64,
    kind_rank: u8,
    seq: usize,
    node: DiagramNode,
    /// 用於同列並行分組（只有 `Some(TaskRowMeta)` 的任務節點可與相鄰同階段任務併列）。
    task_group: Option<TaskGroupMeta>,
}

struct TaskGroupMeta {
    task_idx: usize,
    root_idx: usize,
    stage: &'static str,
    batch_id: Option<String>,
    overlap_start: u64,
    /// `None` 表示舊資料已結束但缺少 `finished_at`：必須獨立一列，不參與併列。
    overlap_end: Option<u64>,
}

fn build_selected(ri: usize, input: &DiagramInput, attr: &AttributedData<'_>) -> DiagramSelected {
    let req = &input.requirements[ri];
    let original = nonempty(&req.quote).map(str::to_string);
    let tidxs = attr.by_req.get(&ri).map(Vec::as_slice).unwrap_or(&[]);
    let in_req: HashSet<usize> = tidxs.iter().copied().collect();

    let mut timed: Vec<TimedNodeEntry> = Vec::new();
    let mut seq_counter = 0usize;
    let mut next_seq = || {
        let s = seq_counter;
        seq_counter += 1;
        s
    };

    let mut edges: Vec<DiagramEdge> = Vec::new();
    let mut details: BTreeMap<String, DiagramDetail> = BTreeMap::new();
    let mut linked_task_codes: HashSet<String> = HashSet::new();
    if let Some(steps) = attr.steps_by_req.get(&ri) {
        for s in steps {
            if let Some(code) = nonempty(&s.task_code) {
                if let Some(&ti) = attr.code_to_idx.get(&code_key(code)) {
                    if in_req.contains(&ti) && input.tasks[ti].base.status != "cancelled" {
                        linked_task_codes.insert(s.id.to_ascii_uppercase());
                    }
                }
            }
        }
    }

    // 1. 任務節點與其審查節點。
    for &ti in tidxs {
        let row = &input.tasks[ti];
        let task = &row.base;
        let node_id = attr.node_ids[ti].clone();
        let stage = plan::task_stage(task).map_or("other", |(s, _)| s);
        let attempts = attr
            .attempts_by_task
            .get(task.id.as_str())
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let owner_member = nonempty(&task.assignee)
            .and_then(|sid| attr.members_map.get(sid))
            .copied();
        let has_blocked_report = input
            .task_events
            .get(&task.id)
            .is_some_and(|ev| ev.latest_blocked.is_some());
        let has_stall = attr.stall_incident_tasks.contains(task.id.as_str());
        let has_recorded_write = input.first_written_at.contains_key(&task.id);
        let (state, quota) = diagram_task_state(
            task,
            attempts,
            has_recorded_write,
            owner_member,
            has_blocked_report,
            has_stall,
        );

        let started_at = if state == "queued" {
            None
        } else {
            task.delivered_at
                .or_else(|| task_first_written_at(&task.id, input, attempts))
        };
        let waiting_for_task = if state == "queued" {
            owner_member
                .and_then(|m| nonempty(&m.turn_task_id))
                .filter(|&tid| tid != task.id.as_str())
                .and_then(|tid| attr.id_to_idx.get(tid).copied())
                .map(|idx| &input.tasks[idx].base)
                .filter(|other| is_open_task(other) && !other.code.trim().is_empty())
                .map(|other| other.code.clone())
        } else {
            None
        };
        let is_ended = matches!(task.status.as_str(), "done" | "cancelled");
        // 舊資料已結束無 finished_at 時保持 null，不憑 updated_at 猜耗時。
        let ended_at = if is_ended { task.finished_at } else { None };
        let ev_summary = input.task_events.get(&task.id);
        let result = if task.status == "done" {
            ev_summary.and_then(|ev| ev.done_result.clone())
        } else {
            None
        };
        let changes = if task.status == "done" {
            ev_summary.and_then(|ev| ev.done_changes.clone())
        } else {
            None
        };
        let chain = &attr.chains[ti];
        let round = (!chain.broken).then_some(chain.depth + 1);
        let rework_of = chain
            .parent
            .filter(|p| in_req.contains(p))
            .map(|p| attr.node_ids[p].clone());
        let review_of = nonempty(&task.review_of).and_then(|raw| {
            let hint = flow_records::strip_task_prefix(raw);
            let target = attr
                .code_to_idx
                .get(&code_key(hint))
                .or_else(|| attr.id_to_idx.get(hint))
                .copied()?;
            (target != ti && in_req.contains(&target)).then(|| attr.node_ids[target].clone())
        });
        let batch_id = attr.eff_batch[ti].and_then(|bid| {
            input
                .batches
                .iter()
                .find(|b| b.id == bid)
                .map(|b| b.id.clone())
        });
        // 模型：有派工／完成快照時優先用快照；執行中（未結束）才退回成員目前模型；舊歷史缺值省略。
        let model = nonempty(&row.assigned_model)
            .map(str::to_string)
            .or_else(|| {
                (!is_ended)
                    .then(|| owner_member.and_then(|m| m.model.clone()))
                    .flatten()
            });

        let overlap_start = started_at.unwrap_or(task.created_at);
        let overlap_end = if is_ended {
            task.finished_at
        } else {
            Some(u64::MAX)
        };
        let sort_time = task.created_at;
        timed.push(TimedNodeEntry {
            sort_time,
            kind_rank: 4,
            seq: next_seq(),
            node: DiagramNode::Task(DiagramTaskNode {
                id: node_id.clone(),
                kind: "task",
                title: task.title.clone(),
                stage,
                state,
                owner_id: nonempty(&task.assignee).map(str::to_string),
                started_at,
                ended_at,
                result,
                task_code: task.code.clone(),
                batch_id: batch_id.clone(),
                round,
                rework_of,
                review_of,
                quota,
                changes,
                model,
                waiting_for_task,
            }),
            task_group: Some(TaskGroupMeta {
                task_idx: ti,
                root_idx: chain.root,
                stage,
                batch_id,
                overlap_start,
                overlap_end,
            }),
        });

        // 任務詳情：只給有實際記錄者。
        let task_files = if task.status == "done" {
            ev_summary
                .map(|ev| ev.done_files.clone())
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        let detail_in = input.selected_task_details.get(&task.id);
        let instruction = detail_in.and_then(|d| {
            nonempty(&d.prompt)
                .or_else(|| nonempty(&d.dispatch_prompt))
                .map(str::to_string)
        });
        let current_action = (!is_ended && state == "running")
            .then(|| {
                owner_member
                    .filter(|m| m.turn_task_id.as_deref() == Some(task.id.as_str()))
                    .and_then(|m| m.current_action.clone())
            })
            .flatten();
        let ev_list = detail_in.map(|d| d.events.clone()).unwrap_or_default();
        if instruction.is_some()
            || current_action.is_some()
            || !ev_list.is_empty()
            || !task_files.is_empty()
        {
            details.insert(
                node_id.clone(),
                DiagramDetail {
                    instruction,
                    current_action,
                    events: ev_list,
                    files: task_files.clone(),
                },
            );
        }

        // 該任務的驗收節點與退回線。
        if let Some(revs) = attr.reviews_by_task.get(task.id.as_str()) {
            for rev in revs {
                let rev_id = format!("review:{}", rev.base.id);
                let reason = nonempty(&rev.reason).map(str::to_string);
                if rev.base.verdict == "rework" {
                    edges.push(DiagramEdge {
                        kind: "return",
                        source: rev_id.clone(),
                        target: node_id.clone(),
                    });
                }
                if reason.is_some() || !task_files.is_empty() {
                    let rev_events = match (&reason, rev.base.verdict.as_str()) {
                        (Some(r), "rework") => vec![DiagramDetailEvent {
                            at: rev.base.created_at,
                            text: format!("退回：{r}"),
                        }],
                        (Some(r), _) => vec![DiagramDetailEvent {
                            at: rev.base.created_at,
                            text: format!("通过：{r}"),
                        }],
                        (None, _) => Vec::new(),
                    };
                    details.insert(
                        rev_id.clone(),
                        DiagramDetail {
                            instruction: reason.clone(),
                            current_action: None,
                            events: rev_events,
                            files: task_files.clone(),
                        },
                    );
                }
                timed.push(TimedNodeEntry {
                    sort_time: rev.base.created_at,
                    kind_rank: 0,
                    seq: next_seq(),
                    node: DiagramNode::Review(DiagramReviewNode {
                        id: rev_id,
                        kind: "review",
                        title: "验收".to_string(),
                        stage: "review",
                        state: rev.base.verdict.clone(),
                        owner_id: nonempty(&rev.base.reviewer).map(str::to_string),
                        started_at: Some(rev.base.created_at),
                        ended_at: Some(rev.base.created_at),
                        result: None,
                        of: node_id.clone(),
                        counts: DiagramReviewCounts {
                            must: rev.base.must,
                            should: rev.base.should,
                            optional: rev.base.optional,
                        },
                        reason,
                    }),
                    task_group: None,
                });
            }
        }
    }

    // 2. 批次的整合驗證與合入節點。
    if let Some(bidxs) = attr.batches_by_req.get(&ri) {
        for &bi in bidxs {
            let batch = &input.batches[bi];
            let matched_jobs =
                match_batch_verify_jobs(batch, &input.verifies, &input.verify_names, &attr.leaders);
            for job in matched_jobs {
                let title = if job.name.trim().is_empty() {
                    "整合验证".to_string()
                } else {
                    job.name.clone()
                };
                timed.push(TimedNodeEntry {
                    sort_time: job.queued_at,
                    kind_rank: 1,
                    seq: next_seq(),
                    node: DiagramNode::Verify(DiagramVerifyNode {
                        id: format!("verify:{}:{}", batch.id, job.id),
                        kind: "verify",
                        title,
                        stage: "verify",
                        state: verify_state_str(&job.status),
                        owner_id: None,
                        started_at: Some(job.queued_at),
                        ended_at: job.finished_at,
                        result: None,
                        batch_id: Some(batch.id.clone()),
                        job_id: job.id.clone(),
                    }),
                    task_group: None,
                });
            }
            if batch.status == "merged" {
                let at = batch.ended_at.unwrap_or(batch.updated_at);
                let title = if batch.title.trim().is_empty() {
                    format!("{} 合入", batch.id)
                } else if batch.title.contains("合入") {
                    batch.title.clone()
                } else {
                    format!("{} 合入", batch.title.trim())
                };
                timed.push(TimedNodeEntry {
                    sort_time: at,
                    kind_rank: 2,
                    seq: next_seq(),
                    node: DiagramNode::Merge(DiagramMergeNode {
                        id: format!("merge:{}", batch.id),
                        kind: "merge",
                        title,
                        stage: "deliver",
                        state: "done",
                        owner_id: None,
                        started_at: Some(at),
                        ended_at: Some(at),
                        result: None,
                        batch_id: Some(batch.id.clone()),
                        merged_commit: nonempty(&batch.merged_commit).map(str::to_string),
                    }),
                    task_group: None,
                });
            }
        }
    }

    // 3. 共同等待與關卡節點（保留開啟、已決定與已取消歷史）。
    if let Some(waits) = attr.waits_by_req.get(&ri) {
        for wait in waits {
            let parsed_gate = parse_gate_json(wait.gate_json.as_deref());
            let gate_type = parsed_gate.as_ref().map(|g| g.gate_type.clone());
            let document = parsed_gate.as_ref().and_then(|g| g.document.clone());
            let (stage, target, returns, candidate_ids) = match gate_type.as_deref() {
                Some("plan") => ("plan", None, Vec::new(), Vec::new()),
                Some("rework") => {
                    let target_ti = parsed_gate
                        .as_ref()
                        .and_then(|g| g.rework_task_hint.as_deref())
                        .and_then(|hint| {
                            attr.id_to_idx
                                .get(hint)
                                .or_else(|| attr.code_to_idx.get(&code_key(hint)))
                                .copied()
                        })
                        .or_else(|| {
                            wait.targets.iter().find_map(|raw| {
                                let (RefKind::Task, id) = split_ref(raw)? else {
                                    return None;
                                };
                                attr.code_to_idx.get(&code_key(id)).copied()
                            })
                        })
                        .filter(|ti| in_req.contains(ti));
                    let target_node = target_ti.map(|ti| attr.node_ids[ti].clone());
                    let returns = target_ti
                        .map(|ti| {
                            consecutive_rework_review_ids(
                                ti,
                                ri,
                                &attr.req_of,
                                &attr.chains,
                                &input.tasks,
                                &attr.reviews_by_task,
                                parsed_gate
                                    .as_ref()
                                    .and_then(|g| g.rework_review_id.as_deref()),
                            )
                        })
                        .unwrap_or_default();
                    let original_owner =
                        target_ti.and_then(|ti| nonempty(&input.tasks[ti].base.assignee));
                    let candidate_ids = if wait.state == "open" {
                        input
                            .members
                            .iter()
                            .filter(|m| {
                                !attr.leaders.contains(m.id.as_str())
                                    && !m.on_vacation
                                    && Some(m.id.as_str()) != original_owner
                            })
                            .map(|m| m.id.clone())
                            .collect()
                    } else {
                        Vec::new()
                    };
                    ("review", target_node, returns, candidate_ids)
                }
                _ => {
                    let inferred_stage = wait
                        .targets
                        .iter()
                        .find_map(|raw| match split_ref(raw)? {
                            (RefKind::Step, id) => input
                                .steps
                                .iter()
                                .find(|s| s.id.eq_ignore_ascii_case(id))
                                .and_then(|s| flow_records::stored_stage(Some(&s.stage))),
                            (RefKind::Task, id) => attr
                                .code_to_idx
                                .get(&code_key(id))
                                .and_then(|&ti| plan::task_stage(&input.tasks[ti].base))
                                .map(|(s, _)| s),
                            _ => None,
                        })
                        .unwrap_or("other");
                    (inferred_stage, None, Vec::new(), Vec::new())
                }
            };
            timed.push(TimedNodeEntry {
                sort_time: wait.created_at,
                kind_rank: 3,
                seq: next_seq(),
                node: DiagramNode::Wait(DiagramWaitNode {
                    id: format!("wait:{}", wait.id),
                    kind: "wait",
                    title: wait.question.clone(),
                    stage,
                    state: wait.state.clone(),
                    owner_id: None,
                    started_at: Some(wait.created_at),
                    ended_at: (wait.state != "open").then_some(wait.resolved_at).flatten(),
                    result: None,
                    wait_id: wait.id.clone(),
                    revision: wait.revision,
                    gate_type,
                    resolution: wait.resolution.clone(),
                    options: wait.options.clone(),
                    document,
                    returns,
                    candidate_ids,
                    target,
                }),
                task_group: None,
            });
        }
    }

    // 4. 未掛任務的 planned / skipped 步驟節點（放最後，各自一列）。
    let mut planned_steps: Vec<(&StepRow, DiagramStepNode)> = Vec::new();
    let mut has_planned_step = false;
    if let Some(steps) = attr.steps_by_req.get(&ri) {
        for step in steps {
            if step.state == "cancelled"
                || linked_task_codes.contains(&step.id.to_ascii_uppercase())
            {
                continue;
            }
            if !matches!(step.state.as_str(), "planned" | "skipped") {
                continue;
            }
            let stage = flow_records::stored_stage(Some(&step.stage)).unwrap_or("other");
            let title = nonempty(&step.name)
                .map(str::to_string)
                .unwrap_or_else(|| flow_records::stage_label(stage).to_string());
            let (state, result) = if step.state == "skipped" {
                ("cancelled", Some("不适用".to_string()))
            } else {
                has_planned_step = true;
                ("planned", None)
            };
            planned_steps.push((
                *step,
                DiagramStepNode {
                    id: format!("step:{}", step.id),
                    kind: "step",
                    title,
                    stage,
                    state,
                    owner_id: None,
                    started_at: None,
                    ended_at: None,
                    result,
                },
            ));
        }
    }
    planned_steps.sort_by(|(a, _), (b, _)| {
        let sa = plan::stage_index(flow_records::stored_stage(Some(&a.stage)).unwrap_or("other"));
        let sb = plan::stage_index(flow_records::stored_stage(Some(&b.stage)).unwrap_or("other"));
        sa.cmp(&sb)
            .then_with(|| id_number(&a.id).cmp(&id_number(&b.id)))
            .then_with(|| a.id.cmp(&b.id))
    });

    // 排序與非傳遞重疊分列（next_start < group_earliest_end）。
    timed.sort_by(|a, b| {
        a.sort_time
            .cmp(&b.sort_time)
            .then_with(|| a.kind_rank.cmp(&b.kind_rank))
            .then_with(|| a.seq.cmp(&b.seq))
    });

    // 先收集顯式依賴對應的節點 ID，避免顯式先後的兩個同階段任務被併進同一列，並在最後輸出 after 邊。
    let resolve_dep_endpoint = |raw: &str| -> Option<String> {
        let (kind, id) = split_ref(raw)?;
        match kind {
            RefKind::Task => {
                let &ti = attr.code_to_idx.get(&code_key(id))?;
                in_req.contains(&ti).then(|| attr.node_ids[ti].clone())
            }
            RefKind::Step => {
                let step = input.steps.iter().find(|s| s.id.eq_ignore_ascii_case(id))?;
                if !step.requirement_id.eq_ignore_ascii_case(&req.id) {
                    return None;
                }
                if let Some(code) = nonempty(&step.task_code) {
                    if let Some(&ti) = attr.code_to_idx.get(&code_key(code)) {
                        if in_req.contains(&ti) && input.tasks[ti].base.status != "cancelled" {
                            return Some(attr.node_ids[ti].clone());
                        }
                    }
                }
                Some(format!("step:{}", step.id))
            }
            RefKind::Wait => attr
                .waits_by_req
                .get(&ri)
                .and_then(|ws| ws.iter().find(|w| w.id.eq_ignore_ascii_case(id)))
                .map(|w| format!("wait:{}", w.id)),
            RefKind::Requirement => None,
        }
    };

    let mut explicit_after_pairs: HashSet<(String, String)> = HashSet::new();
    let mut pending_after_edges: Vec<DiagramEdge> = Vec::new();
    for dep in &input.dependencies {
        if dep.removed_at.is_some() {
            continue;
        }
        if let (Some(src), Some(dst)) = (
            resolve_dep_endpoint(&dep.before_ref),
            resolve_dep_endpoint(&dep.after_ref),
        ) {
            if src != dst && explicit_after_pairs.insert((src.clone(), dst.clone())) {
                pending_after_edges.push(DiagramEdge {
                    kind: "after",
                    source: src,
                    target: dst,
                });
            }
        }
    }

    let mut nodes: Vec<DiagramNode> = Vec::with_capacity(timed.len() + planned_steps.len());
    let mut rows: Vec<Vec<String>> = Vec::new();

    struct CurrentRowGroup {
        stage: &'static str,
        batch_id: Option<String>,
        earliest_end: u64,
        roots: Vec<usize>,
        node_ids: Vec<String>,
    }
    let mut open_group: Option<CurrentRowGroup> = None;

    for entry in timed {
        let nid = entry.node.id().to_string();
        let can_join = match (&open_group, &entry.task_group) {
            (Some(grp), Some(meta)) => {
                if let Some(end) = meta.overlap_end {
                    let same_stage = grp.stage == meta.stage;
                    let compat_batch = match (&grp.batch_id, &meta.batch_id) {
                        (Some(a), Some(b)) => a == b,
                        _ => true,
                    };
                    let disjoint_chain = !grp.roots.contains(&meta.root_idx);
                    let no_explicit_order = !grp.node_ids.iter().any(|prev| {
                        explicit_after_pairs.contains(&(prev.clone(), nid.clone()))
                            || explicit_after_pairs.contains(&(nid.clone(), prev.clone()))
                    });
                    let overlaps = meta.overlap_start < grp.earliest_end;
                    let _ = end;
                    same_stage && compat_batch && disjoint_chain && no_explicit_order && overlaps
                } else {
                    false
                }
            }
            _ => false,
        };

        if can_join {
            let grp = open_group.as_mut().unwrap();
            let meta = entry.task_group.as_ref().unwrap();
            grp.earliest_end = grp.earliest_end.min(meta.overlap_end.unwrap());
            if grp.batch_id.is_none() {
                grp.batch_id = meta.batch_id.clone();
            }
            grp.roots.push(meta.root_idx);
            grp.node_ids.push(nid.clone());
            rows.last_mut().unwrap().push(nid);
        } else {
            open_group = entry.task_group.and_then(|meta| {
                let end = meta.overlap_end?;
                let _ = meta.task_idx;
                Some(CurrentRowGroup {
                    stage: meta.stage,
                    batch_id: meta.batch_id,
                    earliest_end: end,
                    roots: vec![meta.root_idx],
                    node_ids: vec![nid.clone()],
                })
            });
            rows.push(vec![nid]);
        }
        nodes.push(entry.node);
    }

    for (_, step_node) in planned_steps {
        rows.push(vec![step_node.id.clone()]);
        nodes.push(DiagramNode::Step(step_node));
    }

    let present_ids: HashSet<&str> = nodes.iter().map(DiagramNode::id).collect();
    for edge in pending_after_edges {
        if present_ids.contains(edge.source.as_str()) && present_ids.contains(edge.target.as_str())
        {
            edges.push(edge);
        }
    }

    // 已有明確計畫步驟時優先顯示計畫步驟，不重複顯示 next_hint；否則僅最後一筆未取消派工有填時才顯示。
    let next = if has_planned_step {
        None
    } else {
        tidxs
            .iter()
            .rev()
            .copied()
            .find(|&ti| input.tasks[ti].base.status != "cancelled")
            .and_then(|ti| nonempty(&input.tasks[ti].next_hint).map(str::to_string))
    };

    DiagramSelected {
        id: req.id.clone(),
        original,
        next,
        nodes,
        rows,
        edges,
        details,
    }
}

/// 純函式投影（不依賴快取，供單元測試直接構造 `DiagramInput` 驗證）。
#[cfg(test)]
pub(super) fn project_diagram(
    input: &DiagramInput,
    now_ms: u64,
) -> std::result::Result<DiagramSnapshot, DiagramError> {
    let mut dummy_cache = HashMap::new();
    let (snap, _) = project_diagram_cached(input, now_ms, &mut dummy_cache)?;
    Ok(snap)
}

fn project_diagram_cached(
    input: &DiagramInput,
    now_ms: u64,
    row_cache: &mut HashMap<String, (u64, DiagramRequirementRow)>,
) -> std::result::Result<(DiagramSnapshot, usize), DiagramError> {
    let attr = attribute(input);

    let mut open_rows: Vec<DiagramRequirementRow> = Vec::new();
    let mut ended_rows: Vec<DiagramRequirementRow> = Vec::new();
    let mut recomputed = 0usize;
    let mut keep_ids: HashSet<String> = HashSet::with_capacity(input.requirements.len());

    for (ri, req) in input.requirements.iter().enumerate() {
        keep_ids.insert(req.id.clone());
        let fp = requirement_fingerprint(ri, input, &attr);
        let row = match row_cache.get(&req.id) {
            Some((cached_fp, cached_row)) if *cached_fp == fp => cached_row.clone(),
            _ => {
                recomputed += 1;
                let built = build_requirement_row(ri, input, &attr);
                row_cache.insert(req.id.clone(), (fp, built.clone()));
                built
            }
        };
        if req.status == "open" {
            open_rows.push(row);
        } else {
            ended_rows.push(row);
        }
    }
    row_cache.retain(|id, _| keep_ids.contains(id));

    // 開放需求排序：有無待處理優先 → updatedAt 降序 → 需求數字升序 → ID 升序。
    open_rows.sort_by(|a, b| {
        b.pending_wait_ids
            .is_empty()
            .not()
            .cmp(&a.pending_wait_ids.is_empty().not())
            .then_with(|| b.updated_at.cmp(&a.updated_at))
            .then_with(|| id_number(&a.id).cmp(&id_number(&b.id)))
            .then_with(|| a.id.cmp(&b.id))
    });

    // 已結束需求排序：finishedAt（缺時用 updatedAt）降序 → updatedAt 降序 → 需求數字升序。
    ended_rows.sort_by(|a, b| {
        let fa = a.finished_at.unwrap_or(a.updated_at);
        let fb = b.finished_at.unwrap_or(b.updated_at);
        fb.cmp(&fa)
            .then_with(|| b.updated_at.cmp(&a.updated_at))
            .then_with(|| id_number(&a.id).cmp(&id_number(&b.id)))
            .then_with(|| a.id.cmp(&b.id))
    });

    let mut unique_pending: HashSet<&str> = HashSet::new();
    for row in &open_rows {
        for wid in &row.pending_wait_ids {
            unique_pending.insert(wid.as_str());
        }
    }
    let pending_count = unique_pending.len();

    let selected_ri = match input
        .selected_hint
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(hint) => {
            let found = dashboard::find_requirement(&input.requirements, hint)
                .and_then(|r| input.requirements.iter().position(|x| x.id == r.id));
            match found {
                Some(ri) => Some(ri),
                None => return Err(DiagramError::RequirementNotFound(hint.to_string())),
            }
        }
        None => open_rows
            .first()
            .and_then(|first| input.requirements.iter().position(|r| r.id == first.id)),
    };

    let selected = selected_ri.map(|ri| build_selected(ri, input, &attr));

    let ended_total = ended_rows.len();
    let ended_items = if input.ended_limit == 0 {
        Vec::new()
    } else {
        ended_rows
            .into_iter()
            .take(input.ended_limit.min(ENDED_MAX))
            .collect()
    };

    let members = input
        .members
        .iter()
        .map(|m| DiagramMember {
            id: m.id.clone(),
            name: m.name.clone(),
            agent: m.agent.clone(),
            model: m.model.clone(),
        })
        .collect();

    Ok((
        DiagramSnapshot {
            schema: FLOW_SCHEMA,
            team_id: input.team_id.clone(),
            revision: input.revision,
            as_of: now_ms,
            pending_count,
            members,
            requirements: open_rows,
            ended: DiagramEnded {
                total: ended_total,
                items: ended_items,
            },
            selected,
        },
        recomputed,
    ))
}

use std::ops::Not;

// ───────────────────────────── 資料庫讀取與增量快取 ─────────────────────────────

fn read_diagram_tasks(conn: &Connection, team_id: &str) -> Result<Vec<DiagramTaskRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, code, title, status, assignee_session_id, requirement_id, batch_id, rework_of,
                queue_id, wait_reason, created_at, updated_at, delivered_at, finished_at,
                stage, stage_name, review_of, next_hint, assigned_model
         FROM team_tasks WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(DiagramTaskRow {
                base: FlowTask {
                    id: row.get(0)?,
                    code: row.get(1)?,
                    title: row.get(2)?,
                    status: row.get(3)?,
                    assignee: row.get(4)?,
                    requirement_id: row.get(5)?,
                    batch_id: row.get(6)?,
                    rework_of: row.get(7)?,
                    queue_id: row.get(8)?,
                    wait_reason: row.get(9)?,
                    created_at: row.get::<_, i64>(10)?.max(0) as u64,
                    updated_at: row.get::<_, i64>(11)?.max(0) as u64,
                    delivered_at: opt_u64(row.get(12)?),
                    finished_at: opt_u64(row.get(13)?),
                    stage: row.get(14)?,
                    stage_name: row.get(15)?,
                    review_of: row.get(16)?,
                },
                next_hint: row.get(17)?,
                assigned_model: row.get(18)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_first_written_at(conn: &Connection, team_id: &str) -> Result<HashMap<String, u64>> {
    let mut stmt = conn.prepare(
        "SELECT task_id, MIN(written_at)
         FROM team_task_attempts
         WHERE team_id = ?1 AND write_state = 'written' AND written_at IS NOT NULL
         GROUP BY task_id",
    )?;
    let mut out = HashMap::new();
    let rows = stmt.query_map([team_id], |row| {
        Ok((row.get::<_, String>(0)?, opt_u64(row.get(1)?)))
    })?;
    for item in rows {
        let (tid, at) = item?;
        if let Some(ts) = at {
            out.insert(tid, ts);
        }
    }
    Ok(out)
}

fn read_diagram_reviews(conn: &Connection, team_id: &str) -> Result<Vec<DiagramReviewRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, task_id, reviewer_session_id, verdict, must_count, should_count, optional_count, created_at, reason
         FROM team_task_reviews WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(DiagramReviewRow {
                base: FlowReview {
                    id: row.get(0)?,
                    task_id: row.get(1)?,
                    reviewer: row.get(2)?,
                    verdict: row.get(3)?,
                    must: row.get::<_, i64>(4)?.max(0) as u64,
                    should: row.get::<_, i64>(5)?.max(0) as u64,
                    optional: row.get::<_, i64>(6)?.max(0) as u64,
                    created_at: row.get::<_, i64>(7)?.max(0) as u64,
                },
                reason: row.get(8)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn extract_structured_diff(val: &Value) -> (Option<DiagramChanges>, Vec<DiagramFileChange>) {
    let mut files = Vec::new();
    if let Some(arr) = val
        .get("diffFiles")
        .or_else(|| val.get("files"))
        .and_then(Value::as_array)
    {
        for item in arr {
            if let (Some(path), Some(added), Some(removed)) = (
                item.get("path").and_then(Value::as_str),
                item.get("added").and_then(Value::as_u64),
                item.get("removed").and_then(Value::as_u64),
            ) {
                if !path.trim().is_empty() {
                    files.push(DiagramFileChange {
                        path: path.trim().to_string(),
                        added,
                        removed,
                    });
                }
            }
        }
    }
    let changes = if let Some(obj) = val
        .get("diff")
        .or_else(|| val.get("changes"))
        .and_then(Value::as_object)
    {
        match (
            obj.get("added").and_then(Value::as_u64),
            obj.get("removed").and_then(Value::as_u64),
        ) {
            (Some(added), Some(removed)) => Some(DiagramChanges { added, removed }),
            _ => None,
        }
    } else if !files.is_empty() {
        Some(DiagramChanges {
            added: files.iter().map(|f| f.added).sum(),
            removed: files.iter().map(|f| f.removed).sum(),
        })
    } else {
        None
    };
    (changes, files)
}

fn concise_result_line(val: &Value) -> Option<String> {
    let raw = val
        .get("summary")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            val.get("text")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        })?;
    let line = raw
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())?
        .to_string();
    Some(if line.chars().count() > 200 {
        format!("{}…", line.chars().take(199).collect::<String>())
    } else {
        line
    })
}

struct RawIncrementalEvent {
    seq: i64,
    kind: String,
    session_id: Option<String>,
    task_id: Option<String>,
    created_at: u64,
    payload: Option<String>,
}

struct RawIncrementalBatch {
    team_created_at: u64,
    max_seq: i64,
    reset: bool,
    rows: Vec<RawIncrementalEvent>,
}

struct RawApprovalRow {
    seq: i64,
    session_id: Option<String>,
    task_id: Option<String>,
    created_at: u64,
    payload: String,
}

struct RawSelectedTaskEvents {
    prompt: Option<String>,
    dispatch_payloads: Vec<String>,
    visible_events: Vec<(i64, String, u64, String)>,
}

enum ParsedEventEffect {
    TaskTouch,
    TaskDone {
        result: Option<String>,
        changes: Option<DiagramChanges>,
        files: Vec<DiagramFileChange>,
    },
    TaskBlocked {
        waiting_on: Option<String>,
        summary: Option<String>,
    },
    RequirementUpdate(String),
    BatchUpdate(String),
}

struct ParsedIncrementalEvent {
    seq: i64,
    session_id: Option<String>,
    task_id: Option<String>,
    created_at: u64,
    effect: ParsedEventEffect,
}

struct ParsedIncrementalBatch {
    team_created_at: u64,
    max_seq: i64,
    reset: bool,
    events: Vec<ParsedIncrementalEvent>,
}

/// 持有資料庫鎖期間只取原始欄位（不同時持有 `DiagramCache` 鎖），不做 `COUNT(*)`，也不在鎖內解析 JSON。
fn read_raw_incremental_events(
    conn: &Connection,
    team_id: &str,
    team_created_at: u64,
    cached_team_created_at: u64,
    cached_scanned_seq: i64,
) -> Result<RawIncrementalBatch> {
    let max_seq: i64 = conn.query_row(
        "SELECT COALESCE(MAX(seq), 0) FROM team_events WHERE team_id = ?1",
        [team_id],
        |row| row.get(0),
    )?;
    let reset = cached_team_created_at != team_created_at || max_seq < cached_scanned_seq;
    let since_seq = if reset { 0 } else { cached_scanned_seq };
    if !reset && max_seq == since_seq {
        return Ok(RawIncrementalBatch {
            team_created_at,
            max_seq,
            reset: false,
            rows: Vec::new(),
        });
    }
    let mut stmt = conn.prepare(
        "SELECT seq, kind, session_id, task_id, created_at,
                CASE WHEN kind IN ('task_done', 'task_blocked', 'requirement_update', 'batch_update')
                     THEN payload_json END
         FROM team_events
         WHERE team_id = ?1 AND seq > ?2
           AND (task_id IS NOT NULL OR kind IN ('requirement_update', 'batch_update'))
         ORDER BY seq ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id, since_seq], |row| {
            Ok(RawIncrementalEvent {
                seq: row.get(0)?,
                kind: row.get(1)?,
                session_id: row.get(2)?,
                task_id: row.get(3)?,
                created_at: row.get::<_, i64>(4)?.max(0) as u64,
                payload: row.get(5)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(RawIncrementalBatch {
        team_created_at,
        max_seq,
        reset,
        rows,
    })
}

/// 在同時釋放資料庫鎖與 `DiagramCache` 鎖的狀態下解析增量事件 JSON。
fn parse_raw_incremental_events(batch: RawIncrementalBatch) -> ParsedIncrementalBatch {
    let mut events = Vec::with_capacity(batch.rows.len());
    for row in batch.rows {
        if row.task_id.is_some() {
            let mut effect = ParsedEventEffect::TaskTouch;
            if let Some(raw) = row.payload.as_deref() {
                if let Ok(val) = serde_json::from_str::<Value>(raw) {
                    match row.kind.as_str() {
                        "task_done" => {
                            let result = concise_result_line(&val);
                            let (changes, files) = extract_structured_diff(&val);
                            effect = ParsedEventEffect::TaskDone {
                                result,
                                changes,
                                files,
                            };
                        }
                        "task_blocked" => {
                            let waiting_on = val["waitingOn"]
                                .as_str()
                                .and_then(flow_records::stored_waiting_on)
                                .map(str::to_string);
                            let summary = val["summary"].as_str().map(str::to_string);
                            effect = ParsedEventEffect::TaskBlocked {
                                waiting_on,
                                summary,
                            };
                        }
                        _ => {}
                    }
                }
            }
            events.push(ParsedIncrementalEvent {
                seq: row.seq,
                session_id: row.session_id,
                task_id: row.task_id,
                created_at: row.created_at,
                effect,
            });
        } else if let Some(raw) = row.payload.as_deref() {
            if matches!(row.kind.as_str(), "requirement_update" | "batch_update") {
                let key = if row.kind == "requirement_update" {
                    "requirementId"
                } else {
                    "batchId"
                };
                if let Some(id) = serde_json::from_str::<Value>(raw)
                    .ok()
                    .and_then(|v| v[key].as_str().map(str::to_string))
                {
                    let effect = if row.kind == "requirement_update" {
                        ParsedEventEffect::RequirementUpdate(id)
                    } else {
                        ParsedEventEffect::BatchUpdate(id)
                    };
                    events.push(ParsedIncrementalEvent {
                        seq: row.seq,
                        session_id: row.session_id,
                        task_id: None,
                        created_at: row.created_at,
                        effect,
                    });
                }
            }
        }
    }
    ParsedIncrementalBatch {
        team_created_at: batch.team_created_at,
        max_seq: batch.max_seq,
        reset: batch.reset,
        events,
    }
}

/// 在只持有 `DiagramCache` 短鎖（不碰資料庫鎖）下冪等合併已解析的增量事件。
fn apply_parsed_incremental_events(cache: &mut TeamDiagramCache, batch: ParsedIncrementalBatch) {
    if batch.reset
        || cache.team_created_at != batch.team_created_at
        || batch.max_seq < cache.scanned_seq
    {
        cache.team_created_at = batch.team_created_at;
        cache.scanned_seq = 0;
        cache.task_events.clear();
        cache.blocked_waiting_user_tasks.clear();
        cache.requirement_events.clear();
        cache.batch_events.clear();
        cache.requirement_rows.clear();
        cache.pending_cache = None;
    }
    if batch.max_seq <= cache.scanned_seq {
        return;
    }
    for row in batch.events {
        if row.seq <= cache.scanned_seq {
            continue;
        }
        if let Some(tid) = row.task_id {
            let entry = cache.task_events.entry(tid.clone()).or_default();
            entry.last_seq = entry.last_seq.max(row.seq);
            entry.last_at = entry.last_at.max(row.created_at);
            match row.effect {
                ParsedEventEffect::TaskTouch => {}
                ParsedEventEffect::TaskDone {
                    result,
                    changes,
                    files,
                } => {
                    if let Some(res) = result {
                        entry.done_result = Some(res);
                    }
                    if changes.is_some() {
                        entry.done_changes = changes;
                    }
                    if !files.is_empty() {
                        entry.done_files = files;
                    }
                }
                ParsedEventEffect::TaskBlocked {
                    waiting_on,
                    summary,
                } => {
                    if waiting_on.as_deref() == Some("user") {
                        cache.blocked_waiting_user_tasks.insert(tid.clone());
                    } else {
                        cache.blocked_waiting_user_tasks.remove(&tid);
                    }
                    entry.latest_blocked = Some(FlowBlockedReport {
                        task_id: tid,
                        seq: row.seq,
                        session_id: row.session_id,
                        summary,
                        waiting_on,
                        at: row.created_at,
                    });
                }
                ParsedEventEffect::RequirementUpdate(_) | ParsedEventEffect::BatchUpdate(_) => {}
            }
        } else {
            match row.effect {
                ParsedEventEffect::RequirementUpdate(id) => {
                    cache
                        .requirement_events
                        .insert(id, (row.seq, row.created_at));
                }
                ParsedEventEffect::BatchUpdate(id) => {
                    cache.batch_events.insert(id, (row.seq, row.created_at));
                }
                _ => {}
            }
        }
    }
    cache.scanned_seq = batch.max_seq;
}

/// 走 `idx_team_events_team_kind_at` 只取原始欄位，在鎖外解析審批 JSON。
fn read_raw_open_approvals(
    conn: &Connection,
    team_id: &str,
    booted_at: u64,
) -> Result<Vec<RawApprovalRow>> {
    let mut stmt = conn.prepare(
        "SELECT seq, session_id, task_id, created_at, payload_json
         FROM team_events
         WHERE team_id = ?1 AND kind = 'approval' AND created_at >= ?2
         ORDER BY seq ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id, booted_at as i64], |row| {
            Ok(RawApprovalRow {
                seq: row.get(0)?,
                session_id: row.get(1)?,
                task_id: row.get(2)?,
                created_at: row.get::<_, i64>(3)?.max(0) as u64,
                payload: row.get(4)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn parse_raw_open_approvals(rows: Vec<RawApprovalRow>) -> Vec<FlowApproval> {
    rows.into_iter()
        .filter_map(|r| parse_approval(r.seq, r.session_id, r.task_id, &r.payload, r.created_at))
        .collect()
}

/// 只為當前選中的那一筆需求透過 `idx_team_events_task_seq` 讀取其任務的 `prompt`、最近派工與最近可見事件原始列（鎖外解析）。
fn read_raw_selected_task_details(
    conn: &Connection,
    team_id: &str,
    selected_task_ids: &HashSet<String>,
    as_of_seq: i64,
) -> Result<Vec<(String, RawSelectedTaskEvents)>> {
    if selected_task_ids.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::with_capacity(selected_task_ids.len());
    let mut prompt_stmt =
        conn.prepare("SELECT prompt FROM team_tasks WHERE id = ?1 AND team_id = ?2")?;
    let mut dispatch_stmt = conn.prepare(
        "SELECT payload_json FROM team_events
         WHERE team_id = ?1 AND task_id = ?2 AND seq <= ?3 AND kind = 'dispatch'
         ORDER BY seq DESC LIMIT 5",
    )?;
    let mut ev_stmt = conn.prepare(
        "SELECT seq, kind, created_at, payload_json FROM team_events
         WHERE team_id = ?1 AND task_id = ?2 AND seq <= ?3
           AND kind IN ('dispatch', 'member_update', 'task_progress', 'task_done', 'task_blocked', 'task_cancelled', 'recovery')
         ORDER BY seq DESC LIMIT 40",
    )?;
    for tid in selected_task_ids {
        let prompt = prompt_stmt
            .query_row(params![tid, team_id], |row| row.get::<_, Option<String>>(0))
            .optional()?
            .flatten();
        let dispatch_payloads = if nonempty(&prompt).is_none() {
            dispatch_stmt
                .query_map(params![team_id, tid, as_of_seq], |row| {
                    row.get::<_, String>(0)
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?
        } else {
            Vec::new()
        };
        let visible_events = ev_stmt
            .query_map(params![team_id, tid, as_of_seq], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?.max(0) as u64,
                    row.get::<_, String>(3)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        out.push((
            tid.clone(),
            RawSelectedTaskEvents {
                prompt,
                dispatch_payloads,
                visible_events,
            },
        ));
    }
    Ok(out)
}

fn parse_selected_task_details(
    raw_items: Vec<(String, RawSelectedTaskEvents)>,
) -> HashMap<String, SelectedTaskDetailInput> {
    let mut out = HashMap::with_capacity(raw_items.len());
    for (tid, mut raw) in raw_items {
        let dispatch_prompt = raw.dispatch_payloads.iter().find_map(|payload| {
            let val: Value = serde_json::from_str(payload).ok()?;
            val.get("prompt")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        });
        // 反向取出的最近 40 筆翻回時間正序，處理 replacedSeq 後只留最近 20 筆。
        raw.visible_events.reverse();
        let mut recent: VecDeque<(i64, DiagramDetailEvent)> = VecDeque::new();
        for (seq, kind, created_at, payload) in raw.visible_events {
            let Ok(val) = serde_json::from_str::<Value>(&payload) else {
                continue;
            };
            if kind == "task_progress" {
                if let Some(rep) = val
                    .get("replacedSeq")
                    .or_else(|| val.get("replacesSeq"))
                    .and_then(Value::as_i64)
                {
                    recent.retain(|(s, _)| *s != rep);
                }
            }
            let text = val
                .get("summary")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    val.get("text")
                        .and_then(Value::as_str)
                        .filter(|s| !s.trim().is_empty())
                });
            if let Some(t) = text {
                let first_line = t.lines().next().unwrap_or(t).trim().to_string();
                if !first_line.is_empty() {
                    if recent.len() >= DETAIL_EVENTS_LIMIT {
                        recent.pop_front();
                    }
                    recent.push_back((
                        seq,
                        DiagramDetailEvent {
                            at: created_at,
                            text: first_line,
                        },
                    ));
                }
            }
        }
        let events: Vec<DiagramDetailEvent> = recent.into_iter().map(|(_, ev)| ev).collect();
        if nonempty(&raw.prompt).is_some() || dispatch_prompt.is_some() || !events.is_empty() {
            out.insert(
                tid,
                SelectedTaskDetailInput {
                    prompt: raw.prompt,
                    dispatch_prompt,
                    events,
                },
            );
        }
    }
    out
}

/// 流程圖基礎讀取僅載入關卡輕量元資料（不把非選中需求的 128 KiB 方案正文搬進記憶體）；選中需求再按需補齊方案正文。
fn read_diagram_waits_light(conn: &Connection, team_id: &str) -> Result<Vec<WaitRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, kind, question, detail, options_json, source_session_id, source_seq,
                state, resolution_json, revision, created_at, updated_at, resolved_at, resolved_by,
                CASE WHEN gate_json IS NOT NULL
                     THEN json_object(
                         'type', json_extract(gate_json, '$.type'),
                         'taskId', json_extract(gate_json, '$.taskId'),
                         'reviewId', json_extract(gate_json, '$.reviewId'),
                         'released', json_extract(gate_json, '$.released')
                     )
                END
         FROM team_waits WHERE team_id = ?1",
    )?;
    let mut rows = stmt
        .query_map([team_id], |row| {
            let options_raw: String = row.get(4)?;
            let resolution_raw: Option<String> = row.get(8)?;
            let options: Vec<flow_waits::WaitOption> =
                serde_json::from_str(&options_raw).unwrap_or_default();
            let resolution: Option<flow_waits::WaitResolution> = resolution_raw
                .as_deref()
                .and_then(|raw| serde_json::from_str(raw).ok());
            Ok(WaitRow {
                id: row.get(0)?,
                kind: row.get(1)?,
                question: row.get(2)?,
                detail: row.get(3)?,
                options,
                source_session_id: row.get(5)?,
                source_seq: row.get(6)?,
                state: row.get(7)?,
                resolution,
                revision: row.get::<_, i64>(9)?.max(1) as u64,
                created_at: row.get::<_, i64>(10)?.max(0) as u64,
                updated_at: row.get::<_, i64>(11)?.max(0) as u64,
                resolved_at: row.get::<_, Option<i64>>(12)?.map(|at| at.max(0) as u64),
                resolved_by: row.get(13)?,
                gate_json: row.get(14)?,
                targets: Vec::new(),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    let mut targets_by_wait: HashMap<String, Vec<String>> = HashMap::new();
    let mut tstmt = conn.prepare(
        "SELECT wait_id, target_ref FROM team_wait_targets WHERE team_id = ?1 ORDER BY rowid ASC",
    )?;
    let target_rows = tstmt
        .query_map([team_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for (wait_id, target_ref) in target_rows {
        targets_by_wait.entry(wait_id).or_default().push(target_ref);
    }
    for row in &mut rows {
        if let Some(targets) = targets_by_wait.remove(&row.id) {
            row.targets = targets;
        }
    }
    rows.sort_by_cached_key(|row| {
        (
            dashboard::parse_prefixed_number(&row.id, 'D').unwrap_or(u64::MAX),
            row.id.clone(),
        )
    });
    Ok(rows)
}

fn fill_selected_wait_gate_json(
    conn: &Connection,
    team_id: &str,
    waits: &mut [WaitRow],
    selected_wait_ids: &HashSet<String>,
) -> Result<()> {
    if selected_wait_ids.is_empty() {
        return Ok(());
    }
    let mut stmt =
        conn.prepare("SELECT gate_json FROM team_waits WHERE team_id = ?1 AND id = ?2")?;
    for wait in waits.iter_mut() {
        if selected_wait_ids.contains(&wait.id) {
            if let Some(full) = stmt
                .query_row(params![team_id, wait.id], |r| r.get::<_, Option<String>>(0))
                .optional()?
                .flatten()
            {
                wait.gate_json = Some(full);
            }
        }
    }
    Ok(())
}

fn live_diagram_members(state: &AppState, team: &TeamRecord) -> Result<Vec<DiagramMemberInput>> {
    let inputs = dashboard_summary::live_member_inputs(state, team)?;
    let raw_members = load_members(&state.store, &team.id).unwrap_or_default();
    let args_by_sid: HashMap<String, Vec<String>> = raw_members
        .into_iter()
        .map(|m| (m.session_id, m.args))
        .collect();
    let actions: HashMap<String, String> = {
        let cache = MEMBER_STATUS.lock().unwrap();
        inputs
            .iter()
            .filter_map(|m| {
                let act = cache
                    .get(&m.session_id)
                    .and_then(|e| e.activity.visible.as_ref())?;
                let val = serde_json::to_value(act).ok()?;
                let kind = val.get("kind").and_then(Value::as_str).unwrap_or("");
                let text = val.get("text").and_then(Value::as_str).unwrap_or("").trim();
                if text.is_empty() {
                    return None;
                }
                let first = text.lines().next().unwrap_or(text).trim();
                let line = if kind == "command" {
                    format!("运行 {first}")
                } else {
                    first.to_string()
                };
                Some((m.session_id.clone(), line))
            })
            .collect()
    };

    Ok(inputs
        .into_iter()
        .map(|m| {
            let args = args_by_sid
                .get(&m.session_id)
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let model = member_current_model(&state.store, &m.session_id, args);
            let current_action = actions.get(&m.session_id).cloned();
            DiagramMemberInput {
                id: m.session_id,
                name: m.display_name,
                role: m.role,
                agent: m.agent,
                model,
                live_state: m.state.live_state,
                on_vacation: m.state.vacation.is_some(),
                quota: m.state.quota,
                turn_task_id: m.turn_task_id,
                current_action,
            }
        })
        .collect())
}

fn build_diagram_with_store(
    store: &Store,
    team: &TeamRecord,
    revision: u64,
    members: Vec<DiagramMemberInput>,
    verify_names: Vec<String>,
    query: &FlowQuery,
    booted_at: u64,
    now_ms: u64,
) -> std::result::Result<(DiagramSnapshot, usize), anyhow::Error> {
    // 鎖順序原則：`DiagramCache`（store.10）與 SQLite（store.0）皆作為葉鎖使用，絕不互相巢狀持有。
    let (cached_team_created_at, cached_scanned_seq) = {
        let cache_map = store.10 .0.lock().unwrap();
        cache_map
            .get(&team.id)
            .map(|c| (c.team_created_at, c.scanned_seq))
            .unwrap_or((0, 0))
    };

    // 第一段短資料庫鎖：只把原始資料列讀出資料庫，立即放掉資料庫鎖，不在鎖內解析事件 JSON。
    let (
        raw_events,
        raw_approvals,
        requirements,
        batches,
        tasks,
        first_written_at,
        attempts,
        reviews,
        steps,
        dependencies,
        waits,
        deliveries,
        leader_sessions,
        verifies,
        incidents,
    ) = {
        let conn = store.0.lock().unwrap();
        let tx = conn.unchecked_transaction()?;
        let raw_events = read_raw_incremental_events(
            &tx,
            &team.id,
            team.created_at,
            cached_team_created_at,
            cached_scanned_seq,
        )?;
        let requirements = dashboard::read_requirements(&tx, &team.id)?;
        let batches = dashboard::read_batches(&tx, &team.id)?;
        let tasks = read_diagram_tasks(&tx, &team.id)?;
        let first_written_at = read_first_written_at(&tx, &team.id)?;
        let attempts = read_live_attempts(&tx, &team.id)?;
        let reviews = read_diagram_reviews(&tx, &team.id)?;
        let steps = flow_records::read_steps(&tx, &team.id)?;
        let dependencies = flow_records::read_dependencies(&tx, &team.id, false)?;
        let waits = read_diagram_waits_light(&tx, &team.id)?;
        let deliveries = flow_deliveries::read_deliveries(&tx, &team.id)?;
        let leader_sessions = read_leader_sessions(&tx, &team.id)?;
        let verifies = read_verifies(&tx, &team.id)
            .map(|(v, _, _)| v)
            .unwrap_or_default();
        let incidents = dashboard_summary::read_open_incidents(&tx, &team.id).unwrap_or_default();
        let raw_approvals = read_raw_open_approvals(&tx, &team.id, booted_at)?;
        tx.commit()?;
        (
            raw_events,
            raw_approvals,
            requirements,
            batches,
            tasks,
            first_written_at,
            attempts,
            reviews,
            steps,
            dependencies,
            waits,
            deliveries,
            leader_sessions,
            verifies,
            incidents,
        )
    };

    // 無鎖區：解析事件與審批 JSON（既不持資料庫鎖，也不持 DiagramCache 鎖）。
    let as_of_seq = raw_events.max_seq;
    let parsed_events = parse_raw_incremental_events(raw_events);
    let approvals = parse_raw_open_approvals(raw_approvals);

    let (mut input, selected_tids, selected_wids, pre_recomputed) = {
        let mut cache_map = store.10 .0.lock().unwrap();
        let cache = cache_map.entry(team.id.clone()).or_default();
        apply_parsed_incremental_events(cache, parsed_events);
        cache.last_recomputed_requirements = 0;

        let input = DiagramInput {
            team_id: team.id.clone(),
            revision,
            ended_limit: query.ended.unwrap_or(0).min(ENDED_MAX),
            selected_hint: query.requirement.clone(),
            members,
            leader_sessions,
            verify_names,
            requirements,
            batches,
            tasks,
            first_written_at,
            attempts,
            reviews,
            steps,
            dependencies,
            waits,
            deliveries,
            verifies,
            incidents,
            approvals,
            task_events: cache.task_events.clone(),
            requirement_events: cache.requirement_events.clone(),
            batch_events: cache.batch_events.clone(),
            selected_task_details: HashMap::new(),
        };

        let attr_preview = attribute(&input);
        let target_ri = match input
            .selected_hint
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(hint) => dashboard::find_requirement(&input.requirements, hint)
                .and_then(|r| input.requirements.iter().position(|x| x.id == r.id)),
            None => {
                let mut best: Option<(
                    usize,
                    (bool, u64, std::cmp::Reverse<u64>, std::cmp::Reverse<&str>),
                )> = None;
                for (ri, req) in input.requirements.iter().enumerate() {
                    if req.status != "open" {
                        continue;
                    }
                    let fp = requirement_fingerprint(ri, &input, &attr_preview);
                    let row = match cache.requirement_rows.get(&req.id) {
                        Some((cfp, crow)) if *cfp == fp => crow.clone(),
                        _ => {
                            let built = build_requirement_row(ri, &input, &attr_preview);
                            cache
                                .requirement_rows
                                .insert(req.id.clone(), (fp, built.clone()));
                            cache.last_recomputed_requirements += 1;
                            built
                        }
                    };
                    let key = (
                        !row.pending_wait_ids.is_empty(),
                        row.updated_at,
                        std::cmp::Reverse(id_number(&req.id)),
                        std::cmp::Reverse(req.id.as_str()),
                    );
                    if best.as_ref().is_none_or(|(_, b)| key > *b) {
                        best = Some((ri, key));
                    }
                }
                best.map(|(ri, _)| ri)
            }
        };
        let (tids, wids) = if let Some(ri) = target_ri {
            let tids: HashSet<String> = attr_preview
                .by_req
                .get(&ri)
                .into_iter()
                .flatten()
                .map(|&ti| input.tasks[ti].base.id.clone())
                .collect();
            let wids: HashSet<String> = attr_preview
                .waits_by_req
                .get(&ri)
                .into_iter()
                .flatten()
                .filter(|w| w.gate_json.is_some())
                .map(|w| w.id.clone())
                .collect();
            (tids, wids)
        } else {
            (HashSet::new(), HashSet::new())
        };
        (input, tids, wids, cache.last_recomputed_requirements)
    };

    if !selected_tids.is_empty() || !selected_wids.is_empty() {
        let raw_details = {
            let conn = store.0.lock().unwrap();
            let tx = conn.unchecked_transaction()?;
            fill_selected_wait_gate_json(&tx, &team.id, &mut input.waits, &selected_wids)?;
            let raw = read_raw_selected_task_details(&tx, &team.id, &selected_tids, as_of_seq)?;
            tx.commit()?;
            raw
        };
        input.selected_task_details = parse_selected_task_details(raw_details);
    }

    let mut cache_map = store.10 .0.lock().unwrap();
    let cache = cache_map.entry(team.id.clone()).or_default();
    match project_diagram_cached(&input, now_ms, &mut cache.requirement_rows) {
        Ok((snap, recomputed)) => {
            let total_recomputed = pre_recomputed + recomputed;
            cache.last_recomputed_requirements = total_recomputed;
            input.selected_task_details.clear();
            Ok((snap, total_recomputed))
        }
        Err(DiagramError::RequirementNotFound(r)) => {
            Err(anyhow::Error::new(RequirementNotFoundError(r)))
        }
    }
}

#[derive(Debug)]
struct RequirementNotFoundError(String);

impl std::fmt::Display for RequirementNotFoundError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "需求 {} 不存在", self.0)
    }
}

impl std::error::Error for RequirementNotFoundError {}

struct PendingTaskLite {
    id: String,
    code: String,
    status: String,
    assignee: Option<String>,
    requirement_id: Option<String>,
    batch_id: Option<String>,
    rework_of: Option<String>,
}

struct PendingOpenWaitLite {
    id: String,
    rework_task_hint: Option<String>,
    targets: Vec<String>,
}

fn read_pending_tasks_lite(conn: &Connection, team_id: &str) -> Result<Vec<PendingTaskLite>> {
    let mut stmt = conn.prepare(
        "SELECT id, code, status, assignee_session_id, requirement_id, batch_id, rework_of
         FROM team_tasks WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(PendingTaskLite {
                id: row.get(0)?,
                code: row.get(1)?,
                status: row.get(2)?,
                assignee: row.get(3)?,
                requirement_id: row.get(4)?,
                batch_id: row.get(5)?,
                rework_of: row.get(6)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_open_waits_lite(conn: &Connection, team_id: &str) -> Result<Vec<PendingOpenWaitLite>> {
    let mut stmt = conn.prepare(
        "SELECT id,
                CASE WHEN json_extract(gate_json, '$.type') = 'rework'
                     THEN json_extract(gate_json, '$.taskId')
                END
         FROM team_waits WHERE team_id = ?1 AND state = 'open'",
    )?;
    let mut rows = stmt
        .query_map([team_id], |row| {
            Ok(PendingOpenWaitLite {
                id: row.get(0)?,
                rework_task_hint: row
                    .get::<_, Option<String>>(1)?
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty()),
                targets: Vec::new(),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if rows.is_empty() {
        return Ok(rows);
    }
    let mut targets_by_wait: HashMap<String, Vec<String>> = HashMap::new();
    let mut tstmt = conn.prepare(
        "SELECT t.wait_id, t.target_ref
         FROM team_wait_targets t
         JOIN team_waits w ON w.team_id = t.team_id AND w.id = t.wait_id
         WHERE t.team_id = ?1 AND w.state = 'open'
         ORDER BY t.rowid ASC",
    )?;
    let target_rows = tstmt
        .query_map([team_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for (wid, tref) in target_rows {
        targets_by_wait.entry(wid).or_default().push(tref);
    }
    for row in &mut rows {
        if let Some(tgts) = targets_by_wait.remove(&row.id) {
            row.targets = tgts;
        }
    }
    Ok(rows)
}

#[allow(clippy::too_many_arguments)]
fn compute_open_pending_summary(
    requirements: &[(String, String)],
    batch_reqs: &[(String, Option<String>)],
    tasks: &[PendingTaskLite],
    open_waits: &[PendingOpenWaitLite],
    steps: &[(String, String)],
    wait_deps: &[(String, String)],
    incidents: &[IncidentRow],
    approvals: &[FlowApproval],
    blocked_waiting_user_tasks: &HashSet<String>,
) -> DiagramPendingSummary {
    let req_index: HashMap<String, (usize, bool)> = requirements
        .iter()
        .enumerate()
        .map(|(i, (id, status))| (id.to_ascii_uppercase(), (i, status == "open")))
        .collect();
    if !req_index.values().any(|(_, open)| *open) {
        return DiagramPendingSummary::default();
    }
    let batch_map: HashMap<String, &str> = batch_reqs
        .iter()
        .filter_map(|(bid, rid)| Some((bid.to_ascii_uppercase(), nonempty(rid)?)))
        .collect();
    let n = tasks.len();
    let mut code_count: HashMap<String, usize> = HashMap::with_capacity(n);
    let mut code_to_idx: HashMap<String, usize> = HashMap::with_capacity(n);
    let mut id_to_idx: HashMap<&str, usize> = HashMap::with_capacity(n);
    for (i, t) in tasks.iter().enumerate() {
        let ck = code_key(&t.code);
        *code_count.entry(ck.clone()).or_default() += 1;
        code_to_idx.insert(ck, i);
        id_to_idx.insert(t.id.as_str(), i);
    }

    fn direct_req_of<'a>(
        t: &'a PendingTaskLite,
        batch_map: &HashMap<String, &'a str>,
    ) -> Option<&'a str> {
        if let Some(r) = nonempty(&t.requirement_id) {
            return Some(r);
        }
        let bid = nonempty(&t.batch_id)?;
        batch_map.get(&bid.to_ascii_uppercase()).copied()
    }

    let mut req_of_open: Vec<bool> = Vec::with_capacity(n);
    for (idx, t) in tasks.iter().enumerate() {
        let mut eff = direct_req_of(t, &batch_map);
        if eff.is_none() && nonempty(&t.rework_of).is_some() {
            let mut cur = idx;
            let mut seen = HashSet::from([idx]);
            while let Some(pcode) = nonempty(&tasks[cur].rework_of) {
                let Some(&pidx) = code_to_idx.get(&code_key(pcode)).filter(|&&p| p != cur) else {
                    break;
                };
                if !seen.insert(pidx) {
                    break;
                }
                cur = pidx;
            }
            if cur != idx {
                eff = direct_req_of(&tasks[cur], &batch_map);
            }
        }
        let is_open_req = eff
            .and_then(|r| req_index.get(&r.to_ascii_uppercase()))
            .is_some_and(|(_, open)| *open);
        req_of_open.push(is_open_req);
    }

    let mut unique: HashSet<String> = HashSet::new();
    let mut open_req_waits: HashSet<String> = HashSet::new();
    let mut open_req_approvals: Vec<(String, Option<String>, String)> = Vec::new();

    if !open_waits.is_empty() {
        let step_req: HashMap<String, &str> = steps
            .iter()
            .map(|(sid, rid)| (sid.to_ascii_uppercase(), rid.as_str()))
            .collect();
        let ref_touches_open = |raw: &str| -> bool {
            let Some((kind, id)) = split_ref(raw) else {
                return false;
            };
            match kind {
                RefKind::Requirement => req_index
                    .get(&id.to_ascii_uppercase())
                    .is_some_and(|(_, open)| *open),
                RefKind::Task => code_to_idx
                    .get(&code_key(id))
                    .is_some_and(|&ti| req_of_open[ti]),
                RefKind::Step => step_req.get(&id.to_ascii_uppercase()).is_some_and(|&rid| {
                    req_index
                        .get(&rid.to_ascii_uppercase())
                        .is_some_and(|(_, open)| *open)
                }),
                RefKind::Wait => false,
            }
        };
        for wait in open_waits {
            let mut touches_open = wait.targets.iter().any(|raw| ref_touches_open(raw));
            if !touches_open {
                touches_open = wait_deps.iter().any(|(before_ref, after_ref)| {
                    matches!(
                        split_ref(before_ref),
                        Some((RefKind::Wait, id)) if id.eq_ignore_ascii_case(&wait.id)
                    ) && ref_touches_open(after_ref)
                });
            }
            if !touches_open {
                if let Some(hint) = wait.rework_task_hint.as_deref() {
                    if let Some(&ti) = id_to_idx
                        .get(hint)
                        .or_else(|| code_to_idx.get(&code_key(hint)))
                    {
                        if req_of_open[ti] {
                            touches_open = true;
                        }
                    }
                }
            }
            if touches_open {
                open_req_waits.insert(wait.id.clone());
                unique.insert(wait.id.clone());
            }
        }
    }

    let is_open_status =
        |s: &str| matches!(s, "pending" | "running" | "waiting_approval" | "blocked");
    let mut approval_sessions: HashSet<&str> = HashSet::new();
    let mut seen_approvals: HashSet<&str> = HashSet::new();
    for approval in approvals {
        if approval.approval_id.is_empty() || !seen_approvals.insert(&approval.approval_id) {
            continue;
        }
        if let Some(sid) = nonempty(&approval.session_id) {
            approval_sessions.insert(sid);
        }
        if approval.question.is_none() {
            if let Some(tid) = nonempty(&approval.task_id) {
                if let Some(&ti) = id_to_idx.get(tid) {
                    if req_of_open[ti] && is_open_status(&tasks[ti].status) {
                        if unique.insert(format!("approval:{}", approval.approval_id)) {
                            open_req_approvals.push((
                                approval.approval_id.clone(),
                                nonempty(&approval.session_id).map(str::to_string),
                                tasks[ti].id.clone(),
                            ));
                        }
                    }
                }
            }
        }
    }

    if !blocked_waiting_user_tasks.is_empty() {
        for (idx, t) in tasks.iter().enumerate() {
            if t.status == "blocked"
                && req_of_open[idx]
                && blocked_waiting_user_tasks.contains(&t.id)
            {
                let suffix = if code_count[&code_key(&t.code)] > 1 {
                    format!("{}#{}", t.code, t.id)
                } else {
                    t.code.clone()
                };
                unique.insert(format!("blocked:{suffix}"));
            }
        }
    }

    if !incidents.is_empty() {
        let mut sorted_incidents: Vec<&IncidentRow> = incidents.iter().collect();
        sorted_incidents
            .sort_by(|a, b| (a.priority, a.since, &a.id).cmp(&(b.priority, b.since, &b.id)));
        let mut seen_waiting_incident_tasks: HashSet<usize> = HashSet::new();
        for incident in sorted_incidents {
            if !is_waiting_incident_kind(&incident.kind) {
                continue;
            }
            let Some(&ti) = id_to_idx.get(incident.task_id.as_str()) else {
                continue;
            };
            if !is_open_status(&tasks[ti].status) {
                continue;
            }
            if nonempty(&tasks[ti].assignee).is_some_and(|sid| approval_sessions.contains(sid)) {
                continue;
            }
            if seen_waiting_incident_tasks.insert(ti) && req_of_open[ti] {
                unique.insert(format!("watchdog:{}", incident.id));
            }
        }
    }

    DiagramPendingSummary {
        flow_pending_count: unique.len(),
        open_requirement_waits: open_req_waits.len(),
        open_requirement_approvals: open_req_approvals,
    }
}

pub(super) fn diagram_pending_summary_with_store(
    store: &Store,
    team: &TeamRecord,
    rev: u64,
    booted_at: u64,
) -> Result<DiagramPendingSummary> {
    let raw_approvals = {
        let conn = store.0.lock().unwrap();
        read_raw_open_approvals(&conn, &team.id, booted_at)?
    };
    let approvals = parse_raw_open_approvals(raw_approvals);
    let mut approval_hasher = DefaultHasher::new();
    for a in &approvals {
        a.approval_id.hash(&mut approval_hasher);
        a.task_id.hash(&mut approval_hasher);
    }
    let approval_fp = approval_hasher.finish();

    let (cached_team_created_at, cached_scanned_seq) = {
        let cache_map = store.10 .0.lock().unwrap();
        if let Some(cached) = cache_map.get(&team.id) {
            if cached.team_created_at == team.created_at {
                if let Some((crev, cafp, summary)) = &cached.pending_cache {
                    if *crev == rev && *cafp == approval_fp {
                        return Ok(summary.clone());
                    }
                }
            }
            (cached.team_created_at, cached.scanned_seq)
        } else {
            (0, 0)
        }
    };

    let (raw_events, req_rows, batch_reqs, tasks, open_waits, steps, wait_deps, incidents) = {
        let conn = store.0.lock().unwrap();
        let tx = conn.unchecked_transaction()?;
        let raw_events = read_raw_incremental_events(
            &tx,
            &team.id,
            team.created_at,
            cached_team_created_at,
            cached_scanned_seq,
        )?;
        let req_rows: Vec<(String, String)> = {
            let mut stmt =
                tx.prepare("SELECT id, status FROM team_requirements WHERE team_id = ?1")?;
            let rows = stmt
                .query_map([&team.id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows
        };
        if !req_rows.iter().any(|(_, status)| status == "open") {
            tx.commit()?;
            drop(conn);
            let parsed = parse_raw_incremental_events(raw_events);
            let mut cache_map = store.10 .0.lock().unwrap();
            let cache = cache_map.entry(team.id.clone()).or_default();
            apply_parsed_incremental_events(cache, parsed);
            let empty = DiagramPendingSummary::default();
            cache.pending_cache = Some((rev, approval_fp, empty.clone()));
            return Ok(empty);
        }
        let batch_reqs: Vec<(String, Option<String>)> = {
            let mut stmt =
                tx.prepare("SELECT id, requirement_id FROM team_batches WHERE team_id = ?1")?;
            let rows = stmt
                .query_map([&team.id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows
        };
        let tasks = read_pending_tasks_lite(&tx, &team.id)?;
        let open_waits = read_open_waits_lite(&tx, &team.id)?;
        let (steps, wait_deps) = if open_waits.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            let steps: Vec<(String, String)> = {
                let mut stmt = tx
                    .prepare("SELECT id, requirement_id FROM team_flow_steps WHERE team_id = ?1")?;
                let rows = stmt
                    .query_map([&team.id], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                rows
            };
            let wait_deps: Vec<(String, String)> = {
                let mut stmt = tx.prepare(
                    "SELECT before_ref, after_ref FROM team_dependencies WHERE team_id = ?1 AND removed_at IS NULL",
                )?;
                let rows = stmt
                    .query_map([&team.id], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                rows
            };
            (steps, wait_deps)
        };
        let incidents = dashboard_summary::read_open_incidents(&tx, &team.id).unwrap_or_default();
        tx.commit()?;
        (
            raw_events, req_rows, batch_reqs, tasks, open_waits, steps, wait_deps, incidents,
        )
    };

    let parsed_events = parse_raw_incremental_events(raw_events);
    let mut cache_map = store.10 .0.lock().unwrap();
    let cache = cache_map.entry(team.id.clone()).or_default();
    apply_parsed_incremental_events(cache, parsed_events);
    let summary = compute_open_pending_summary(
        &req_rows,
        &batch_reqs,
        &tasks,
        &open_waits,
        &steps,
        &wait_deps,
        &incidents,
        &approvals,
        &cache.blocked_waiting_user_tasks,
    );
    cache.pending_cache = Some((rev, approval_fp, summary.clone()));
    Ok(summary)
}

#[cfg(test)]
pub(super) fn diagram_pending_count_with_store(
    store: &Store,
    team: &TeamRecord,
    rev: u64,
    booted_at: u64,
) -> Result<usize> {
    diagram_pending_summary_with_store(store, team, rev, booted_at)
        .map(|summary| summary.flow_pending_count)
}

/// 與 `view=diagram` 完全同口徑的開放需求待處理分項（供 `TeamSummary.stats.flowPendingCount` 與 `attentionCount` 共用同一份快取）。
pub(crate) fn diagram_pending_summary(
    state: &AppState,
    team: &TeamRecord,
) -> Result<DiagramPendingSummary> {
    diagram_pending_summary_with_store(&state.store, team, super::super::revision(), *BOOTED_AT)
}

pub(super) async fn flow_diagram(
    state: Arc<AppState>,
    id: String,
    query: FlowQuery,
) -> ApiResult<Response> {
    let result = blocking(
        move || -> std::result::Result<Option<DiagramSnapshot>, anyhow::Error> {
            let Some(team) = load_team(&state.store, &id)? else {
                return Ok(None);
            };
            let revision = super::super::revision();
            let members = live_diagram_members(&state, &team).unwrap_or_default();
            let verify_names = find_project(&state.store, &team.project_id)
                .ok()
                .map(|project| verify::configured_names(FsPath::new(&project.path)))
                .unwrap_or_default();
            let (snap, _) = build_diagram_with_store(
                &state.store,
                &team,
                revision,
                members,
                verify_names,
                &query,
                *BOOTED_AT,
                now(),
            )?;
            Ok(Some(snap))
        },
    )
    .await;

    match result {
        Ok(Some(snap)) => Ok(Json(snap).into_response()),
        Ok(None) => Err(ApiError(StatusCode::NOT_FOUND, "团队不存在".into())),
        Err(ApiError(code, msg)) => {
            if msg.starts_with("需求 ") && msg.ends_with(" 不存在") {
                Err(ApiError(StatusCode::NOT_FOUND, msg))
            } else {
                Err(ApiError(code, msg))
            }
        }
    }
}

#[cfg(test)]
mod tests;
