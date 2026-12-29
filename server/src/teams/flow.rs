//! 團隊流程的只讀投影：`GET /teams/{id}/flow`。
//!
//! - `load_flow_input` 在一個讀取交易裡讀完需要的資料列；成員的即時狀態（CLI 狀態、輪到的任務）由
//!   `flow_members` 從記憶體讀。
//! - `project` 是純函式：只照輸入算出快照，不碰資料庫與記憶體狀態，單元測試直接餵資料列。
//! - 不寫入任何資料。沒有記錄的階段、依賴、共同等待與交付一律標成未記錄（見 [`FlowCapabilities`]），
//!   不從文字、標題或時間先後推斷。統筹記下的階段、計畫步驟與依賴（`flow_records.rs`）由 [`plan`] 投影。

pub(super) mod diagram;
mod plan;
pub(crate) use diagram::{diagram_pending_summary, invalidate_diagram_cache, DiagramCache};
pub(super) use plan::{FlowDependency, StepNode};

use super::dashboard::{TeamBatch, TeamRequirement};
use super::dashboard_summary::IncidentRow;
use super::flow_deliveries::DeliveryRow;
use super::flow_records::{split_ref, DependencyRow, RefKind, StepRow};
use super::flow_waits::WaitRow;
use super::*;
use axum::extract::rejection::QueryRejection;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, VecDeque};
use std::path::Path as FsPath;

/// 協議版本，與 `/info` 的 `capabilities.teamFlow` 相同（`server/src/http.rs`）。
pub(super) const FLOW_SCHEMA: u64 = 1;
/// 已結束的需求預設只回最近結束的這麼多個；`?ended=` 可以多要，最多 [`ENDED_MAX`]。
const ENDED_DEFAULT: usize = 20;
const ENDED_MAX: usize = 500;
/// `gaps` 每一項最多列出的節點數（數量照實計）。
const GAP_NODES_MAX: usize = 100;
/// 需求編號裡沒有數字時的排序值：排在有數字的後面；取 JavaScript 能精確表示的最大整數，網頁版也比得準。
const RANK_NO_NUMBER: u64 = 9_007_199_254_740_991;

// ───────────────────────────── 輸入 ─────────────────────────────

/// 一個任務（不含派工內容）。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowTask {
    pub id: String,
    pub code: String,
    pub title: String,
    pub status: String,
    pub assignee: Option<String>,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub rework_of: Option<String>,
    pub queue_id: Option<String>,
    pub wait_reason: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
    pub delivered_at: Option<u64>,
    pub finished_at: Option<u64>,
    /// 統筹記的階段與原名（`team assign --stage`、`team task set --stage`）；沒記時是 `None`。
    pub stage: Option<String>,
    pub stage_name: Option<String>,
    /// 審查任務的審查對象（被審任務編號）；沒記時是 `None`。
    pub review_of: Option<String>,
}

/// 一個任務全部嘗試的統計：重試只數 retry、resend、queueRetry、resume、reassign。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowAttemptStats {
    pub task_id: String,
    pub attempts: u32,
    pub retries: u32,
    pub first_at: Option<u64>,
}

/// 進行中任務（running、waiting_approval）的嘗試，照寫入順序；`turn_open`、`concluded_at` 來自
/// `team_watchdog_work`。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowAttempt {
    pub task_id: String,
    pub id: String,
    pub session_id: String,
    pub kind: String,
    pub write_state: String,
    pub written_at: Option<u64>,
    pub confirmed_at: Option<u64>,
    pub turn_open: bool,
    pub concluded_at: Option<u64>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct FlowReview {
    pub id: String,
    pub task_id: String,
    pub reviewer: Option<String>,
    pub verdict: String,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
    pub created_at: u64,
}

/// 一筆整合驗證（`team_verify` 的 `data`）。順序照驗證頁：進行中的照寫入順序在前，已結束的照結束時間由新到舊。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowVerify {
    pub id: String,
    pub name: String,
    pub commit: String,
    /// 內容雜湊（`tree`）；舊資料沒有時是空字串，比對時改用提交。
    pub snapshot: String,
    pub status: String,
    pub requesters: Vec<String>,
    pub requests: BTreeMap<String, u64>,
    pub requested_at: Option<u64>,
    pub queued_at: u64,
    pub finished_at: Option<u64>,
    pub failed_tests: Vec<String>,
    /// 按批次要求時記下的批次與輪次（`team verify --batch`）；沒有時是空的。
    pub batches: BTreeMap<String, u64>,
}

/// 全後端的驗證記錄保留情況：清除規則（`verify.rs` 的 `prune`）不分團隊，所以這裡也不分。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowVerifyRetention {
    pub finished: usize,
    pub oldest_finished: Option<u64>,
}

/// 還開著的審批或提問卡（`team_events` kind='approval' 且還沒處理）。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowApproval {
    pub seq: i64,
    pub session_id: Option<String>,
    pub task_id: Option<String>,
    pub approval_id: String,
    pub tool: String,
    pub summary: String,
    /// 提問卡的第一個問題；權限審批沒有。
    pub question: Option<String>,
    pub options: Vec<FlowOption>,
    pub created_at: u64,
}

/// 受阻任務最近一次的受阻回報（`task_blocked` 事件）。
#[derive(Debug, Clone, Default)]
pub(super) struct FlowBlockedReport {
    pub task_id: String,
    pub seq: i64,
    pub session_id: Option<String>,
    pub summary: Option<String>,
    /// 等待對象分類（`user`、`leader`、`member`、`external`、`resource`）；未分類時是 `None`。
    pub waiting_on: Option<String>,
    pub at: u64,
}

#[derive(Debug, Clone, Default)]
pub(super) struct FlowTaskEvents {
    pub task_id: String,
    pub last_seq: i64,
    pub last_at: u64,
}

/// 成員 CLI 目前的狀態。`Unknown` 是會話在跑、但還沒觀察到 CLI 狀態（例如後端剛重啟）；`Stopped` 是會話沒在跑。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum FlowCli {
    Busy,
    Waiting,
    Idle,
    #[default]
    Unknown,
    Stopped,
}

#[derive(Debug, Clone, Default)]
pub(super) struct FlowMember {
    pub session_id: String,
    pub name: String,
    /// 對外的角色（當值統筹是 leader）。
    pub role: String,
    pub agent: String,
    pub color_index: Option<u8>,
    /// 團隊摘要與面板共用的即時狀態（`member_live_state`）。
    pub live_state: String,
    pub cli: FlowCli,
    /// `turn_task` 推出的任務 ID：成員目前這一輪在做的任務。
    pub turn_task_id: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct FlowInput {
    pub team_id: String,
    pub revision: u64,
    pub last_seq: i64,
    pub requirements: Vec<TeamRequirement>,
    pub batches: Vec<TeamBatch>,
    pub tasks: Vec<FlowTask>,
    pub attempt_stats: Vec<FlowAttemptStats>,
    pub attempts: Vec<FlowAttempt>,
    pub reviews: Vec<FlowReview>,
    pub verifies: Vec<FlowVerify>,
    pub verify_unreadable: usize,
    pub verify_retention: FlowVerifyRetention,
    pub verify_names: Vec<String>,
    pub incidents: Vec<IncidentRow>,
    pub approvals: Vec<FlowApproval>,
    pub blocked_reports: Vec<FlowBlockedReport>,
    pub task_events: Vec<FlowTaskEvents>,
    pub members: Vec<FlowMember>,
    /// 曾經或現在是統筹席位的會話（role 是 leader 或 acting_leader）：認統筹要求的驗證。
    pub leader_sessions: Vec<String>,
    pub ended_limit: usize,
    /// 統筹記下的計畫步驟（照編號排）。
    pub steps: Vec<StepRow>,
    /// 統筹記下、還沒移除的依賴（照編號排）。
    pub dependencies: Vec<DependencyRow>,
    /// 統筹記下的共同等待（含已處理、已取消，照編號排）。
    pub waits: Vec<WaitRow>,
    /// 團隊歷史上至少有一筆受阻回報記了有效的 `waitingOn`。
    pub has_blocked_reasons: bool,
    /// 統筹記下的交付記錄（照編號排）。
    pub deliveries: Vec<DeliveryRow>,
    /// 需求的變更事件（`requirement_update`）：需求編號 → 最後一筆的 (seq, 時刻)。
    pub requirement_events: BTreeMap<String, (i64, u64)>,
    /// 批次的變更事件（`batch_update`）：批次編號 → 最後一筆的 (seq, 時刻)。
    pub batch_events: BTreeMap<String, (i64, u64)>,
    /// 讀取失敗的來源（`gaps` 的代碼）；有任何一項時 `complete` 是 false。
    pub failures: Vec<&'static str>,
}

// ───────────────────────────── 輸出 ─────────────────────────────

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowSnapshot {
    pub schema: u64,
    pub team_id: String,
    pub revision: u64,
    pub last_seq: i64,
    pub as_of: u64,
    pub digest: String,
    pub complete: bool,
    pub gaps: Vec<FlowGap>,
    pub capabilities: FlowCapabilities,
    pub access: FlowAccess,
    pub summary: FlowSummary,
    pub members: Vec<FlowMemberView>,
    pub requirements: Vec<FlowRequirement>,
    pub ended: FlowEnded,
    pub unowned: FlowUnowned,
    pub dependencies: Vec<FlowDependency>,
    pub waits: Vec<FlowWait>,
    pub deliveries: Vec<DeliveryRow>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowGap {
    pub code: &'static str,
    pub count: usize,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub nodes: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<FlowGapRef>,
}

/// 指不到的引用：只寫是哪個節點的哪個欄位，不回引用的值。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowGapRef {
    pub node: String,
    pub field: &'static str,
}

/// 這個核心能提供的語義。`stages`、`explicitDependencies` 照團隊有沒有記錄給值。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowCapabilities {
    pub requirements: bool,
    pub batches: bool,
    pub execution_evidence: bool,
    pub review_verdicts: bool,
    pub rework_chain: bool,
    pub retry_attempts: bool,
    pub stages: &'static str,
    pub verify_match: &'static str,
    pub explicit_dependencies: bool,
    pub shared_waits: bool,
    pub delivery_records: bool,
    pub decisions: &'static str,
    /// 團隊至少有一個任務記了審查對象；沒有記錄時省略，維持原快照與 `digest` 不變。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub review_targets: bool,
    /// 團隊至少有一筆受阻回報記了等待對象；沒有記錄時省略，維持原快照與 `digest` 不變。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub blocked_reasons: bool,
}

impl FlowCapabilities {
    fn first_step() -> Self {
        Self {
            requirements: true,
            batches: true,
            execution_evidence: true,
            review_verdicts: true,
            rework_chain: true,
            retry_attempts: true,
            stages: "derived",
            verify_match: "integratingWindow",
            explicit_dependencies: false,
            shared_waits: false,
            delivery_records: false,
            decisions: "locate",
            review_targets: false,
            blocked_reasons: false,
        }
    }

    /// 團隊有記錄時才換成第二步的值：沒有記錄的團隊與第一步的核心逐字相同。
    fn for_input(input: &FlowInput) -> Self {
        let explicit_stages = !input.steps.is_empty()
            || input
                .tasks
                .iter()
                .any(|task| plan::task_stage(task).is_some());
        let has_shared_waits = !input.waits.is_empty();
        let review_targets = input
            .tasks
            .iter()
            .any(|task| nonempty(&task.review_of).is_some());
        let blocked_reasons = input.has_blocked_reasons
            || input.blocked_reports.iter().any(|report| {
                report
                    .waiting_on
                    .as_deref()
                    .and_then(flow_records::stored_waiting_on)
                    .is_some()
            });
        let batch_round = input.verifies.iter().any(|job| !job.batches.is_empty());
        Self {
            stages: if explicit_stages {
                "explicit"
            } else {
                "derived"
            },
            explicit_dependencies: input
                .dependencies
                .iter()
                .any(|dep| dep.removed_at.is_none()),
            verify_match: if batch_round {
                "batchRound"
            } else {
                "integratingWindow"
            },
            shared_waits: has_shared_waits,
            delivery_records: !input.deliveries.is_empty(),
            decisions: if has_shared_waits {
                "sharedWait"
            } else {
                "locate"
            },
            review_targets,
            blocked_reasons,
            ..Self::first_step()
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
/// 第一步沒有會提交的動作，不看輸入權：不收 `page`、`ownerKey`，也不給 `canAct`（留給第二步的動作再設計）。
pub(super) struct FlowAccess {
    pub scope: &'static str,
    pub hidden_count: usize,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowSummary {
    pub open_requirements: usize,
    pub executing_members: usize,
    pub queued_members: usize,
    pub user_pending: FlowUserPending,
    pub failures: usize,
    pub attention_requirements: usize,
    pub unowned_tasks: usize,
    /// 受阻原因分類統計；僅 `capabilities.blockedReasons` 為 `true` 時輸出，否則省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked: Option<FlowBlockedSummary>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowBlockedSummary {
    /// 明確受阻件數（`waitingOn != "user"`，含未分類）。
    pub explicit: usize,
    /// 其中未分類（`waitingOn` 省略）的件數。
    pub unclassified: usize,
    /// 等使用者處理的受阻件數（`waitingOn == "user"`，亦計入 `userPending.items`）。
    pub waiting_user: usize,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowUserPending {
    pub items: usize,
    pub targets: usize,
    pub unknown_targets: usize,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowMemberView {
    pub member_id: String,
    pub name: String,
    pub agent: String,
    pub role: String,
    pub color_index: Option<u8>,
    pub state: String,
    pub live_state: String,
    pub cli: FlowCli,
    pub executing: Vec<String>,
    pub queued: Vec<String>,
    pub assigned: Vec<String>,
}

/// 需求行的關注程度，數字小的排前面。`undispatched` 是沒有任務或只有已取消的任務；`settled` 是派過、任務都已結束、
/// 需求還開著（等關閉或交付）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Attention {
    UserPending = 0,
    Failed = 1,
    Blocked = 2,
    Running = 3,
    Queued = 4,
    Undispatched = 5,
    Settled = 6,
    Ended = 7,
}

impl Attention {
    fn needs_attention(self) -> bool {
        matches!(self, Self::UserPending | Self::Failed | Self::Blocked)
    }
}

/// 節點的狀態。`interrupted` 只用在驗證節點；`planned`、`notApplicable` 只用在計畫步驟節點。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum NodeState {
    Running,
    Queued,
    Assigned,
    Waiting,
    Blocked,
    Failed,
    Interrupted,
    Done,
    Cancelled,
    Unknown,
    Planned,
    NotApplicable,
}

impl NodeState {
    fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Queued => "queued",
            Self::Assigned => "assigned",
            Self::Waiting => "waiting",
            Self::Blocked => "blocked",
            Self::Failed => "failed",
            Self::Interrupted => "interrupted",
            Self::Done => "done",
            Self::Cancelled => "cancelled",
            Self::Unknown => "unknown",
            Self::Planned => "planned",
            Self::NotApplicable => "notApplicable",
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowRequirement {
    pub id: String,
    pub title: String,
    pub status: String,
    pub attention: Attention,
    pub rank: (u8, u64, String),
    pub created_at: u64,
    pub updated_at: u64,
    pub finished_at: Option<u64>,
    pub stages: FlowStages,
    /// 下一步：計畫中的步驟節點，照階段、再照編號排；沒有時省略。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub next: Vec<String>,
    pub batches: Vec<FlowBatchView>,
    pub branches: Vec<FlowBranch>,
    pub rework: FlowRework,
    pub counts: FlowCounts,
    /// 任務完成、合入、需求關閉與交付分開給；團隊沒有交付記錄時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub milestones: Option<FlowMilestones>,
    pub nodes: Vec<FlowNode>,
    pub wait_ids: Vec<String>,
    pub last_event_seq: Option<i64>,
    pub last_event_at: Option<u64>,
}

/// 需求的四件事：任務完成、合入、需求關閉都不等於交付。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowMilestones {
    pub tasks: MilestoneTasks,
    pub merged: MilestoneMerged,
    pub closed: MilestoneClosed,
    pub delivered: MilestoneDelivered,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct MilestoneTasks {
    /// `none`（沒有任務或只有取消的）、`open`（還有沒結束的）、`done`（不含取消的都已完成）。
    pub state: &'static str,
    pub done: usize,
    pub total: usize,
    pub at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct MilestoneMerged {
    /// 與記錄推得的 `stages.deliver` 相同：`notRecorded`、`notStarted`、`partial`、`done`、`none`。
    pub state: &'static str,
    pub batches: Vec<String>,
    pub at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct MilestoneClosed {
    pub state: String,
    pub at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct MilestoneDelivered {
    /// `recorded`、`notRecorded`（已合入或已完成、沒有交付記錄：「未记录交付」）、`notApplicable`、`notStarted`。
    pub state: &'static str,
    pub records: Vec<String>,
    pub at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowStages {
    pub plan: FlowStage,
    pub develop: FlowStage,
    pub review: FlowStage,
    pub verify: FlowStage,
    pub deliver: FlowStage,
    pub other: FlowStage,
}

impl FlowStages {
    /// 六欄，照畫面的順序。
    fn columns(&self) -> [&FlowStage; 6] {
        [
            &self.plan,
            &self.develop,
            &self.review,
            &self.verify,
            &self.deliver,
            &self.other,
        ]
    }
}

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowStage {
    pub state: &'static str,
    pub nodes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub passed: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rework: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub not_reviewed: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failed: Option<usize>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowBatchView {
    pub id: String,
    pub title: String,
    pub status: String,
    pub current: bool,
    /// 這批歸在這個需求底下（批次自己的需求，沒有時是最早引用它的任務的需求）；只是被這個需求的任務引用時是 false。
    pub home: bool,
    pub started_at: u64,
    pub integrating_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub merged_commit: Option<String>,
    pub verify: Option<FlowBatchVerify>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowBatchVerify {
    pub state: &'static str,
    #[serde(rename = "match")]
    pub match_rule: &'static str,
    /// 批次目前的輪次（`batchRound` 時才有）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub round: Option<u64>,
    pub snapshot: Option<String>,
    pub passed: usize,
    pub total: usize,
    pub active: usize,
    pub failed: usize,
    pub interrupted: usize,
    pub nodes: Vec<String>,
    /// 帶這批、不算本輪的驗證（照輪次、再照排隊時間由新到舊，最多 [`VERIFY_HISTORY_LIMIT`] 筆）；沒有時省略。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub history: Vec<FlowVerifyHistory>,
}

/// 批次驗證的歷史最多幾筆。
const VERIFY_HISTORY_LIMIT: usize = 20;

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowVerifyHistory {
    pub job_id: String,
    pub name: String,
    pub round: u64,
    pub status: String,
    pub snapshot: String,
    pub queued_at: u64,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowBranch {
    pub root: String,
    pub tip: String,
    pub path: Vec<String>,
    pub state: &'static str,
    pub round: Option<u32>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowRework {
    pub rounds: Option<u32>,
    /// 返工次數：各分支返工鏈深度的最大值（首次開發後返工一次是 1）；有斷鏈時是下限（見 `unknownChains`）。
    pub reworks: u32,
    /// 記了返工來源的任務數：同一輪拆成多個返工任務時大於 `reworks`。
    pub rework_tasks: usize,
    pub retries: u32,
    pub unknown_chains: usize,
}

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowCounts {
    pub tasks: usize,
    pub open: usize,
    pub done: usize,
    pub cancelled: usize,
    /// 返工次數（與 `rework.reworks` 同義）。
    pub reworks: u32,
    /// 記了返工來源的任務數。
    pub rework_tasks: usize,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(untagged)]
pub(super) enum FlowNode {
    Task(TaskNode),
    Review(ReviewNode),
    Verify(VerifyNode),
    Merge(MergeNode),
    Step(StepNode),
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowOwner {
    pub member_id: String,
    pub name: Option<String>,
    pub agent: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TaskNode {
    pub id: String,
    pub kind: &'static str,
    pub task_id: String,
    pub task_code: String,
    pub title: String,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub batch_requirement_id: Option<String>,
    pub stage: &'static str,
    pub stage_name: Option<String>,
    pub stage_source: &'static str,
    pub state: NodeState,
    pub state_reason: Option<&'static str>,
    pub status: String,
    pub wait_reason: Option<String>,
    pub owner: Option<FlowOwner>,
    pub created_at: u64,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
    pub round: Option<u32>,
    pub round_at_least: Option<u32>,
    /// 上一輪的節點 ID，只在那個節點也在這份快照裡時給（可能在另一個開放需求或 `unowned` 底下）。
    pub rework_of: Option<String>,
    /// 上一輪的任務編號：找得到上一輪時都給，節點不在快照裡（`reworkSource: outsideSnapshot`）時用它寫字。
    pub rework_of_code: Option<String>,
    /// none：不是返工；recorded：`reworkOf` 指得到；outsideSnapshot：上一輪不在快照裡（已結束而沒有需求、在已結束的需求裡）；
    /// unknown：記的編號在團隊裡找不到。
    pub rework_source: &'static str,
    pub retries: u32,
    pub attempts: u32,
    pub review: Option<FlowReviewRef>,
    /// 審查對象在這份快照裡的節點 ID；沒記 `review_of` 或目標不在快照時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review_of: Option<String>,
    /// 審查對象的任務編號；沒記 `review_of` 或找不到／審自己時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review_of_code: Option<String>,
    /// `recorded`、`outsideSnapshot`、`unknown`；沒記 `review_of` 時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review_target_source: Option<&'static str>,
    pub evidence: Vec<FlowEvidence>,
    pub wait_ids: Vec<String>,
    pub last_event_seq: Option<i64>,
    pub last_event_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowReviewRef {
    pub verdict: String,
    pub review_id: String,
    pub reviewer: Option<String>,
    pub at: u64,
}

/// 執行證據：`attempt` 是送進 CLI 的那一次輸入，`cli` 是成員 CLI 目前的狀態。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowEvidence {
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attempt_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub written_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub confirmed_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_open: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub concluded_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli: Option<FlowCli>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_task: Option<bool>,
}

impl FlowEvidence {
    fn attempt(attempt: &FlowAttempt) -> Self {
        Self {
            kind: "attempt",
            id: Some(attempt.id.clone()),
            attempt_kind: Some(attempt.kind.clone()),
            written_at: attempt.written_at,
            confirmed_at: attempt.confirmed_at,
            turn_open: Some(attempt.turn_open),
            concluded_at: attempt.concluded_at,
            cli: None,
            turn_task: None,
        }
    }

    fn cli(cli: FlowCli, turn_task: bool) -> Self {
        Self {
            kind: "cli",
            id: None,
            attempt_kind: None,
            written_at: None,
            confirmed_at: None,
            turn_open: None,
            concluded_at: None,
            cli: Some(cli),
            turn_task: Some(turn_task),
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct ReviewNode {
    pub id: String,
    pub kind: &'static str,
    pub review_id: String,
    pub of: String,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub stage: &'static str,
    pub stage_source: &'static str,
    pub state: NodeState,
    pub verdict: String,
    pub reviewer: Option<String>,
    pub at: u64,
    pub counts: FlowReviewCounts,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowReviewCounts {
    pub must: u64,
    pub should: u64,
    pub optional: u64,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct VerifyNode {
    pub id: String,
    pub kind: &'static str,
    pub job_id: String,
    pub name: String,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub stage: &'static str,
    pub stage_name: Option<String>,
    pub stage_source: &'static str,
    #[serde(rename = "match")]
    pub match_rule: &'static str,
    /// 這筆記錄的輪次（本輪記錄才有）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub round: Option<u64>,
    pub state: NodeState,
    pub status: String,
    pub commit: String,
    pub snapshot: String,
    pub failed_tests: Vec<String>,
    pub queued_at: u64,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct MergeNode {
    pub id: String,
    pub kind: &'static str,
    pub batch_id: String,
    pub requirement_id: Option<String>,
    pub stage: &'static str,
    pub stage_source: &'static str,
    pub state: NodeState,
    pub merged_commit: Option<String>,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowEnded {
    pub count: usize,
    pub limit: usize,
    pub requirements: Vec<FlowEndedRequirement>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowEndedRequirement {
    pub id: String,
    pub title: String,
    pub status: String,
    pub attention: Attention,
    pub rank: (u8, u64, String),
    pub finished_at: Option<u64>,
    pub counts: FlowCounts,
    pub merged: Vec<FlowMerged>,
    /// 與開放需求相同；團隊沒有交付記錄時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub milestones: Option<FlowMilestones>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowMerged {
    pub batch_id: String,
    pub title: String,
    pub merged_commit: Option<String>,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowUnowned {
    pub count: usize,
    pub nodes: Vec<TaskNode>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowOption {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub label: String,
    pub description: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowWait {
    pub id: String,
    /// approval（權限審批）、question（提問卡）、watchdog（看守事故）、blocked（受阻）、shared（共同等待）。
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wait_id: Option<String>,
    pub watchdog_kind: Option<String>,
    pub source: FlowWaitSource,
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub tool: Option<String>,
    pub since: u64,
    pub user_pending: bool,
    pub options: Vec<FlowOption>,
    pub targets: Vec<FlowTarget>,
    pub targets_known: bool,
    /// 併進這一件的其他來源（同一會話的看守事故、同一任務的其他事故）。
    pub related: Vec<String>,
    pub action: Option<FlowAction>,
    pub state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<u64>,
    /// 受阻等待的等待對象分類（`user`、`leader`、`member`、`external`、`resource`）；未分類或非受阻等待時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting_on: Option<String>,
    /// 這一件讓需求算「受阻」（不是等使用者，也不是等統筹指示）。
    #[serde(skip)]
    raises_blocked: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowWaitSource {
    pub session_id: Option<String>,
    pub role: Option<String>,
    pub approval_id: Option<String>,
    pub incident_id: Option<String>,
    pub node_id: Option<String>,
    pub seq: Option<i64>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowTarget {
    pub requirement_id: Option<String>,
    pub node_id: Option<String>,
    /// direct：直接影響；potential：沿未滿足依賴間接波及；unknown：沒有記錄影響範圍。
    pub impact: &'static str,
    /// 間接波及時經過的依賴編號鏈（`["L8"]`）；其他情況省略。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub via: Vec<String>,
    /// 目標是需求或目前不在快照裡的節點時附上的記錄引用；已有 `nodeId` 時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_ref: Option<String>,
}

impl FlowTarget {
    fn unknown() -> Self {
        Self {
            requirement_id: None,
            node_id: None,
            impact: "unknown",
            via: Vec::new(),
            target_ref: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub(super) enum FlowAction {
    Locate {
        #[serde(rename = "sessionId")]
        session_id: String,
        seq: Option<i64>,
    },
    ResolveWait {
        path: String,
        revision: u64,
    },
}

// ───────────────────────────── 投影 ─────────────────────────────

#[derive(Default)]
struct Gaps {
    items: Vec<FlowGap>,
}

impl Gaps {
    fn entry(&mut self, code: &'static str) -> &mut FlowGap {
        let index = match self.items.iter().position(|gap| gap.code == code) {
            Some(index) => index,
            None => {
                self.items.push(FlowGap {
                    code,
                    count: 0,
                    nodes: Vec::new(),
                    refs: Vec::new(),
                });
                self.items.len() - 1
            }
        };
        &mut self.items[index]
    }

    fn add(&mut self, code: &'static str, count: usize) {
        if count > 0 {
            self.entry(code).count += count;
        }
    }

    fn node(&mut self, code: &'static str, node: &str) {
        let gap = self.entry(code);
        gap.count += 1;
        if gap.nodes.len() < GAP_NODES_MAX {
            gap.nodes.push(node.to_string());
        }
    }

    fn reference(&mut self, node: &str, field: &'static str) {
        let gap = self.entry("unknownReference");
        gap.count += 1;
        if gap.refs.len() < GAP_NODES_MAX {
            gap.refs.push(FlowGapRef {
                node: node.to_string(),
                field,
            });
        }
    }

    fn finish(mut self) -> Vec<FlowGap> {
        self.items.sort_by(|a, b| a.code.cmp(b.code));
        self.items
    }
}

/// 任務在快照裡的位置。
#[derive(Clone, Copy, PartialEq, Eq)]
enum Place {
    /// 開放需求底下（需求的索引）。
    Open(usize),
    /// 已結束的需求底下、任務也結束了：只算進那個需求的數量。
    Ended(usize),
    /// 未結束、沒有可用的需求歸屬：單列在 `unowned`。
    Unowned,
    /// 已結束、沒有需求：不顯示。
    Hidden,
}

impl Place {
    fn displayed(self) -> bool {
        matches!(self, Self::Open(_) | Self::Unowned)
    }
}

/// 沿 `rework_of`（存的是編號）往回找到的返工鏈。
struct Chain {
    root: usize,
    parent: Option<usize>,
    depth: u32,
    /// 鏈上有指不到的編號或循環：輪次只能說「至少」。
    broken: bool,
    /// 任務自己記了 `rework_of`。
    recorded: bool,
}

fn nonempty(value: &Option<String>) -> Option<&str> {
    value.as_deref().map(str::trim).filter(|v| !v.is_empty())
}

fn code_key(code: &str) -> String {
    code.trim().to_ascii_uppercase()
}

fn is_open_task(task: &FlowTask) -> bool {
    !matches!(task.status.as_str(), "done" | "cancelled")
}

/// 需求編號裡的數字（R12 → 12），同級排序照數字比，不照字串比。
fn id_number(id: &str) -> u64 {
    let digits: String = id
        .chars()
        .skip_while(|c| !c.is_ascii_digit())
        .take_while(|c| c.is_ascii_digit())
        .collect();
    digits.parse().unwrap_or(RANK_NO_NUMBER)
}

fn rank_of(attention: Attention, id: &str) -> (u8, u64, String) {
    (attention as u8, id_number(id), id.to_string())
}

fn resolve_chain(tasks: &[FlowTask], code_to_idx: &HashMap<String, usize>, idx: usize) -> Chain {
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
            Some(parent) if seen.insert(parent) => {
                cur = parent;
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
}

/// 任務自己的需求，沒有時用批次的需求（面板的規則，`dashboard_summary.rs` 的 `resolve_direct_req`）。
fn direct_requirement<'a>(
    task: &'a FlowTask,
    batches: &'a [TeamBatch],
    batch_index: &HashMap<&str, usize>,
) -> Option<&'a str> {
    nonempty(&task.requirement_id).or_else(|| {
        nonempty(&task.batch_id)
            .and_then(|batch| batch_index.get(batch))
            .and_then(|&bi| nonempty(&batches[bi].requirement_id))
    })
}

/// 任務的狀態：只認與這個任務綁定的執行證據。
fn task_state(
    task: &FlowTask,
    attempts: &[&FlowAttempt],
    member: Option<&FlowMember>,
) -> (NodeState, Option<&'static str>, Vec<FlowEvidence>) {
    match task.status.as_str() {
        "done" => (NodeState::Done, None, Vec::new()),
        "cancelled" => (NodeState::Cancelled, None, Vec::new()),
        "blocked" => (NodeState::Blocked, None, Vec::new()),
        "pending" => {
            // 與任務列的判斷相同（`app/lib/logic/team_task_groups.dart` 的 `teamTaskRowStatus`）。
            let wait = task.wait_reason.as_deref().unwrap_or("");
            let reason = if wait.starts_with("等待资源：") {
                "waitingResource"
            } else if wait.starts_with("启动失败：") {
                "startFailed"
            } else if task.delivered_at.is_some() {
                return (NodeState::Assigned, Some("delivered"), Vec::new());
            } else if nonempty(&task.queue_id).is_some() {
                "memberQueue"
            } else {
                "notDelivered"
            };
            (NodeState::Queued, Some(reason), Vec::new())
        }
        "running" | "waiting_approval" => running_state(task, attempts, member),
        _ => (NodeState::Unknown, Some("unknownStatus"), Vec::new()),
    }
}

fn running_state(
    task: &FlowTask,
    attempts: &[&FlowAttempt],
    member: Option<&FlowMember>,
) -> (NodeState, Option<&'static str>, Vec<FlowEvidence>) {
    let mut evidence = Vec::new();
    let assignee = nonempty(&task.assignee);
    // 負責人最近一次已寫進 CLI 的輸入；之後還在排隊的提醒、補送不會蓋掉它。
    let written = attempts.iter().rev().find(|attempt| {
        Some(attempt.session_id.as_str()) == assignee && attempt.write_state == "written"
    });
    if let Some(attempt) = written {
        evidence.push(FlowEvidence::attempt(attempt));
    }
    if task.status == "waiting_approval" {
        return (NodeState::Waiting, Some("awaitingApproval"), evidence);
    }
    let Some(attempt) = written else {
        let reason = if attempts.is_empty() {
            "noAttempt"
        } else {
            "notWritten"
        };
        return (NodeState::Assigned, Some(reason), evidence);
    };
    if attempt.confirmed_at.is_none() && !attempt.turn_open {
        return (NodeState::Assigned, Some("notConfirmed"), evidence);
    }
    if attempt.concluded_at.is_some() {
        return (NodeState::Assigned, Some("concluded"), evidence);
    }
    let Some(member) = member else {
        return (NodeState::Unknown, Some("memberUnknown"), evidence);
    };
    let turn = member.turn_task_id.as_deref() == Some(task.id.as_str());
    evidence.push(FlowEvidence::cli(member.cli, turn));
    match (member.cli, turn) {
        (_, false) => (NodeState::Assigned, Some("notTurnTask"), evidence),
        (FlowCli::Busy, true) => (NodeState::Running, None, evidence),
        (FlowCli::Waiting, true) => (NodeState::Waiting, Some("cliWaiting"), evidence),
        (FlowCli::Unknown, true) => (NodeState::Unknown, Some("cliUnknown"), evidence),
        (FlowCli::Idle, true) => (NodeState::Assigned, Some("cliIdle"), evidence),
        (FlowCli::Stopped, true) => (NodeState::Assigned, Some("cliStopped"), evidence),
    }
}

/// 同一份快照的比對鍵：內容雜湊，舊資料沒有時用提交（`teamVerifySnapshot`）。
fn verify_key(job: &FlowVerify) -> &str {
    if job.snapshot.is_empty() {
        &job.commit
    } else {
        &job.snapshot
    }
}

/// 統筹最近一次要求這個驗證的時刻（`teamLeaderRequestAt`）：有逐人時刻時只看統筹與頁面那幾次；沒有時，
/// 要求者含統筹或沒有要求者，照整體的要求時刻，再沒有就照排隊時間。
fn leader_request_at(job: &FlowVerify, is_leader: &dyn Fn(&str) -> bool) -> Option<u64> {
    if !job.requests.is_empty() {
        return job
            .requests
            .iter()
            .filter(|(who, _)| who.as_str() == "page" || is_leader(who))
            .map(|(_, &at)| at)
            .max();
    }
    let asked = job.requesters.is_empty() || job.requesters.iter().any(|who| is_leader(who));
    asked.then(|| job.requested_at.unwrap_or(job.queued_at))
}

struct BatchVerify<'a> {
    snapshot: String,
    latest: Vec<&'a FlowVerify>,
    passed: usize,
    total: usize,
    active: usize,
    failed: usize,
    interrupted: usize,
}

/// 這批的驗證（照驗證膠囊的 `teamBatchVerify` 移植）：先挑出這批的那一份快照，該快照每個項目只看最新排進來的那一次。
/// 頁面只替整合中的批次比對；已結束的批次另外加上限：結束之後才要求的驗證屬於之後的批次。
fn match_batch_verify<'a>(
    batch: &TeamBatch,
    jobs: &[&'a FlowVerify],
    names: &[String],
    is_leader: &dyn Fn(&str) -> bool,
) -> Option<BatchVerify<'a>> {
    let until = if matches!(batch.status.as_str(), "running" | "integrating") {
        None
    } else {
        batch.ended_at
    };
    let after_end = |at: u64| until.is_some_and(|end| at > end);
    let mut snapshot: Option<&str> = None;
    if let Some(since) = batch.integrating_at {
        let mut newest: Option<u64> = None;
        for job in jobs {
            let key = verify_key(job);
            let Some(at) = leader_request_at(job, is_leader) else {
                continue;
            };
            if key.is_empty() || at < batch.started_at || after_end(at) {
                continue;
            }
            if at < since && job.finished_at.is_some_and(|finished| finished < since) {
                continue;
            }
            if newest.is_none_or(|n| at > n) {
                newest = Some(at);
                snapshot = Some(key);
            }
        }
    } else {
        // 舊批次沒有整合時刻：統筹最早一次排入不早於批次開始的快照，取最晚一次排入最晚的那一份。
        let mut spans: Vec<(&str, u64, u64)> = Vec::new();
        for job in jobs {
            let key = verify_key(job);
            if key.is_empty()
                || after_end(job.queued_at)
                || !(job.requesters.is_empty() || job.requesters.iter().any(|who| is_leader(who)))
            {
                continue;
            }
            match spans.iter().position(|(k, _, _)| *k == key) {
                Some(pos) => {
                    spans[pos].1 = spans[pos].1.min(job.queued_at);
                    spans[pos].2 = spans[pos].2.max(job.queued_at);
                }
                None => spans.push((key, job.queued_at, job.queued_at)),
            }
        }
        let mut newest: Option<u64> = None;
        for (key, first, last) in spans {
            if first < batch.started_at || newest.is_some_and(|n| last <= n) {
                continue;
            }
            newest = Some(last);
            snapshot = Some(key);
        }
    }
    let snapshot = snapshot?.to_string();
    Some(tally_batch_verify(snapshot, jobs, names))
}

/// 本輪的驗證（`batchRound`）：`jobs` 是記錄裡這批的輪次等於批次目前輪次的那些；
/// 取統筹要求時刻最新的那一份快照，每個項目只看排進來最晚的那一次。
fn match_batch_round<'a>(
    jobs: &[&'a FlowVerify],
    names: &[String],
    is_leader: &dyn Fn(&str) -> bool,
) -> Option<BatchVerify<'a>> {
    let newest = jobs
        .iter()
        .filter(|job| !verify_key(job).is_empty())
        .max_by_key(|job| {
            (
                leader_request_at(job, is_leader).unwrap_or(job.queued_at),
                job.queued_at,
            )
        })?;
    Some(tally_batch_verify(
        verify_key(newest).to_string(),
        jobs,
        names,
    ))
}

/// 選定快照之後：該快照每個項目只看最新排進來的那一次，總數是驗證設定的項目加上這份快照跑過、設定裡沒有的名稱。
fn tally_batch_verify<'a>(
    snapshot: String,
    jobs: &[&'a FlowVerify],
    names: &[String],
) -> BatchVerify<'a> {
    let mut latest: Vec<&FlowVerify> = Vec::new();
    for &job in jobs {
        if verify_key(job) != snapshot || job.name.is_empty() {
            continue;
        }
        match latest.iter().position(|seen| seen.name == job.name) {
            Some(pos) if job.queued_at > latest[pos].queued_at => latest[pos] = job,
            Some(_) => {}
            None => latest.push(job),
        }
    }
    let mut all_names: Vec<&str> = names
        .iter()
        .map(String::as_str)
        .filter(|name| !name.is_empty())
        .collect();
    for job in &latest {
        if !all_names.contains(&job.name.as_str()) {
            all_names.push(&job.name);
        }
    }
    let count = |status: &[&str]| {
        latest
            .iter()
            .filter(|job| status.contains(&job.status.as_str()))
            .count()
    };
    BatchVerify {
        snapshot,
        passed: count(&["passed"]),
        total: all_names.len(),
        active: count(&["queued", "running"]),
        failed: count(&["failed"]),
        interrupted: count(&["interrupted"]),
        latest,
    }
}

/// 驗證記錄可能已被清除（`verify.rs` 的 `prune`：結束超過 7 天，或全後端超過 200 筆）：這時比不上不能說成「未驗證」。
fn verify_may_be_cleared(reference: u64, now_ms: u64, retention: &FlowVerifyRetention) -> bool {
    reference.saturating_add(verify::HISTORY_AGE_MS) < now_ms
        || (retention.finished >= verify::HISTORY_LIMIT
            && retention
                .oldest_finished
                .is_some_and(|oldest| oldest > reference))
}

fn verify_node_state(status: &str) -> NodeState {
    match status {
        "queued" => NodeState::Queued,
        "running" => NodeState::Running,
        "passed" => NodeState::Done,
        "failed" => NodeState::Failed,
        "interrupted" => NodeState::Interrupted,
        _ => NodeState::Unknown,
    }
}

/// 驗證欄的總狀態：照這個順序取第一個出現的；全部通過才是 passed。
const VERIFY_STATE_ORDER: [&str; 9] = [
    "failed",
    "running",
    "interrupted",
    "incomplete",
    "notStarted",
    "expired",
    "notRecorded",
    "notApplicable",
    "passed",
];

fn is_waiting_incident_kind(kind: &str) -> bool {
    matches!(kind, "awaitingApproval" | "awaitingAnswer")
}

/// 只讀投影：照輸入的資料列算出流程快照，不碰資料庫與記憶體狀態。
pub(super) fn project(input: &FlowInput, now_ms: u64) -> FlowSnapshot {
    let mut gaps = Gaps::default();
    for &code in &input.failures {
        gaps.add(code, 1);
    }
    gaps.add("verifyRowUnreadable", input.verify_unreadable);

    let tasks = &input.tasks;
    let n = tasks.len();
    let req_index: HashMap<&str, usize> = input
        .requirements
        .iter()
        .enumerate()
        .map(|(i, r)| (r.id.as_str(), i))
        .collect();
    let batch_index: HashMap<&str, usize> = input
        .batches
        .iter()
        .enumerate()
        .map(|(i, b)| (b.id.as_str(), i))
        .collect();
    let members: HashMap<&str, &FlowMember> = input
        .members
        .iter()
        .map(|m| (m.session_id.as_str(), m))
        .collect();
    let mut leaders: HashSet<&str> = input.leader_sessions.iter().map(String::as_str).collect();
    for member in &input.members {
        if matches!(member.role.as_str(), "leader" | "acting_leader") {
            leaders.insert(&member.session_id);
        }
    }
    let is_leader = |session: &str| leaders.contains(session);

    // 節點 ID：同一團隊裡編號重複時接上任務 ID，同一份快照內不重複。
    let mut code_count: HashMap<String, usize> = HashMap::new();
    for task in tasks {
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
    let node_to_idx: HashMap<&str, usize> = node_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();

    // 返工鏈、有效需求與有效批次（返工任務沒有時用根任務的，與面板相同）。
    let chains: Vec<Chain> = (0..n)
        .map(|idx| resolve_chain(tasks, &code_to_idx, idx))
        .collect();
    let mut eff_req: Vec<Option<&str>> = Vec::with_capacity(n);
    let mut eff_batch: Vec<Option<&str>> = Vec::with_capacity(n);
    for (idx, task) in tasks.iter().enumerate() {
        let chain = &chains[idx];
        let root = &tasks[chain.root];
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

    // 位置：開放需求、已結束需求、未歸屬或不顯示。
    let mut place: Vec<Place> = Vec::with_capacity(n);
    let mut req_of: Vec<Option<usize>> = Vec::with_capacity(n);
    for (idx, task) in tasks.iter().enumerate() {
        let open = is_open_task(task);
        let found = eff_req[idx].and_then(|rid| req_index.get(rid).copied());
        req_of.push(found);
        let p = match (eff_req[idx], found) {
            (Some(_), Some(ri)) if input.requirements[ri].status == "open" => Place::Open(ri),
            (Some(_), Some(_)) if open => {
                gaps.node("taskInEndedRequirement", &node_ids[idx]);
                Place::Unowned
            }
            (Some(_), Some(ri)) => Place::Ended(ri),
            (Some(_), None) if open => {
                gaps.reference(&node_ids[idx], "requirementId");
                Place::Unowned
            }
            (None, _) if open => {
                gaps.node("legacyTasksWithoutRequirement", &node_ids[idx]);
                Place::Unowned
            }
            _ => Place::Hidden,
        };
        place.push(p);
    }

    let stats: HashMap<&str, &FlowAttemptStats> = input
        .attempt_stats
        .iter()
        .map(|s| (s.task_id.as_str(), s))
        .collect();
    let mut attempts_by: HashMap<&str, Vec<&FlowAttempt>> = HashMap::new();
    for attempt in &input.attempts {
        attempts_by
            .entry(attempt.task_id.as_str())
            .or_default()
            .push(attempt);
    }
    let mut reviews_by: HashMap<&str, Vec<&FlowReview>> = HashMap::new();
    for review in &input.reviews {
        reviews_by
            .entry(review.task_id.as_str())
            .or_default()
            .push(review);
    }
    for list in reviews_by.values_mut() {
        list.sort_by_key(|review| review.created_at);
    }
    let events: HashMap<&str, &FlowTaskEvents> = input
        .task_events
        .iter()
        .map(|e| (e.task_id.as_str(), e))
        .collect();

    // 任務節點（只建要顯示的）。
    let mut task_nodes: Vec<Option<TaskNode>> = Vec::with_capacity(n);
    for (idx, task) in tasks.iter().enumerate() {
        if !place[idx].displayed() {
            task_nodes.push(None);
            continue;
        }
        let requirement_id = match place[idx] {
            Place::Open(ri) => Some(input.requirements[ri].id.clone()),
            _ => req_of[idx].map(|ri| input.requirements[ri].id.clone()),
        };
        let mut batch_id = None;
        let mut batch_requirement_id = None;
        if let Some(bid) = eff_batch[idx] {
            match batch_index.get(bid) {
                Some(&bi) => {
                    let batch = &input.batches[bi];
                    batch_id = Some(batch.id.clone());
                    if let (Some(own), Some(theirs)) = (
                        nonempty(&task.requirement_id),
                        nonempty(&batch.requirement_id),
                    ) {
                        if own != theirs && req_index.contains_key(theirs) {
                            gaps.node("batchRequirementMismatch", &node_ids[idx]);
                            batch_requirement_id = Some(theirs.to_string());
                        }
                    }
                }
                None => gaps.reference(&node_ids[idx], "batchId"),
            }
        }
        let owner_member = nonempty(&task.assignee).and_then(|sid| members.get(sid).copied());
        let owner = nonempty(&task.assignee).map(|sid| FlowOwner {
            member_id: sid.to_string(),
            name: owner_member.map(|m| m.name.clone()),
            agent: owner_member.map(|m| m.agent.clone()),
        });
        let attempts = attempts_by
            .get(task.id.as_str())
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let (state, state_reason, evidence) = task_state(task, attempts, owner_member);
        let chain = &chains[idx];
        let (round, round_at_least) = if chain.broken {
            (None, Some(chain.depth + 2))
        } else {
            (Some(chain.depth + 1), None)
        };
        // 只回快照裡有的節點：上一輪不顯示（已結束而沒有需求、在已結束的需求裡）時只給編號。
        let (rework_of, rework_source) = match (chain.recorded, chain.parent) {
            (false, _) => (None, "none"),
            (true, Some(parent)) if place[parent].displayed() => {
                (Some(node_ids[parent].clone()), "recorded")
            }
            (true, Some(_)) => (None, "outsideSnapshot"),
            (true, None) => {
                gaps.reference(&node_ids[idx], "reworkOf");
                (None, "unknown")
            }
        };
        let stat = stats.get(task.id.as_str());
        let review = reviews_by
            .get(task.id.as_str())
            .and_then(|list| list.last())
            .map(|review| FlowReviewRef {
                verdict: review.verdict.clone(),
                review_id: review.id.clone(),
                reviewer: review.reviewer.clone(),
                at: review.created_at,
            });
        let ended_at = match task.status.as_str() {
            "done" | "cancelled" => Some(task.finished_at.unwrap_or(task.updated_at)),
            _ => None,
        };
        let event = events.get(task.id.as_str());
        // 統筹記了階段（或記了審查對象）的任務放那一欄；沒記的放「其他」，計入 `stageNotRecorded`。
        let (stage, stage_name, stage_source) = match plan::task_stage(task) {
            Some((stage, name)) => (stage, name, "explicit"),
            None => {
                gaps.node("stageNotRecorded", &node_ids[idx]);
                ("other", None, "notRecorded")
            }
        };
        let (review_of, review_of_code, review_target_source) = match nonempty(&task.review_of) {
            None => (None, None, None),
            Some(raw) => {
                let hint = flow_records::strip_task_prefix(raw);
                match code_to_idx
                    .get(&code_key(hint))
                    .or_else(|| id_to_idx.get(hint))
                    .copied()
                    .filter(|&ti| ti != idx)
                {
                    Some(ti) if place[ti].displayed() => (
                        Some(node_ids[ti].clone()),
                        Some(tasks[ti].code.clone()),
                        Some("recorded"),
                    ),
                    Some(ti) => (None, Some(tasks[ti].code.clone()), Some("outsideSnapshot")),
                    None => {
                        gaps.reference(&node_ids[idx], "reviewOf");
                        (None, None, Some("unknown"))
                    }
                }
            }
        };
        task_nodes.push(Some(TaskNode {
            id: node_ids[idx].clone(),
            kind: "task",
            task_id: task.id.clone(),
            task_code: task.code.clone(),
            title: task.title.clone(),
            requirement_id,
            batch_id,
            batch_requirement_id,
            stage,
            stage_name,
            stage_source,
            state,
            state_reason,
            status: task.status.clone(),
            wait_reason: nonempty(&task.wait_reason).map(str::to_string),
            owner,
            created_at: task.created_at,
            started_at: task.delivered_at.or_else(|| stat.and_then(|s| s.first_at)),
            ended_at,
            round,
            round_at_least,
            rework_of,
            rework_of_code: chain.parent.map(|p| tasks[p].code.clone()),
            rework_source,
            retries: stat.map_or(0, |s| s.retries),
            attempts: stat.map_or(0, |s| s.attempts),
            review,
            review_of,
            review_of_code,
            review_target_source,
            evidence,
            wait_ids: Vec::new(),
            last_event_seq: event.map(|e| e.last_seq),
            last_event_at: event.map(|e| e.last_at),
        }));
    }

    // 等待：審批與提問卡、受阻、看守事故、共同等待；一件只計一次。定位不會提交任何東西，不看輸入權（有來源會話就給）。
    let locate = |session: Option<&str>, seq: Option<i64>| -> Option<FlowAction> {
        let session = session?;
        Some(FlowAction::Locate {
            session_id: session.to_string(),
            seq,
        })
    };
    let role_of = |session: Option<&str>| -> Option<String> {
        session.and_then(|s| members.get(s)).map(|m| m.role.clone())
    };
    let target_of = |idx: usize| -> FlowTarget {
        FlowTarget {
            requirement_id: match place[idx] {
                Place::Open(ri) => Some(input.requirements[ri].id.clone()),
                _ => None,
            },
            node_id: Some(node_ids[idx].clone()),
            impact: "direct",
            via: Vec::new(),
            target_ref: None,
        }
    };
    let mut waits: Vec<FlowWait> = Vec::new();
    let mut approval_by_session: HashMap<&str, usize> = HashMap::new();
    let mut seen_approvals: HashSet<&str> = HashSet::new();
    for approval in &input.approvals {
        if approval.approval_id.is_empty() || !seen_approvals.insert(&approval.approval_id) {
            continue;
        }
        let id = format!("approval:{}", approval.approval_id);
        let question = approval.question.is_some();
        let mut targets = Vec::new();
        let mut node_id = None;
        if let Some(task_id) = nonempty(&approval.task_id) {
            match id_to_idx.get(task_id) {
                None => gaps.reference(&id, "taskId"),
                Some(&ti) if place[ti].displayed() => {
                    node_id = Some(node_ids[ti].clone());
                    // 提問卡沒有記錄影響範圍：不綁到任何節點，頂部照樣計 1 件。
                    if !question {
                        targets.push(target_of(ti));
                    }
                }
                Some(_) => {}
            }
        }
        let known = !targets.is_empty();
        if !known {
            targets.push(FlowTarget::unknown());
        }
        let session = nonempty(&approval.session_id);
        waits.push(FlowWait {
            id,
            kind: if question { "question" } else { "approval" },
            wait_id: None,
            watchdog_kind: None,
            source: FlowWaitSource {
                session_id: session.map(str::to_string),
                role: role_of(session),
                approval_id: Some(approval.approval_id.clone()),
                incident_id: None,
                node_id,
                seq: Some(approval.seq),
            },
            reason: Some(match &approval.question {
                Some(text) => text.clone(),
                None => approval.summary.clone(),
            }),
            detail: None,
            tool: Some(approval.tool.clone()).filter(|tool| !tool.is_empty()),
            since: approval.created_at,
            user_pending: true,
            options: approval.options.clone(),
            targets,
            targets_known: known,
            related: Vec::new(),
            action: locate(session, Some(approval.seq)),
            state: "open",
            revision: None,
            waiting_on: None,
            raises_blocked: false,
        });
        if let Some(session) = session {
            approval_by_session
                .entry(session)
                .or_insert(waits.len() - 1);
        }
    }

    let reports: HashMap<&str, &FlowBlockedReport> = input
        .blocked_reports
        .iter()
        .map(|r| (r.task_id.as_str(), r))
        .collect();
    let mut blocked_wait: HashMap<usize, usize> = HashMap::new();
    for (idx, task) in tasks.iter().enumerate() {
        if task.status != "blocked" || !place[idx].displayed() {
            continue;
        }
        let report = reports.get(task.id.as_str()).copied();
        let session = report
            .and_then(|r| nonempty(&r.session_id))
            .or(nonempty(&task.assignee));
        let seq = report
            .map(|r| r.seq)
            .or_else(|| events.get(task.id.as_str()).map(|e| e.last_seq));
        let waiting_on = report
            .and_then(|r| r.waiting_on.as_deref())
            .and_then(flow_records::stored_waiting_on)
            .map(str::to_string);
        let waiting_user = waiting_on.as_deref() == Some("user");
        waits.push(FlowWait {
            id: format!("blocked:{}", node_ids[idx].trim_start_matches("task:")),
            kind: "blocked",
            wait_id: None,
            watchdog_kind: None,
            source: FlowWaitSource {
                session_id: session.map(str::to_string),
                role: role_of(session),
                approval_id: None,
                incident_id: None,
                node_id: Some(node_ids[idx].clone()),
                seq,
            },
            reason: report.and_then(|r| r.summary.clone()),
            detail: None,
            tool: None,
            since: report.map_or(task.updated_at, |r| r.at),
            user_pending: waiting_user,
            options: Vec::new(),
            targets: vec![target_of(idx)],
            targets_known: true,
            related: Vec::new(),
            action: locate(session, seq),
            state: "open",
            revision: None,
            waiting_on,
            raises_blocked: !waiting_user,
        });
        blocked_wait.insert(idx, waits.len() - 1);
    }

    let mut incidents: Vec<&IncidentRow> = input.incidents.iter().collect();
    incidents.sort_by(|a, b| (a.priority, a.since, &a.id).cmp(&(b.priority, b.since, &b.id)));
    let mut incident_wait: HashMap<(usize, bool), usize> = HashMap::new();
    for incident in incidents {
        let wait_id = format!("watchdog:{}", incident.id);
        let Some(&ti) = id_to_idx.get(incident.task_id.as_str()) else {
            gaps.reference(&wait_id, "taskId");
            continue;
        };
        if !place[ti].displayed() {
            continue;
        }
        let waiting = is_waiting_incident_kind(&incident.kind);
        let blocks = !waiting && incident.kind != "awaitingInstruction";
        let assignee = nonempty(&tasks[ti].assignee);
        // 同一會話已有開著的審批或提問卡：同一件事，併進那一件。
        let merged_into = (if waiting {
            assignee.and_then(|s| approval_by_session.get(s)).copied()
        } else {
            blocked_wait.get(&ti).copied()
        })
        .or_else(|| incident_wait.get(&(ti, waiting)).copied());
        if let Some(wi) = merged_into {
            let question = waits[wi].kind == "question";
            waits[wi].related.push(wait_id);
            if blocks && !question {
                waits[wi].raises_blocked = true;
            }
            continue;
        }
        let seq = events.get(tasks[ti].id.as_str()).map(|e| e.last_seq);
        waits.push(FlowWait {
            id: wait_id,
            kind: "watchdog",
            wait_id: None,
            watchdog_kind: Some(incident.kind.clone()),
            source: FlowWaitSource {
                session_id: assignee.map(str::to_string),
                role: role_of(assignee),
                approval_id: None,
                incident_id: Some(incident.id.clone()),
                node_id: Some(node_ids[ti].clone()),
                seq,
            },
            reason: Some(incident.reason.clone()),
            detail: None,
            tool: None,
            since: incident.since,
            user_pending: waiting,
            options: Vec::new(),
            targets: vec![target_of(ti)],
            targets_known: true,
            related: Vec::new(),
            action: locate(assignee, seq),
            state: "open",
            revision: None,
            waiting_on: None,
            raises_blocked: blocks,
        });
        incident_wait.insert((ti, waiting), waits.len() - 1);
    }

    // 共同等待：只列仍開著的，照等待時長由久到近（`since` 由小到大，再照編號）排；
    // 直接目標來自 `team_wait_targets` 與以該等待為前置且未移除的依賴，間接波及在依賴投影後沿未滿足邊補上。
    let mut open_shared: Vec<&WaitRow> = input.waits.iter().filter(|w| w.state == "open").collect();
    open_shared.sort_by(|a, b| {
        a.created_at
            .cmp(&b.created_at)
            .then_with(|| id_number(&a.id).cmp(&id_number(&b.id)))
            .then_with(|| a.id.cmp(&b.id))
    });
    let mut step_waits: Vec<Vec<String>> = vec![Vec::new(); input.steps.len()];
    let mut shared_seed_keys: Vec<(usize, Vec<String>)> = Vec::new();
    for shared in open_shared {
        let wait_full_id = format!("wait:{}", shared.id);
        let mut raw_refs: Vec<&str> = Vec::new();
        let mut seen_refs: HashSet<String> = HashSet::new();
        for target_ref in &shared.targets {
            if seen_refs.insert(target_ref.trim().to_ascii_uppercase()) {
                raw_refs.push(target_ref.as_str());
            }
        }
        for dep in &input.dependencies {
            if dep.removed_at.is_some() {
                continue;
            }
            if matches!(
                split_ref(&dep.before_ref),
                Some((RefKind::Wait, id)) if id.eq_ignore_ascii_case(&shared.id)
            ) && seen_refs.insert(dep.after_ref.trim().to_ascii_uppercase())
            {
                raw_refs.push(dep.after_ref.as_str());
            }
        }

        let mut targets: Vec<FlowTarget> = Vec::new();
        let mut seed_keys: Vec<String> = Vec::new();
        let mut seen_targets: HashSet<String> = HashSet::new();
        for raw in raw_refs {
            let Some((kind, id)) = split_ref(raw) else {
                gaps.reference(&wait_full_id, "targets");
                continue;
            };
            match kind {
                RefKind::Task => {
                    let Some(&ti) = code_to_idx.get(&code_key(id)) else {
                        gaps.reference(&wait_full_id, "targets");
                        continue;
                    };
                    let canon = format!("task:{}", tasks[ti].code);
                    let key = canon.to_ascii_uppercase();
                    if !seen_targets.insert(key.clone()) {
                        continue;
                    }
                    seed_keys.push(key);
                    for step in &input.steps {
                        if step
                            .task_code
                            .as_deref()
                            .is_some_and(|c| code_key(c) == code_key(&tasks[ti].code))
                        {
                            seed_keys.push(format!("STEP:{}", step.id.to_ascii_uppercase()));
                        }
                    }
                    let node_id = place[ti].displayed().then(|| node_ids[ti].clone());
                    let requirement_id = match place[ti] {
                        Place::Open(ri) | Place::Ended(ri) => {
                            Some(input.requirements[ri].id.clone())
                        }
                        _ => None,
                    };
                    let target_ref = node_id.is_none().then_some(canon);
                    targets.push(FlowTarget {
                        requirement_id,
                        node_id,
                        impact: "direct",
                        via: Vec::new(),
                        target_ref,
                    });
                }
                RefKind::Step => {
                    let Some(si) = input
                        .steps
                        .iter()
                        .position(|s| s.id.eq_ignore_ascii_case(id))
                    else {
                        gaps.reference(&wait_full_id, "targets");
                        continue;
                    };
                    let step = &input.steps[si];
                    let canon = format!("step:{}", step.id);
                    let key = canon.to_ascii_uppercase();
                    if !seen_targets.insert(key.clone()) {
                        continue;
                    }
                    seed_keys.push(key);
                    if let Some(code) = nonempty(&step.task_code) {
                        seed_keys.push(format!("TASK:{}", code_key(code)));
                    }
                    if !step_waits[si].contains(&wait_full_id) {
                        step_waits[si].push(wait_full_id.clone());
                    }
                    let req_idx = input
                        .requirements
                        .iter()
                        .position(|r| r.id.eq_ignore_ascii_case(&step.requirement_id));
                    let shown = req_idx.is_some_and(|ri| input.requirements[ri].status == "open");
                    let node_id = shown.then(|| canon.clone());
                    let requirement_id = req_idx.map(|ri| input.requirements[ri].id.clone());
                    let target_ref = node_id.is_none().then_some(canon);
                    targets.push(FlowTarget {
                        requirement_id,
                        node_id,
                        impact: "direct",
                        via: Vec::new(),
                        target_ref,
                    });
                }
                RefKind::Requirement => {
                    let Some(ri) = input
                        .requirements
                        .iter()
                        .position(|r| r.id.eq_ignore_ascii_case(id))
                    else {
                        gaps.reference(&wait_full_id, "targets");
                        continue;
                    };
                    let rid = &input.requirements[ri].id;
                    let canon = format!("requirement:{rid}");
                    let key = canon.to_ascii_uppercase();
                    if !seen_targets.insert(key.clone()) {
                        continue;
                    }
                    seed_keys.push(key);
                    targets.push(FlowTarget {
                        requirement_id: Some(rid.clone()),
                        node_id: None,
                        impact: "direct",
                        via: Vec::new(),
                        target_ref: Some(canon),
                    });
                }
                RefKind::Wait => {
                    gaps.reference(&wait_full_id, "targets");
                }
            }
        }
        let known = !targets.is_empty();
        if !known {
            targets.push(FlowTarget::unknown());
        }
        let session = nonempty(&shared.source_session_id);
        let options = shared
            .options
            .iter()
            .map(|opt| FlowOption {
                id: Some(opt.id.clone()),
                label: opt.label.clone(),
                description: opt.description.clone(),
            })
            .collect();
        waits.push(FlowWait {
            id: wait_full_id,
            kind: "shared",
            wait_id: Some(shared.id.clone()),
            watchdog_kind: None,
            source: FlowWaitSource {
                session_id: session.map(str::to_string),
                role: role_of(session),
                approval_id: None,
                incident_id: None,
                node_id: None,
                seq: shared.source_seq,
            },
            reason: Some(shared.question.clone()),
            detail: shared.detail.clone(),
            tool: None,
            since: shared.created_at,
            user_pending: true,
            options,
            targets,
            targets_known: known,
            related: Vec::new(),
            action: Some(FlowAction::ResolveWait {
                path: format!("/teams/{}/waits/{}/resolve", input.team_id, shared.id),
                revision: shared.revision,
            }),
            state: "open",
            revision: Some(shared.revision),
            waiting_on: None,
            raises_blocked: false,
        });
        if known {
            shared_seed_keys.push((waits.len() - 1, seed_keys));
        }
    }

    for wait in &waits {
        for target in &wait.targets {
            if target.impact != "direct" {
                continue;
            }
            let Some(idx) = target.node_id.as_deref().and_then(|id| node_to_idx.get(id)) else {
                continue;
            };
            if let Some(node) = task_nodes[*idx].as_mut() {
                if !node.wait_ids.contains(&wait.id) {
                    node.wait_ids.push(wait.id.clone());
                }
            }
        }
    }

    // 批次的歸屬：批次自己的需求；沒有時是最早引用它的任務的需求。
    let mut first_task_req: HashMap<&str, usize> = HashMap::new();
    for idx in 0..n {
        if let (Some(bid), Some(ri)) = (eff_batch[idx], req_of[idx]) {
            first_task_req.entry(bid).or_insert(ri);
        }
    }
    let mut batch_home: Vec<Option<usize>> = Vec::with_capacity(input.batches.len());
    for batch in &input.batches {
        let own = nonempty(&batch.requirement_id);
        let home = match own.map(|rid| req_index.get(rid).copied()) {
            Some(Some(ri)) => Some(ri),
            other => {
                if other.is_some() {
                    gaps.reference(&format!("batch:{}", batch.id), "requirementId");
                }
                first_task_req.get(batch.id.as_str()).copied()
            }
        };
        batch_home.push(home);
    }

    let mut by_req: HashMap<usize, Vec<usize>> = HashMap::new();
    for (idx, p) in place.iter().enumerate() {
        if let Place::Open(ri) | Place::Ended(ri) = *p {
            by_req.entry(ri).or_default().push(idx);
        }
        if let (Place::Unowned, Some(ri)) = (*p, req_of[idx]) {
            by_req.entry(ri).or_default().push(idx);
        }
    }
    // 返工次數照鏈的深度算，不照返工任務數（同一輪拆成多個返工任務仍是一次）；斷鏈的至少再多一次（輪次的 `roundAtLeast`）。
    let reworks_of = |list: &[usize]| -> u32 {
        list.iter()
            .map(|&i| chains[i].depth + u32::from(chains[i].broken))
            .max()
            .unwrap_or(0)
    };
    let counts_of = |list: &[usize]| -> FlowCounts {
        let mut counts = FlowCounts {
            reworks: reworks_of(list),
            ..Default::default()
        };
        for &i in list {
            counts.tasks += 1;
            match tasks[i].status.as_str() {
                "done" => counts.done += 1,
                "cancelled" => counts.cancelled += 1,
                _ => counts.open += 1,
            }
            if chains[i].recorded {
                counts.rework_tasks += 1;
            }
        }
        counts
    };

    // 被未取消的返工任務指向的任務：不再是審查分支的末端。
    let reworked: HashSet<usize> = (0..n)
        .filter(|&idx| tasks[idx].status != "cancelled")
        .filter_map(|idx| chains[idx].parent)
        .collect();

    // 統筹記下的計畫步驟（含需求已結束的，依賴要看它們的狀態）。
    let work = plan::Tasks {
        tasks,
        place: &place,
        req_of: &req_of,
        eff_batch: &eff_batch,
        node_ids: &node_ids,
        task_nodes: &task_nodes,
        code_to_idx: &code_to_idx,
        batch_index: &batch_index,
        reviews_by: &reviews_by,
        children: plan::Tasks::children_of(tasks, &chains),
    };
    let steps = plan::step_views(input, &work, &step_waits, &mut gaps);

    // 開放需求。
    let mut requirements: Vec<FlowRequirement> = Vec::new();
    let mut failures = 0;
    for (ri, requirement) in input.requirements.iter().enumerate() {
        if requirement.status != "open" {
            continue;
        }
        let all: &[usize] = by_req.get(&ri).map(Vec::as_slice).unwrap_or(&[]);
        let list: Vec<usize> = all
            .iter()
            .copied()
            .filter(|&i| place[i] == Place::Open(ri))
            .collect();
        let rid = requirement.id.clone();
        let mut nodes: Vec<FlowNode> = Vec::new();
        let mut node_states: Vec<NodeState> = Vec::new();
        // 各階段欄（照 `STAGE_ORDER`）的節點與明確項目的狀態；沒記階段的任務放「其他」。
        let mut column_nodes: [Vec<String>; 6] = Default::default();
        let mut column_states: [Vec<NodeState>; 6] = Default::default();
        for &i in &list {
            if let Some(node) = &task_nodes[i] {
                node_states.push(node.state);
                let col = plan::stage_index(node.stage);
                column_nodes[col].push(node.id.clone());
                // 審查欄不算已結束的審查任務：審查的結果只看審查記錄。
                let ended = matches!(node.state, NodeState::Done | NodeState::Cancelled);
                if !(node.stage == "review" && ended) {
                    column_states[col].push(node.state);
                }
                nodes.push(FlowNode::Task(node.clone()));
            }
        }
        let own_steps: Vec<&plan::StepView> = steps
            .iter()
            .filter(|view| view.shown && view.requirement == Some(ri))
            .collect();
        for view in &own_steps {
            if view.node.status == "cancelled" {
                continue;
            }
            // 已接到任務、那個任務也在這一欄：只列任務節點，不重複列步驟。
            let with_task = view.task.is_some_and(|ti| {
                place[ti] == Place::Open(ri)
                    && task_nodes[ti]
                        .as_ref()
                        .is_some_and(|node| node.stage == view.node.stage)
            });
            if !with_task {
                let col = plan::stage_index(view.node.stage);
                column_nodes[col].push(view.node.id.clone());
                column_states[col].push(view.node.state);
            }
        }
        let [plan_nodes, develop_nodes, review_explicit, verify_explicit, deliver_explicit, other_nodes] =
            column_nodes;
        let explicit = |col: usize| plan::explicit_state(&column_states[col]);

        // 審查：每個分支看末端任務最新一筆審查。
        let mut review_nodes: Vec<String> = Vec::new();
        let mut has_reviews = false;
        for &i in &list {
            for review in reviews_by.get(tasks[i].id.as_str()).into_iter().flatten() {
                has_reviews = true;
                let id = format!("review:{}", review.id);
                review_nodes.push(id.clone());
                nodes.push(FlowNode::Review(ReviewNode {
                    id,
                    kind: "review",
                    review_id: review.id.clone(),
                    of: node_ids[i].clone(),
                    requirement_id: Some(rid.clone()),
                    batch_id: task_nodes[i]
                        .as_ref()
                        .and_then(|node| node.batch_id.clone()),
                    stage: "review",
                    stage_source: "derived",
                    state: NodeState::Done,
                    verdict: review.verdict.clone(),
                    reviewer: review.reviewer.clone(),
                    at: review.created_at,
                    counts: FlowReviewCounts {
                        must: review.must,
                        should: review.should,
                        optional: review.optional,
                    },
                }));
            }
        }
        let mut branches = Vec::new();
        let (mut passed, mut rework, mut not_reviewed) = (0, 0, 0);
        for &tip in &list {
            // 記成方案、審查、整合驗證、交付的任務不需要代碼審查，不是分支。
            if tasks[tip].status == "cancelled"
                || reworked.contains(&tip)
                || !plan::is_branch_stage(&tasks[tip])
            {
                continue;
            }
            let mut chain_idx = vec![tip];
            let mut cur = tip;
            let mut guard = HashSet::from([tip]);
            while let Some(parent) = chains[cur].parent {
                if !guard.insert(parent) {
                    break;
                }
                chain_idx.push(parent);
                cur = parent;
            }
            chain_idx.reverse();
            // 只放快照裡有的節點：不顯示的任務略過；審查節點只建在開放需求底下，未歸屬任務的審查不放。
            let mut path = Vec::new();
            for &i in &chain_idx {
                if !place[i].displayed() {
                    continue;
                }
                path.push(node_ids[i].clone());
                if !matches!(place[i], Place::Open(_)) {
                    continue;
                }
                for review in reviews_by.get(tasks[i].id.as_str()).into_iter().flatten() {
                    path.push(format!("review:{}", review.id));
                }
            }
            let verdict = reviews_by
                .get(tasks[tip].id.as_str())
                .and_then(|list| list.last())
                .map(|review| review.verdict.as_str());
            let state = match verdict {
                Some("pass") => {
                    passed += 1;
                    "passed"
                }
                Some("rework") => {
                    rework += 1;
                    "rework"
                }
                _ => {
                    not_reviewed += 1;
                    "notReviewed"
                }
            };
            // 根是鏈上第一個顯示的節點（末端一定顯示）。
            let root = chain_idx
                .iter()
                .copied()
                .find(|&i| place[i].displayed())
                .unwrap_or(tip);
            branches.push(FlowBranch {
                root: node_ids[root].clone(),
                tip: node_ids[tip].clone(),
                path,
                state,
                round: task_nodes[tip].as_ref().and_then(|node| node.round),
            });
        }
        let tips = branches.len();
        let review_state = if tips == 0 {
            "none"
        } else if !has_reviews {
            "notRecorded"
        } else if passed == tips {
            "done"
        } else if passed > 0 {
            "partial"
        } else if rework > 0 {
            "rework"
        } else {
            "pending"
        };
        let mut review_nodes = review_nodes;
        review_nodes.extend(review_explicit);
        let review_stage = FlowStage {
            state: plan::combine_derived(review_state, explicit(2)),
            nodes: review_nodes,
            passed: Some(passed),
            rework: Some(rework),
            not_reviewed: Some(not_reviewed),
            failed: None,
        };

        // 批次、驗證與合入。
        let mut batch_views: Vec<FlowBatchView> = Vec::new();
        let mut verify_states: Vec<&'static str> = Vec::new();
        let mut current_states: Vec<&'static str> = Vec::new();
        let mut verify_nodes: Vec<String> = Vec::new();
        let mut verify_failed = 0;
        let mut merge_nodes: Vec<String> = Vec::new();
        let (mut has_home, mut has_current, mut has_merged) = (false, false, false);
        let referenced: HashSet<&str> = list.iter().filter_map(|&i| eff_batch[i]).collect();
        for (bi, batch) in input.batches.iter().enumerate() {
            let home = batch_home[bi] == Some(ri);
            if !home && !referenced.contains(batch.id.as_str()) {
                continue;
            }
            let current = matches!(batch.status.as_str(), "running" | "integrating");
            let mut verify_view = None;
            if home {
                has_home = true;
                has_current |= current;
                let view = batch_verify_view(
                    batch, input, &is_leader, now_ms, &rid, &mut nodes, &mut gaps,
                );
                verify_nodes.extend(view.nodes.iter().cloned());
                if batch.status != "cancelled" {
                    verify_states.push(view.state);
                    if current {
                        current_states.push(view.state);
                        verify_failed += view.failed;
                    }
                }
                verify_view = Some(view);
                if batch.status == "merged" {
                    has_merged = true;
                    let id = format!("merge:{}", batch.id);
                    merge_nodes.push(id.clone());
                    nodes.push(FlowNode::Merge(MergeNode {
                        id,
                        kind: "merge",
                        batch_id: batch.id.clone(),
                        requirement_id: Some(rid.clone()),
                        stage: "deliver",
                        stage_source: "derived",
                        state: NodeState::Done,
                        merged_commit: batch.merged_commit.clone(),
                        ended_at: batch.ended_at,
                    }));
                }
            }
            batch_views.push(FlowBatchView {
                id: batch.id.clone(),
                title: batch.title.clone(),
                status: batch.status.clone(),
                current,
                home,
                started_at: batch.started_at,
                integrating_at: batch.integrating_at,
                ended_at: batch.ended_at,
                merged_commit: batch.merged_commit.clone(),
                verify: verify_view,
            });
        }
        failures += verify_failed;
        let pick = |states: &[&'static str]| -> &'static str {
            VERIFY_STATE_ORDER
                .iter()
                .copied()
                .find(|state| states.contains(state))
                .unwrap_or("notRecorded")
        };
        let verify_state = if !current_states.is_empty() {
            pick(&current_states)
        } else {
            pick(&verify_states)
        };
        let deliver_state = deliver_state_of(has_home, has_merged, has_current);
        verify_nodes.extend(verify_explicit);
        merge_nodes.extend(deliver_explicit);

        // 關注程度與排序（只看直接目標，間接波及不算等決定）。
        let in_req = |wait: &FlowWait| {
            wait.targets.iter().any(|target| {
                target.impact == "direct" && target.requirement_id.as_deref() == Some(rid.as_str())
            })
        };
        let user_pending = waits.iter().any(|w| w.user_pending && in_req(w));
        let failed = current_states.contains(&"failed");
        let blocked = node_states.contains(&NodeState::Blocked)
            || waits.iter().any(|w| w.raises_blocked && in_req(w));
        let running = node_states.contains(&NodeState::Running);
        let queued = node_states.iter().any(|state| {
            matches!(
                state,
                NodeState::Queued | NodeState::Assigned | NodeState::Unknown | NodeState::Waiting
            )
        });
        let attention = if user_pending {
            Attention::UserPending
        } else if failed {
            Attention::Failed
        } else if blocked {
            Attention::Blocked
        } else if running {
            Attention::Running
        } else if queued {
            Attention::Queued
        } else if list.iter().any(|&i| tasks[i].status != "cancelled") {
            // 派過、任務都已結束，需求還開著：等關閉或交付，不是「未派发」。
            Attention::Settled
        } else {
            Attention::Undispatched
        };
        let wait_ids = waits
            .iter()
            .filter(|w| in_req(w))
            .map(|w| w.id.clone())
            .collect();
        let task_list: Vec<&TaskNode> = list
            .iter()
            .filter_map(|&i| task_nodes[i].as_ref())
            .collect();
        let rounds = task_list.iter().filter_map(|node| node.round).max();
        // 計畫步驟排在其他節點後面，照編號（含已取消的）。
        nodes.extend(
            own_steps
                .iter()
                .map(|view| FlowNode::Step(view.node.clone())),
        );
        // 需求與歸在它的批次的變更事件也算進最後事件。
        let record_events: Vec<(i64, u64)> = input
            .requirement_events
            .get(&rid)
            .copied()
            .into_iter()
            .chain(
                input
                    .batches
                    .iter()
                    .enumerate()
                    .filter(|(bi, _)| batch_home[*bi] == Some(ri))
                    .filter_map(|(_, batch)| input.batch_events.get(&batch.id).copied()),
            )
            .collect();
        let milestones = (!input.deliveries.is_empty())
            .then(|| milestones_of(input, requirement, ri, &list, &batch_home));
        requirements.push(FlowRequirement {
            id: rid.clone(),
            title: requirement.title.clone(),
            status: requirement.status.clone(),
            attention,
            rank: rank_of(attention, &rid),
            created_at: requirement.created_at,
            updated_at: requirement.updated_at,
            finished_at: requirement.finished_at,
            stages: FlowStages {
                plan: FlowStage {
                    state: explicit(0).unwrap_or("notRecorded"),
                    nodes: plan_nodes,
                    ..Default::default()
                },
                develop: FlowStage {
                    state: explicit(1).unwrap_or("notRecorded"),
                    nodes: develop_nodes,
                    ..Default::default()
                },
                review: review_stage,
                verify: FlowStage {
                    state: plan::combine_derived(
                        if has_home {
                            verify_state
                        } else {
                            "notRecorded"
                        },
                        explicit(3),
                    ),
                    nodes: verify_nodes,
                    failed: Some(verify_failed),
                    ..Default::default()
                },
                deliver: FlowStage {
                    state: plan::combine_derived(deliver_state, explicit(4)),
                    nodes: merge_nodes,
                    ..Default::default()
                },
                other: FlowStage {
                    state: explicit(5).unwrap_or("none"),
                    nodes: other_nodes,
                    ..Default::default()
                },
            },
            next: plan::next_steps(&own_steps),
            batches: batch_views,
            branches,
            rework: FlowRework {
                rounds,
                reworks: reworks_of(&list),
                rework_tasks: list.iter().filter(|&&i| chains[i].recorded).count(),
                retries: task_list.iter().map(|node| node.retries).sum(),
                unknown_chains: list.iter().filter(|&&i| chains[i].broken).count(),
            },
            counts: counts_of(&list),
            milestones,
            nodes,
            wait_ids,
            last_event_seq: task_list
                .iter()
                .filter_map(|node| node.last_event_seq)
                .chain(record_events.iter().map(|event| event.0))
                .max(),
            last_event_at: task_list
                .iter()
                .filter_map(|node| node.last_event_at)
                .chain(record_events.iter().map(|event| event.1))
                .max(),
        });
    }
    requirements.sort_by(|a, b| a.rank.cmp(&b.rank));

    // 已結束的需求：最近結束的在前，只回前幾個。
    let mut ended_idx: Vec<usize> = (0..input.requirements.len())
        .filter(|&ri| input.requirements[ri].status != "open")
        .collect();
    ended_idx.sort_by(|&a, &b| {
        let (ra, rb) = (&input.requirements[a], &input.requirements[b]);
        let at = |r: &TeamRequirement| r.finished_at.unwrap_or(r.updated_at);
        at(rb)
            .cmp(&at(ra))
            .then_with(|| id_number(&rb.id).cmp(&id_number(&ra.id)))
            .then_with(|| rb.id.cmp(&ra.id))
    });
    let ended_count = ended_idx.len();
    let ended_requirements: Vec<FlowEndedRequirement> = ended_idx
        .into_iter()
        .take(input.ended_limit)
        .map(|ri| {
            let requirement = &input.requirements[ri];
            let list: &[usize] = by_req.get(&ri).map(Vec::as_slice).unwrap_or(&[]);
            FlowEndedRequirement {
                id: requirement.id.clone(),
                title: requirement.title.clone(),
                status: requirement.status.clone(),
                attention: Attention::Ended,
                rank: rank_of(Attention::Ended, &requirement.id),
                finished_at: requirement.finished_at,
                counts: counts_of(list),
                merged: input
                    .batches
                    .iter()
                    .enumerate()
                    .filter(|(bi, batch)| batch_home[*bi] == Some(ri) && batch.status == "merged")
                    .map(|(_, batch)| FlowMerged {
                        batch_id: batch.id.clone(),
                        title: batch.title.clone(),
                        merged_commit: batch.merged_commit.clone(),
                        ended_at: batch.ended_at,
                    })
                    .collect(),
                milestones: (!input.deliveries.is_empty())
                    .then(|| milestones_of(input, requirement, ri, list, &batch_home)),
            }
        })
        .collect();

    let unowned_nodes: Vec<TaskNode> = (0..n)
        .filter(|&i| place[i] == Place::Unowned)
        .filter_map(|i| task_nodes[i].clone())
        .collect();

    // 依賴：需求一端的滿足條件要看開放需求的階段、畫的節點要看各欄，所以排在需求之後。
    let shown_requirements = plan::Requirements {
        shown_ended: ended_requirements.iter().map(|r| r.id.as_str()).collect(),
        open: requirements
            .iter()
            .map(|r| (r.id.as_str(), &r.stages))
            .collect(),
        drawn: requirements
            .iter()
            .flat_map(|r| r.stages.columns())
            .flat_map(|column| column.nodes.iter().map(String::as_str))
            .chain(unowned_nodes.iter().map(|node| node.id.as_str()))
            .collect(),
    };
    let dependencies = plan::dependencies(input, &work, &steps, &shown_requirements, &mut gaps);

    // 共同等待的間接波及（potential）：從直接目標出發，沿尚未滿足的 `requires` 依賴往後 BFS，記錄最短 `via`。
    if !shared_seed_keys.is_empty() && !dependencies.is_empty() {
        let mut adj: HashMap<String, Vec<&FlowDependency>> = HashMap::new();
        for dep in &dependencies {
            if dep.satisfied == Some(true) {
                continue;
            }
            if let Some(key) = dep
                .before_ref
                .as_deref()
                .or(dep.before.as_deref())
                .map(str::to_ascii_uppercase)
            {
                adj.entry(key).or_default().push(dep);
            }
        }
        // 步驟接到任務時兩者代表同一件工作，BFS 經過其中一端時也展開另一端出去的依賴。
        let mut aliases: HashMap<String, Vec<String>> = HashMap::new();
        for step in &steps {
            if let Some(code) = step.node.task_code.as_deref() {
                let s_key = format!("STEP:{}", step.node.step_id.to_ascii_uppercase());
                let t_key = format!("TASK:{}", code_key(code));
                aliases
                    .entry(s_key.clone())
                    .or_default()
                    .push(t_key.clone());
                aliases.entry(t_key).or_default().push(s_key);
            }
        }
        for (wi, seeds) in shared_seed_keys {
            let mut visited: HashSet<String> = seeds.iter().cloned().collect();
            let mut queue: VecDeque<(String, Vec<String>)> =
                seeds.into_iter().map(|k| (k, Vec::new())).collect();
            while let Some((cur, via)) = queue.pop_front() {
                let Some(edges) = adj.get(&cur) else {
                    continue;
                };
                for dep in edges {
                    let Some(next_raw) = dep.after_ref.as_deref().or(dep.after.as_deref()) else {
                        continue;
                    };
                    let next_key = next_raw.to_ascii_uppercase();
                    if !visited.insert(next_key.clone()) {
                        continue;
                    }
                    let mut next_via = via.clone();
                    next_via.push(dep.id.clone());
                    let is_req_ref = next_raw.to_ascii_lowercase().starts_with("requirement:");
                    let node_id = (!is_req_ref).then(|| dep.after.clone()).flatten();
                    let target_ref = node_id.is_none().then(|| next_raw.to_string());
                    waits[wi].targets.push(FlowTarget {
                        requirement_id: dep.after_requirement_id.clone(),
                        node_id,
                        impact: "potential",
                        via: next_via.clone(),
                        target_ref,
                    });
                    queue.push_back((next_key.clone(), next_via.clone()));
                    if let Some(linked) = aliases.get(&next_key) {
                        for alias in linked {
                            if visited.insert(alias.clone()) {
                                queue.push_back((alias.clone(), next_via.clone()));
                            }
                        }
                    }
                }
            }
        }
    }

    // 成員：以會話 ID 去重；是否執行中只看有沒有 running 節點。
    let shown: Vec<&TaskNode> = task_nodes.iter().flatten().collect();
    let owned = |member: &str, states: &[NodeState]| -> Vec<String> {
        shown
            .iter()
            .filter(|node| node.owner.as_ref().is_some_and(|o| o.member_id == member))
            .filter(|node| states.contains(&node.state))
            .map(|node| node.id.clone())
            .collect()
    };
    let mut member_views = Vec::new();
    let mut seen_members: HashSet<&str> = HashSet::new();
    for member in &input.members {
        if !seen_members.insert(&member.session_id) {
            continue;
        }
        let executing = owned(&member.session_id, &[NodeState::Running]);
        let queued = owned(&member.session_id, &[NodeState::Queued]);
        let assigned = owned(
            &member.session_id,
            &[NodeState::Assigned, NodeState::Unknown, NodeState::Waiting],
        );
        let state = if !executing.is_empty() {
            "executing".to_string()
        } else if member.live_state == "running" {
            "busy".to_string()
        } else {
            member.live_state.clone()
        };
        member_views.push(FlowMemberView {
            member_id: member.session_id.clone(),
            name: member.name.clone(),
            agent: member.agent.clone(),
            role: member.role.clone(),
            color_index: member.color_index,
            state,
            live_state: member.live_state.clone(),
            cli: member.cli,
            executing,
            queued,
            assigned,
        });
    }
    let executing_owners = owners_in(&shown, NodeState::Running);
    let queued_owners = owners_in(&shown, NodeState::Queued);

    let capabilities = FlowCapabilities::for_input(input);
    let pending: Vec<&FlowWait> = waits.iter().filter(|w| w.user_pending).collect();
    let pending_targets: HashSet<&str> = pending
        .iter()
        .flat_map(|w| w.targets.iter())
        .filter(|t| t.impact == "direct")
        .filter_map(|t| t.node_id.as_deref().or(t.target_ref.as_deref()))
        .collect();
    let blocked_summary = capabilities.blocked_reasons.then(|| {
        let (mut explicit, mut unclassified, mut waiting_user) = (0, 0, 0);
        for wait in waits.iter().filter(|w| w.kind == "blocked") {
            if wait.waiting_on.as_deref() == Some("user") {
                waiting_user += 1;
            } else {
                explicit += 1;
                if wait.waiting_on.is_none() {
                    unclassified += 1;
                }
            }
        }
        FlowBlockedSummary {
            explicit,
            unclassified,
            waiting_user,
        }
    });
    let summary = FlowSummary {
        open_requirements: requirements.len(),
        executing_members: executing_owners.len(),
        queued_members: queued_owners.difference(&executing_owners).count(),
        user_pending: FlowUserPending {
            items: pending.len(),
            targets: pending_targets.len(),
            unknown_targets: pending.iter().filter(|w| !w.targets_known).count(),
        },
        failures,
        attention_requirements: requirements
            .iter()
            .filter(|r| r.attention.needs_attention())
            .count(),
        unowned_tasks: unowned_nodes.len(),
        blocked: blocked_summary,
    };

    let mut snapshot = FlowSnapshot {
        schema: FLOW_SCHEMA,
        team_id: input.team_id.clone(),
        revision: 0,
        last_seq: input.last_seq,
        as_of: 0,
        digest: String::new(),
        complete: input.failures.is_empty(),
        gaps: gaps.finish(),
        capabilities,
        access: FlowAccess {
            scope: "team",
            hidden_count: 0,
        },
        summary,
        members: member_views,
        requirements,
        ended: FlowEnded {
            count: ended_count,
            limit: input.ended_limit,
            requirements: ended_requirements,
        },
        unowned: FlowUnowned {
            count: unowned_nodes.len(),
            nodes: unowned_nodes,
        },
        dependencies,
        waits,
        deliveries: input.deliveries.clone(),
    };
    // 內容的雜湊不含 revision、asOf：內容沒變時用戶端不重畫。
    let bytes = serde_json::to_vec(&snapshot).unwrap_or_default();
    snapshot.digest = format!("sha256:{:x}", Sha256::digest(&bytes));
    snapshot.revision = input.revision;
    snapshot.as_of = now_ms;
    snapshot
}

/// 交付欄由記錄推得的狀態：只看歸在這個需求的批次有沒有、合入了沒有、還有沒有沒結束的。
fn deliver_state_of(has_home: bool, has_merged: bool, has_current: bool) -> &'static str {
    match (has_home, has_merged, has_current) {
        (false, _, _) => "notRecorded",
        (true, true, false) => "done",
        (true, true, true) => "partial",
        (true, false, true) => "notStarted",
        (true, false, false) => "none",
    }
}

/// 需求的四件事：任務完成、合入、需求關閉與交付分開給。`list` 與 `counts` 用同一組任務。
fn milestones_of(
    input: &FlowInput,
    requirement: &TeamRequirement,
    ri: usize,
    list: &[usize],
    batch_home: &[Option<usize>],
) -> FlowMilestones {
    let (mut done, mut total, mut done_at) = (0, 0, None);
    for &i in list {
        let task = &input.tasks[i];
        match task.status.as_str() {
            "cancelled" => continue,
            "done" => {
                done += 1;
                done_at = done_at.max(Some(task.finished_at.unwrap_or(task.updated_at)));
            }
            _ => {}
        }
        total += 1;
    }
    let tasks_state = if total == 0 {
        "none"
    } else if done == total {
        "done"
    } else {
        "open"
    };

    let (mut has_home, mut has_merged, mut has_current) = (false, false, false);
    let (mut merged_batches, mut merged_at) = (Vec::new(), None);
    for (bi, batch) in input.batches.iter().enumerate() {
        if batch_home[bi] != Some(ri) {
            continue;
        }
        has_home = true;
        has_current |= matches!(batch.status.as_str(), "running" | "integrating");
        if batch.status == "merged" {
            has_merged = true;
            merged_batches.push(batch.id.clone());
            merged_at = merged_at.max(batch.ended_at);
        }
    }
    let merged_state = deliver_state_of(has_home, has_merged, has_current);

    let records: Vec<&DeliveryRow> = input
        .deliveries
        .iter()
        .filter(|row| row.requirement_id == requirement.id)
        .collect();
    let delivered_state = if !records.is_empty() {
        "recorded"
    } else if requirement.status == "cancelled" {
        "notApplicable"
    } else if matches!(merged_state, "partial" | "done") || requirement.status == "done" {
        "notRecorded"
    } else {
        "notStarted"
    };
    FlowMilestones {
        tasks: MilestoneTasks {
            state: tasks_state,
            done,
            total,
            at: (tasks_state == "done").then_some(done_at).flatten(),
        },
        merged: MilestoneMerged {
            state: merged_state,
            batches: merged_batches,
            at: merged_at,
        },
        closed: MilestoneClosed {
            state: requirement.status.clone(),
            at: requirement.finished_at,
        },
        delivered: MilestoneDelivered {
            state: delivered_state,
            records: records.iter().map(|row| row.id.clone()).collect(),
            at: records.iter().map(|row| row.created_at).max(),
        },
    }
}

/// 處於某個狀態的節點的負責人（以會話 ID 去重）。
fn owners_in<'a>(nodes: &[&'a TaskNode], state: NodeState) -> HashSet<&'a str> {
    nodes
        .iter()
        .filter(|node| node.state == state)
        .filter_map(|node| node.owner.as_ref().map(|o| o.member_id.as_str()))
        .collect()
}

/// 一個歸在需求底下的批次的驗證：比對到的項目加成驗證節點，比不上時分出「未開始」「記錄已清除」「未記錄」。
/// 這批有帶批次的記錄時照 `batchRound` 比對（只認這一輪），沒有時照時間窗。
fn batch_verify_view(
    batch: &TeamBatch,
    input: &FlowInput,
    is_leader: &dyn Fn(&str) -> bool,
    now_ms: u64,
    requirement_id: &str,
    nodes: &mut Vec<FlowNode>,
    gaps: &mut Gaps,
) -> FlowBatchVerify {
    let tagged: Vec<&FlowVerify> = input
        .verifies
        .iter()
        .filter(|job| job.batches.contains_key(&batch.id))
        .collect();
    let team_tagged = input.verifies.iter().any(|job| !job.batches.is_empty());
    // 時間窗只看沒帶批次的記錄：明確帶了別的批次的不算這批的。團隊沒有帶批次的記錄時與之前相同，看全部。
    let untagged: Vec<&FlowVerify> = input
        .verifies
        .iter()
        .filter(|job| !team_tagged || job.batches.is_empty())
        .collect();
    let by_round = !tagged.is_empty();
    let match_rule = if by_round {
        "batchRound"
    } else {
        "integratingWindow"
    };
    let round = by_round.then_some(batch.integration_round);
    let history_of = |chosen: &[&FlowVerify]| -> Vec<FlowVerifyHistory> {
        let mut rest: Vec<(u64, &FlowVerify)> = tagged
            .iter()
            .filter(|job| !chosen.iter().any(|picked| picked.id == job.id))
            .map(|job| (job.batches[&batch.id], *job))
            .collect();
        rest.sort_by(|a, b| {
            b.0.cmp(&a.0)
                .then_with(|| b.1.queued_at.cmp(&a.1.queued_at))
                .then_with(|| a.1.id.cmp(&b.1.id))
        });
        rest.into_iter()
            .take(VERIFY_HISTORY_LIMIT)
            .map(|(round, job)| FlowVerifyHistory {
                job_id: job.id.clone(),
                name: job.name.clone(),
                round,
                status: job.status.clone(),
                snapshot: job.snapshot.clone(),
                queued_at: job.queued_at,
                ended_at: job.finished_at,
            })
            .collect()
    };
    let empty = |state: &'static str| FlowBatchVerify {
        state,
        match_rule,
        round,
        snapshot: None,
        passed: 0,
        total: 0,
        active: 0,
        failed: 0,
        interrupted: 0,
        nodes: Vec::new(),
        history: history_of(&[]),
    };
    match batch.status.as_str() {
        "running" => return empty("notStarted"),
        "cancelled" => return empty("notApplicable"),
        _ => {}
    }
    // 本輪的記錄優先；這一輪沒有帶批次的要求時退回時間窗，只看沒帶批次的記錄。
    let current_round: Vec<&FlowVerify> = tagged
        .iter()
        .copied()
        .filter(|job| job.batches.get(&batch.id) == Some(&batch.integration_round))
        .collect();
    let (matched, node_rule) =
        match match_batch_round(&current_round, &input.verify_names, is_leader) {
            Some(matched) => (Some(matched), "batchRound"),
            None => (
                match_batch_verify(batch, &untagged, &input.verify_names, is_leader),
                "integratingWindow",
            ),
        };
    let Some(matched) = matched else {
        let reference = batch.integrating_at.unwrap_or(batch.started_at);
        if verify_may_be_cleared(reference, now_ms, &input.verify_retention) {
            gaps.node("verifyRecordExpired", &format!("batch:{}", batch.id));
            return empty("expired");
        }
        return empty(if batch.status == "integrating" {
            "notStarted"
        } else {
            "notRecorded"
        });
    };
    let mut ids = Vec::new();
    for job in &matched.latest {
        // 同一次驗證可能同時是兩個批次的本輪驗證（一起整合），節點 ID 帶上批次才不重複。
        let id = format!("verify:{}:{}", batch.id, job.id);
        ids.push(id.clone());
        nodes.push(FlowNode::Verify(VerifyNode {
            id,
            kind: "verify",
            job_id: job.id.clone(),
            name: job.name.clone(),
            requirement_id: Some(requirement_id.to_string()),
            batch_id: Some(batch.id.clone()),
            stage: "verify",
            stage_name: Some(job.name.clone()),
            stage_source: "derived",
            match_rule: node_rule,
            round: (node_rule == "batchRound").then_some(batch.integration_round),
            state: verify_node_state(&job.status),
            status: job.status.clone(),
            commit: job.commit.clone(),
            snapshot: job.snapshot.clone(),
            failed_tests: job.failed_tests.clone(),
            queued_at: job.queued_at,
            ended_at: job.finished_at,
        }));
    }
    let state = if matched.failed > 0 {
        "failed"
    } else if matched.active > 0 {
        "running"
    } else if matched.total > 0 && matched.passed >= matched.total {
        "passed"
    } else if matched.interrupted > 0 {
        "interrupted"
    } else {
        "incomplete"
    };
    let history = if node_rule == "batchRound" {
        history_of(&matched.latest)
    } else {
        history_of(&[])
    };
    FlowBatchVerify {
        state,
        match_rule,
        round,
        snapshot: Some(matched.snapshot),
        passed: matched.passed,
        total: matched.total,
        active: matched.active,
        failed: matched.failed,
        interrupted: matched.interrupted,
        nodes: ids,
        history,
    }
}

// ───────────────────────────── 讀取 ─────────────────────────────

fn opt_u64(value: Option<i64>) -> Option<u64> {
    value.map(|v| v.max(0) as u64)
}

/// 在一個讀取交易裡讀完投影需要的資料列。`booted_at` 之前留下、還沒收場的審批卡屬於上一個後端（等著的 hook 已斷開），不算開著。
/// 驗證、看守事故與審批讀不到時記進 `failures`，其餘照常投影。
pub(super) fn load_flow_input(
    conn: &Connection,
    team_id: &str,
    booted_at: u64,
) -> Result<FlowInput> {
    let tx = conn.unchecked_transaction()?;
    let mut input = FlowInput {
        team_id: team_id.to_string(),
        ..Default::default()
    };
    input.last_seq = tx.query_row(
        "SELECT COALESCE(MAX(seq), 0) FROM team_events WHERE team_id = ?1",
        [team_id],
        |row| row.get(0),
    )?;
    input.requirements = dashboard::read_requirements(&tx, team_id)?;
    input.batches = dashboard::read_batches(&tx, team_id)?;
    input.tasks = read_tasks(&tx, team_id)?;
    input.attempt_stats = read_attempt_stats(&tx, team_id)?;
    input.attempts = read_live_attempts(&tx, team_id)?;
    input.reviews = read_reviews(&tx, team_id)?;
    input.steps = flow_records::read_steps(&tx, team_id)?;
    input.dependencies = flow_records::read_dependencies(&tx, team_id, false)?;
    input.waits = flow_waits::read_waits(&tx, team_id)?;
    input.deliveries = flow_deliveries::read_deliveries(&tx, team_id)?;
    let blocked: HashSet<String> = input
        .tasks
        .iter()
        .filter(|task| task.status == "blocked")
        .map(|task| task.id.clone())
        .collect();
    let scan = read_team_events(&tx, team_id, booted_at, &blocked)?;
    input.task_events = scan.task_events;
    input.blocked_reports = scan.blocked_reports;
    input.approvals = scan.approvals;
    input.has_blocked_reasons = scan.has_blocked_reasons;
    input.requirement_events = scan.requirement_events;
    input.batch_events = scan.batch_events;
    input.leader_sessions = read_leader_sessions(&tx, team_id)?;
    match read_verifies(&tx, team_id) {
        Ok((verifies, unreadable, retention)) => {
            input.verifies = verifies;
            input.verify_unreadable = unreadable;
            input.verify_retention = retention;
        }
        Err(error) => {
            crate::log_warn!("团队流程读取验证记录失败（team={team_id}）：{error:#}");
            input.failures.push("verifyReadFailed");
        }
    }
    match dashboard_summary::read_open_incidents(&tx, team_id) {
        Ok(incidents) => input.incidents = incidents,
        Err(error) => {
            crate::log_warn!("团队流程读取看守事故失败（team={team_id}）：{error:#}");
            input.failures.push("watchdogReadFailed");
        }
    }
    tx.commit()?;
    Ok(input)
}

fn read_tasks(conn: &Connection, team_id: &str) -> Result<Vec<FlowTask>> {
    let mut stmt = conn.prepare(
        "SELECT id, code, title, status, assignee_session_id, requirement_id, batch_id, rework_of,
                queue_id, wait_reason, created_at, updated_at, delivered_at, finished_at, stage, stage_name, review_of
         FROM team_tasks WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(FlowTask {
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
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_attempt_stats(conn: &Connection, team_id: &str) -> Result<Vec<FlowAttemptStats>> {
    let mut stmt = conn.prepare(
        "SELECT task_id, COUNT(*),
                SUM(CASE WHEN kind IN ('retry', 'resend', 'queueRetry', 'resume', 'reassign') THEN 1 ELSE 0 END),
                MIN(COALESCE(written_at, queued_at))
         FROM team_task_attempts WHERE team_id = ?1 GROUP BY task_id",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(FlowAttemptStats {
                task_id: row.get(0)?,
                attempts: row.get::<_, i64>(1)?.max(0) as u32,
                retries: row.get::<_, i64>(2)?.max(0) as u32,
                first_at: opt_u64(row.get(3)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_live_attempts(conn: &Connection, team_id: &str) -> Result<Vec<FlowAttempt>> {
    let mut stmt = conn.prepare(
        "SELECT a.task_id, a.id, a.session_id, a.kind, a.write_state, a.written_at, a.confirmed_at,
                COALESCE(w.turn_open, 0), w.concluded_at
         FROM team_task_attempts a
         JOIN team_tasks t ON t.id = a.task_id AND t.team_id = a.team_id
         LEFT JOIN team_watchdog_work w ON w.attempt_id = a.id
         WHERE a.team_id = ?1 AND t.status IN ('running', 'waiting_approval')
         ORDER BY a.rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(FlowAttempt {
                task_id: row.get(0)?,
                id: row.get(1)?,
                session_id: row.get(2)?,
                kind: row.get(3)?,
                write_state: row.get(4)?,
                written_at: opt_u64(row.get(5)?),
                confirmed_at: opt_u64(row.get(6)?),
                turn_open: row.get::<_, i64>(7)? != 0,
                concluded_at: opt_u64(row.get(8)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_reviews(conn: &Connection, team_id: &str) -> Result<Vec<FlowReview>> {
    let mut stmt = conn.prepare(
        "SELECT id, task_id, reviewer_session_id, verdict, must_count, should_count, optional_count, created_at
         FROM team_task_reviews WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(FlowReview {
                id: row.get(0)?,
                task_id: row.get(1)?,
                reviewer: row.get(2)?,
                verdict: row.get(3)?,
                must: row.get::<_, i64>(4)?.max(0) as u64,
                should: row.get::<_, i64>(5)?.max(0) as u64,
                optional: row.get::<_, i64>(6)?.max(0) as u64,
                created_at: row.get::<_, i64>(7)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 掃一次團隊事件（`read_team_events`）得到的三份資料。
#[derive(Debug, Default)]
struct EventScan {
    task_events: Vec<FlowTaskEvents>,
    blocked_reports: Vec<FlowBlockedReport>,
    approvals: Vec<FlowApproval>,
    has_blocked_reasons: bool,
    requirement_events: BTreeMap<String, (i64, u64)>,
    batch_events: BTreeMap<String, (i64, u64)>,
}

/// 團隊事件只照 `(team_id, seq)` 掃一次（`team_events` 沒有 `task_id` 索引，各算各的會一再全掃，關聯子查詢更會隨受阻回報數
/// 相乘），同時得到：每個任務最新的事件、受阻任務最新的一筆受阻回報、本後端啟動之後還開著的審批卡。內容（`payload_json`）
/// 只在受阻回報與啟動之後的審批時取。`blocked` 是目前受阻的任務 ID。
fn read_team_events(
    conn: &Connection,
    team_id: &str,
    booted_at: u64,
    blocked: &HashSet<String>,
) -> Result<EventScan> {
    let mut stmt = conn.prepare(
        "SELECT seq, kind, session_id, task_id, created_at,
                CASE WHEN kind IN ('task_blocked', 'requirement_update', 'batch_update')
                          OR (kind = 'approval' AND created_at >= ?2)
                     THEN payload_json END
         FROM team_events
         WHERE team_id = ?1
           AND (task_id IS NOT NULL OR kind IN ('approval', 'requirement_update', 'batch_update'))
         ORDER BY seq ASC",
    )?;
    let mut rows = stmt.query(params![team_id, booted_at as i64])?;
    let mut last: BTreeMap<String, FlowTaskEvents> = BTreeMap::new();
    let mut blocked_last: HashMap<String, FlowBlockedReport> = HashMap::new();
    let mut approvals = Vec::new();
    let mut has_blocked_reasons = false;
    let mut requirement_events = BTreeMap::new();
    let mut batch_events = BTreeMap::new();
    while let Some(row) = rows.next()? {
        let seq: i64 = row.get(0)?;
        let kind: String = row.get(1)?;
        let session_id: Option<String> = row.get(2)?;
        let task_id: Option<String> = row.get(3)?;
        let created_at = row.get::<_, i64>(4)?.max(0) as u64;
        let payload: Option<String> = row.get(5)?;
        if let Some(task) = &task_id {
            match last.get_mut(task) {
                Some(entry) => {
                    entry.last_seq = entry.last_seq.max(seq);
                    entry.last_at = entry.last_at.max(created_at);
                }
                None => {
                    last.insert(
                        task.clone(),
                        FlowTaskEvents {
                            task_id: task.clone(),
                            last_seq: seq,
                            last_at: created_at,
                        },
                    );
                }
            }
        }
        match (kind.as_str(), payload) {
            ("task_blocked", Some(payload)) => {
                let parsed = serde_json::from_str::<Value>(&payload).ok();
                let waiting_on = parsed
                    .as_ref()
                    .and_then(|value| value["waitingOn"].as_str())
                    .and_then(flow_records::stored_waiting_on)
                    .map(str::to_string);
                if waiting_on.is_some() {
                    has_blocked_reasons = true;
                }
                let Some(task) = task_id.filter(|task| blocked.contains(task)) else {
                    continue;
                };
                // 照 seq 由小到大掃：後來的蓋掉先前的，留下最新一筆。
                let summary = parsed
                    .as_ref()
                    .and_then(|value| value["summary"].as_str().map(str::to_string));
                blocked_last.insert(
                    task.clone(),
                    FlowBlockedReport {
                        task_id: task,
                        seq,
                        session_id,
                        summary,
                        waiting_on,
                        at: created_at,
                    },
                );
            }
            ("approval", Some(payload)) => {
                if let Some(approval) =
                    parse_approval(seq, session_id, task_id, &payload, created_at)
                {
                    approvals.push(approval);
                }
            }
            // 需求、批次的變更事件：照 seq 由小到大掃，留下各自最後一筆。
            (kind @ ("requirement_update" | "batch_update"), Some(payload)) => {
                let (key, target) = if kind == "requirement_update" {
                    ("requirementId", &mut requirement_events)
                } else {
                    ("batchId", &mut batch_events)
                };
                if let Some(id) = serde_json::from_str::<Value>(&payload)
                    .ok()
                    .and_then(|value| value[key].as_str().map(str::to_string))
                {
                    target.insert(id, (seq, created_at));
                }
            }
            _ => {}
        }
    }
    let mut blocked_reports: Vec<FlowBlockedReport> = blocked_last.into_values().collect();
    blocked_reports.sort_by_key(|report| report.seq);
    Ok(EventScan {
        task_events: last.into_values().collect(),
        blocked_reports,
        approvals,
        has_blocked_reasons,
        requirement_events,
        batch_events,
    })
}

fn read_leader_sessions(conn: &Connection, team_id: &str) -> Result<Vec<String>> {
    let mut stmt = conn.prepare(
        "SELECT session_id FROM team_members WHERE team_id = ?1 AND role IN ('leader', 'acting_leader')",
    )?;
    let rows = stmt
        .query_map([team_id], |row| row.get(0))?
        .collect::<rusqlite::Result<Vec<String>>>()?;
    Ok(rows)
}

fn read_verifies(
    conn: &Connection,
    team_id: &str,
) -> Result<(Vec<FlowVerify>, usize, FlowVerifyRetention)> {
    let mut verifies = Vec::new();
    let mut unreadable = 0;
    // 與驗證頁的順序相同：進行中的照寫入順序，已結束的照結束時間由新到舊。
    for sql in [
        "SELECT id, name, tree, status, data FROM team_verify
         WHERE team = ?1 AND status IN ('running', 'queued') ORDER BY rowid",
        "SELECT id, name, tree, status, data FROM team_verify
         WHERE team = ?1 AND finished IS NOT NULL AND status NOT IN ('running', 'queued')
         ORDER BY finished DESC, rowid DESC",
    ] {
        let mut stmt = conn.prepare(sql)?;
        let rows = stmt
            .query_map([team_id], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, String>(4)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (id, name, tree, status, data) in rows {
            match parse_verify(id, name, tree, status, &data) {
                Some(job) => verifies.push(job),
                None => unreadable += 1,
            }
        }
    }
    let retention = conn.query_row(
        "SELECT COUNT(*), MIN(finished) FROM team_verify WHERE finished IS NOT NULL",
        [],
        |row| {
            Ok(FlowVerifyRetention {
                finished: row.get::<_, i64>(0)?.max(0) as usize,
                oldest_finished: opt_u64(row.get(1)?),
            })
        },
    )?;
    Ok((verifies, unreadable, retention))
}

fn parse_verify(
    id: String,
    name: String,
    tree: String,
    status: String,
    data: &str,
) -> Option<FlowVerify> {
    let data: Value = serde_json::from_str(data).ok()?;
    let data = data.as_object()?;
    let text = |key: &str| {
        data.get(key)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let number = |key: &str| data.get(key).and_then(Value::as_u64);
    let strings = |key: &str| -> Vec<String> {
        data.get(key)
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default()
    };
    let requests = data
        .get("requests")
        .and_then(Value::as_object)
        .map(|items| {
            items
                .iter()
                .filter_map(|(who, at)| Some((who.clone(), at.as_u64()?)))
                .collect()
        })
        .unwrap_or_default();
    let batches = data
        .get("batches")
        .and_then(Value::as_object)
        .map(|items| {
            items
                .iter()
                .filter_map(|(batch, round)| Some((batch.clone(), round.as_u64()?)))
                .collect()
        })
        .unwrap_or_default();
    let snapshot = Some(text("tree")).filter(|t| !t.is_empty()).unwrap_or(tree);
    Some(FlowVerify {
        id,
        name,
        commit: text("commit"),
        snapshot,
        status,
        requesters: strings("requesters"),
        requests,
        requested_at: number("requestedAt"),
        queued_at: number("queuedAt").unwrap_or(0),
        finished_at: number("finishedAt"),
        failed_tests: strings("failedTests"),
        batches,
    })
}

/// 一筆審批事件（已經限在本後端啟動之後）：已收場（`resolved`）的、內容讀不出來的、沒有審批 ID 的不算開著。
fn parse_approval(
    seq: i64,
    session_id: Option<String>,
    task_id: Option<String>,
    payload: &str,
    created_at: u64,
) -> Option<FlowApproval> {
    let payload: Value = serde_json::from_str(payload).ok()?;
    if payload["resolved"].as_bool() == Some(true) || payload["resolved"].as_i64() == Some(1) {
        return None;
    }
    let approval_id = payload["approvalId"].as_str().filter(|id| !id.is_empty())?;
    // 提問卡（帶 questions）的第一個問題；權限審批沒有。
    let first = payload["questions"]
        .as_array()
        .and_then(|items| items.first());
    let question = first.map(|q| q["question"].as_str().unwrap_or("").to_string());
    let options = first
        .and_then(|q| q["options"].as_array())
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    Some(FlowOption {
                        id: None,
                        label: item["label"].as_str()?.to_string(),
                        description: item["description"].as_str().map(str::to_string),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    Some(FlowApproval {
        seq,
        session_id,
        task_id,
        approval_id: approval_id.to_string(),
        tool: payload["tool"].as_str().unwrap_or("").to_string(),
        summary: payload["summary"].as_str().unwrap_or("").to_string(),
        question,
        options,
        created_at,
    })
}

/// 成員與記憶體裡的即時狀態：沿用面板的 `live_member_inputs`（含它算好的輪到的任務，不再重算 `turn_task`），另外讀 CLI 狀態
/// （即時執行證據）。
fn flow_members(state: &AppState, team: &TeamRecord) -> Result<Vec<FlowMember>> {
    let inputs = dashboard_summary::live_member_inputs(state, team)?;
    let clis: HashMap<String, FlowCli> = {
        let live = state.sessions.live.lock().unwrap();
        inputs
            .iter()
            .map(|member| {
                let cli = if is_pending_session(&member.session_id) {
                    FlowCli::Stopped
                } else {
                    match live.get(&member.session_id) {
                        None => FlowCli::Stopped,
                        Some(runtime) => match runtime.cli.lock().unwrap().map(|(s, _)| s) {
                            Some(CliState::Busy | CliState::Background) => FlowCli::Busy,
                            Some(CliState::Waiting) => FlowCli::Waiting,
                            Some(CliState::Idle) => FlowCli::Idle,
                            Some(CliState::Unknown) | None => FlowCli::Unknown,
                        },
                    }
                };
                (member.session_id.clone(), cli)
            })
            .collect()
    };
    Ok(inputs
        .into_iter()
        .map(|member| FlowMember {
            cli: clis.get(&member.session_id).copied().unwrap_or_default(),
            session_id: member.session_id,
            name: member.display_name,
            role: member.role,
            agent: member.agent,
            color_index: member.color_index,
            live_state: member.state.live_state,
            turn_task_id: member.turn_task_id,
        })
        .collect())
}

/// 查詢參數：`view` 省略時維持原 schema 1 快照；`view=diagram` 回傳按需求讀取的流程圖視圖。
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct FlowQuery {
    pub(super) view: Option<String>,
    pub(super) requirement: Option<String>,
    pub(super) ended: Option<usize>,
}

fn build_flow(state: &AppState, team_id: &str, query: &FlowQuery) -> Result<Option<FlowSnapshot>> {
    let Some(team) = load_team(&state.store, team_id)? else {
        return Ok(None);
    };
    // 讀資料之前先取修訂號：讀取中途的變動一定換成更大的修訂號，用戶端收到推送會再取一次。
    let revision = super::revision();
    let members = flow_members(state, &team);
    let verify_names = find_project(&state.store, &team.project_id)
        .ok()
        .map(|project| verify::configured_names(FsPath::new(&project.path)))
        .unwrap_or_default();
    let mut input = {
        let conn = state.store.0.lock().unwrap();
        load_flow_input(&conn, &team.id, *BOOTED_AT)?
    };
    match members {
        Ok(members) => input.members = members,
        Err(error) => {
            crate::log_warn!("团队流程读取成员状态失败（team={}）：{error:#}", team.id);
            input.failures.push("membersReadFailed");
        }
    }
    input.revision = revision;
    input.verify_names = verify_names;
    input.ended_limit = query.ended.unwrap_or(ENDED_DEFAULT).min(ENDED_MAX);
    Ok(Some(project(&input, now())))
}

/// `GET /teams/{id}/flow`：權限與 `GET /teams/{id}` 相同（經 `auth::guard`）。
/// 不帶 `view` 時維持既有 `FlowSnapshot` 逐字不變；`view=diagram` 回傳流程圖 DTO。
pub(super) async fn flow(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: std::result::Result<Query<FlowQuery>, QueryRejection>,
) -> ApiResult<axum::response::Response> {
    use axum::response::IntoResponse;
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    match query.view.as_deref() {
        None => {
            let snapshot = blocking(move || build_flow(&state, &id, &query))
                .await?
                .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
            Ok(Json(snapshot).into_response())
        }
        Some("diagram") => diagram::flow_diagram(state, id, query).await,
        Some(_) => Err(ApiError::bad("查询参数无效")),
    }
}

#[cfg(test)]
mod tests;
