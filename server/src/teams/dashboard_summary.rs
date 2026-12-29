//! 團隊「面板」彙總接口（`GET /api/v1/teams/{id}/dashboard` 與 `GET /api/v1/teams/{id}/dashboard/usage`）。
//!
//! 彙總規則：
//! - 計算邏輯抽為純函式 `compute_dashboard`，與 SQLite 讀取完全分離，便於測試；
//! - 不讀取 `team_events.payload_json`、`team_tasks.prompt` 或 `team_verify` 的 `tail`；
//! - 送達時間僅退回至最早一次派送的 `team_task_attempts.written_at`（無則 `queued_at`），不退回 `dispatch` 事件；
//! - 看守事故不列舉種類，全部未解除事故均帶種類與原因，其中 `awaitingApproval`／`awaitingAnswer` 歸「等你」，等待統籌指示屬一般進行中，其餘歸「卡住」；
//! - 同鍵並行請求以 single-flight 合併，主面板與用量各自保有獨立記憶體快取。

use super::*;
use crate::usage::{self, BucketKind, Zone};
use axum::extract::rejection::QueryRejection;
use std::{collections::BTreeMap, path::Path as FsPath, sync::Condvar, time::Instant};

const DAY_MS: u64 = 86_400_000;
const MAX_CUSTOM_SPAN_MS: u64 = 180 * DAY_MS;
const ALL_WEEK_THRESHOLD_MS: u64 = 90 * DAY_MS;
const GANTT_MAX_ROWS: usize = 400;

const CACHE_MAX_ENTRIES: usize = 16;
const CACHE_IDLE_TTL: Duration = Duration::from_secs(600);
const DASHBOARD_FRESH_TTL: Duration = Duration::from_secs(60);
const DASHBOARD_MIN_RECOMPUTE_INTERVAL: Duration = Duration::from_secs(10);
const USAGE_FRESH_TTL: Duration = Duration::from_secs(300);

/// 事件時間退回查詢：只選 `task_id`、`kind`、`created_at` 三欄，絕不選取 `payload_json`。
pub(crate) const SQL_EVENT_TIMES: &str = "SELECT task_id, kind, created_at
    FROM team_events
    WHERE team_id = ?1
      AND task_id IS NOT NULL
      AND kind IN ('task_done', 'task_cancelled', 'task_blocked')
    ORDER BY seq ASC";

/// 任務彙總查詢：只選時間、狀態與歸類欄位，絕不選取 `prompt`。
pub(crate) const SQL_TASKS_FOR_DASHBOARD: &str =
    "SELECT id, code, assignee_session_id, title, status,
           created_at, delivered_at, finished_at, requirement_id, batch_id, rework_of
    FROM team_tasks
    WHERE team_id = ?1
    ORDER BY created_at ASC, rowid ASC";

/// 驗證紀錄查詢：全部 `json_extract` 均以 `json_valid(data)` 保護並略過損壞 JSON 列，
/// 且僅取彙總所需鍵，不將 `tail` 解進記憶體。
pub(crate) const SQL_VERIFY_FOR_DASHBOARD: &str =
    "SELECT id, name, tree, resource, status, finished,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.definitionHash') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.limit') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.queuedAt') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.startedAt') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.finishedAt') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.branch') END,
           CASE WHEN json_valid(data) THEN json_extract(data, '$.failedTests') END
    FROM team_verify
    WHERE team = ?1
      AND json_valid(data) = 1
    ORDER BY rowid ASC";

/// 未解除看守事故查詢：所有 `json_extract` 均以 `json_valid(i.data)` 保護，損壞列直接略過。
pub(crate) const SQL_OPEN_INCIDENTS: &str = "SELECT i.id, i.task_id, i.kind, i.since, i.data
    FROM team_watchdog_incidents i
    JOIN team_tasks t ON t.id = i.task_id AND t.team_id = i.team_id
    WHERE i.team_id = ?1
      AND i.resolved_at IS NULL
      AND json_valid(i.data) = 1
      AND t.status NOT IN ('done', 'cancelled')
      AND (
          i.attempt_id = ''
          OR NOT EXISTS (
              SELECT 1 FROM team_task_attempts a
              WHERE a.task_id = t.id AND a.team_id = t.team_id
          )
          OR i.attempt_id = (
              SELECT a.id FROM team_task_attempts a
              WHERE a.task_id = t.id AND a.team_id = t.team_id
              ORDER BY a.rowid DESC LIMIT 1
          )
      )
      AND (
          CASE WHEN json_valid(i.data) THEN json_extract(i.data, '$.sessionId') END IS NULL
          OR CASE WHEN json_valid(i.data) THEN json_extract(i.data, '$.sessionId') END = ''
          OR t.assignee_session_id IS NULL
          OR CASE WHEN json_valid(i.data) THEN json_extract(i.data, '$.sessionId') END = t.assignee_session_id
      )
    ORDER BY i.since ASC, i.id ASC";

/// 成員即時狀態所需任務欄位：僅供 `turn_task` 與 `watchdog::member_attention` 判斷，
/// 絕不選取 `prompt`。
pub(crate) const SQL_LIVE_TASKS_NO_PROMPT: &str =
    "SELECT id, assignee_session_id, status, created_at, delivered_at
    FROM team_tasks
    WHERE team_id = ?1
      AND status IN ('pending', 'running', 'waiting_approval', 'blocked', 'done')
    ORDER BY created_at ASC, rowid ASC";

// ---------------------------------------------------------------------------------------------------------------------
// 查詢參數與時間窗
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct DashboardQuery {
    pub range: Option<String>,
    pub from: Option<u64>,
    pub to: Option<u64>,
    pub tz: Option<i32>,
    #[serde(default)]
    pub refresh: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowView {
    pub from: u64,
    pub to: u64,
    pub range: String,
    pub bucket: BucketKind,
    pub tz: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimeSpan {
    pub from: u64,
    pub to: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct ResolvedWindow {
    pub from: u64,
    pub to: u64,
    pub range: String,
    pub bucket: BucketKind,
    pub zone: Zone,
    pub tz_minutes: i32,
    pub previous: Option<TimeSpan>,
}

impl ResolvedWindow {
    fn view(&self) -> WindowView {
        WindowView {
            from: self.from,
            to: self.to,
            range: self.range.clone(),
            bucket: self.bucket,
            tz: self.tz_minutes,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WindowError {
    InvalidParams,
    RangeTooLong,
}

impl WindowError {
    fn into_api_error(self) -> ApiError {
        match self {
            Self::InvalidParams => ApiError::bad("查询参数无效"),
            Self::RangeTooLong => ApiError::bad("时间范围过长"),
        }
    }
}

pub(crate) fn parse_zone(tz: Option<i32>, ref_ms: u64) -> (Zone, i32) {
    match tz.filter(|minutes| minutes.abs() <= 14 * 60) {
        Some(minutes) => (Zone::Fixed(minutes * 60), minutes),
        None => {
            let offset_sec = usage::local_offset((ref_ms / 1000) as i64);
            (Zone::Local, (offset_sec / 60) as i32)
        }
    }
}

/// 依查詢參數解析時間窗、前一窗與分桶粒度；`earliest_ms` 僅在 `range=all` 時用作起點。
pub(crate) fn resolve_window(
    query: &DashboardQuery,
    now_ms: u64,
    earliest_ms: Option<u64>,
) -> std::result::Result<ResolvedWindow, WindowError> {
    let (zone, tz_minutes) = parse_zone(query.tz, now_ms);
    if query.from.is_some() || query.to.is_some() {
        let (Some(from), Some(to)) = (query.from, query.to) else {
            return Err(WindowError::InvalidParams);
        };
        if from >= to {
            return Err(WindowError::InvalidParams);
        }
        let span = to - from;
        if span > MAX_CUSTOM_SPAN_MS {
            return Err(WindowError::RangeTooLong);
        }
        let bucket = if span <= 2 * DAY_MS {
            BucketKind::Hour
        } else if span > ALL_WEEK_THRESHOLD_MS {
            BucketKind::Week
        } else {
            BucketKind::Day
        };
        let previous = from.checked_sub(span).map(|prev_from| TimeSpan {
            from: prev_from,
            to: from,
        });
        return Ok(ResolvedWindow {
            from,
            to,
            range: "custom".into(),
            bucket,
            zone,
            tz_minutes,
            previous,
        });
    }

    let range = query.range.as_deref().unwrap_or("7d");
    match range {
        "24h" => {
            let span = DAY_MS;
            let from = now_ms.saturating_sub(span);
            let previous = from.checked_sub(span).map(|prev_from| TimeSpan {
                from: prev_from,
                to: from,
            });
            Ok(ResolvedWindow {
                from,
                to: now_ms,
                range: "24h".into(),
                bucket: BucketKind::Hour,
                zone,
                tz_minutes,
                previous,
            })
        }
        "7d" => {
            let span = 7 * DAY_MS;
            let from = now_ms.saturating_sub(span);
            let previous = from.checked_sub(span).map(|prev_from| TimeSpan {
                from: prev_from,
                to: from,
            });
            Ok(ResolvedWindow {
                from,
                to: now_ms,
                range: "7d".into(),
                bucket: BucketKind::Day,
                zone,
                tz_minutes,
                previous,
            })
        }
        "30d" => {
            let span = 30 * DAY_MS;
            let from = now_ms.saturating_sub(span);
            let previous = from.checked_sub(span).map(|prev_from| TimeSpan {
                from: prev_from,
                to: from,
            });
            Ok(ResolvedWindow {
                from,
                to: now_ms,
                range: "30d".into(),
                bucket: BucketKind::Day,
                zone,
                tz_minutes,
                previous,
            })
        }
        "all" => {
            let fallback_from = now_ms.saturating_sub(7 * DAY_MS);
            let from = earliest_ms
                .filter(|&ts| ts > 0 && ts < now_ms)
                .unwrap_or(fallback_from);
            let span = now_ms.saturating_sub(from);
            let bucket = if span > ALL_WEEK_THRESHOLD_MS {
                BucketKind::Week
            } else {
                BucketKind::Day
            };
            Ok(ResolvedWindow {
                from,
                to: now_ms,
                range: "all".into(),
                bucket,
                zone,
                tz_minutes,
                previous: None,
            })
        }
        _ => Err(WindowError::InvalidParams),
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// 純輸入列型別與回應模型
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct TaskRow {
    pub id: String,
    pub code: String,
    pub assignee_session_id: Option<String>,
    pub title: String,
    pub status: String,
    pub created_at: u64,
    pub delivered_at: Option<u64>,
    pub finished_at: Option<u64>,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub rework_of: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct AttemptRow {
    pub task_id: String,
    pub queued_at: u64,
    pub written_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(crate) struct EventTimeRow {
    pub task_id: String,
    pub kind: String,
    pub created_at: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct VerifyRow {
    pub id: String,
    pub name: String,
    pub tree: String,
    pub resource: String,
    pub status: String,
    pub finished: Option<u64>,
    pub definition_hash: String,
    pub limit: usize,
    pub queued_at: Option<u64>,
    pub started_at: Option<u64>,
    pub finished_at: Option<u64>,
    pub branch: Option<String>,
    pub failed_tests: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IncidentView {
    pub id: String,
    pub kind: String,
    pub since: u64,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub(crate) struct IncidentRow {
    pub id: String,
    pub task_id: String,
    pub kind: String,
    pub priority: u8,
    pub since: u64,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub(crate) struct TaskReviewRow {
    pub task_id: String,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
    pub verdict: String,
    pub report_path: Option<String>,
    pub created_at: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct MemberReviewRow {
    pub member_session_id: String,
    pub score: u8,
    pub created_at: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct MemberInput {
    pub session_id: String,
    pub display_name: String,
    pub role: String,
    pub agent: String,
    pub profile: Option<String>,
    pub color_index: Option<u8>,
    pub queued: usize,
    pub state: MemberStateView,
    /// `turn_task` 推出的這一輪的任務 ID（流程快照的執行證據沿用，不再重算）。
    pub turn_task_id: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct DashboardInput {
    pub as_of_seq: i64,
    pub revision: u64,
    pub verify_config_names: Vec<String>,
    pub requirements: Vec<dashboard::TeamRequirement>,
    pub batches: Vec<dashboard::TeamBatch>,
    pub tasks: Vec<TaskRow>,
    pub attempts: Vec<AttemptRow>,
    pub events: Vec<EventTimeRow>,
    pub verifies: Vec<VerifyRow>,
    pub incidents: Vec<IncidentRow>,
    pub task_reviews: Vec<TaskReviewRow>,
    pub member_reviews: Vec<MemberReviewRow>,
    pub members: Vec<MemberInput>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DashboardResponse {
    pub generated_at: u64,
    pub as_of_seq: i64,
    pub revision: u64,
    pub stale: bool,
    pub window: WindowView,
    pub previous: Option<TimeSpan>,
    pub coverage: CoverageView,
    pub headline: HeadlineView,
    pub progress: ProgressView,
    pub quality: QualityView,
    pub efficiency: EfficiencyView,
    pub members: Vec<DashboardMemberView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CoverageView {
    pub tasks: usize,
    pub classified: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HeadlineView {
    pub tasks_done: CountHeadline,
    pub verify_first_pass_rate: RateHeadline,
    pub rework_rate: RateHeadline,
    pub task_work_p50: DurationHeadline,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CountHeadline {
    pub value: usize,
    pub previous: Option<usize>,
    pub series: Vec<usize>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RateHeadline {
    pub value: Option<f64>,
    pub previous: Option<f64>,
    pub series: Vec<Option<f64>>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DurationHeadline {
    pub value: Option<u64>,
    pub p90: Option<u64>,
    pub previous: Option<u64>,
    pub series: Vec<Option<u64>>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskCounts {
    pub total: usize,
    pub done: usize,
    pub cancelled: usize,
    pub open: usize,
    pub stuck: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RequirementProgress {
    pub id: String,
    pub title: String,
    pub quote: Option<String>,
    pub status: String,
    pub created_at: u64,
    pub finished_at: Option<u64>,
    pub tasks: TaskCounts,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchProgress {
    pub id: String,
    pub requirement_id: Option<String>,
    pub title: String,
    pub status: String,
    pub merged_commit: Option<String>,
    pub started_at: u64,
    pub ended_at: Option<u64>,
    /// 最近一次改成整合中的時刻（見 `dashboard::TeamBatch::integrating_at`）；沒有時不帶。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub integrating_at: Option<u64>,
    pub tasks: TaskCounts,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GanttRow {
    pub task_id: String,
    pub code: String,
    pub title: String,
    pub assignee: Option<String>,
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub rework_of: Option<String>,
    pub root: String,
    pub status: String,
    pub created_at: u64,
    pub delivered: Option<u64>,
    pub end: Option<u64>,
    pub time_incomplete: bool,
    pub incidents: Vec<IncidentView>,
    pub waiting_approval: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenTaskView {
    pub task_id: String,
    pub code: String,
    pub title: String,
    pub assignee: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requirement_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub batch_id: Option<String>,
    pub status: String,
    pub delivered: Option<u64>,
    pub incidents: Vec<IncidentView>,
    pub blocked_since: Option<u64>,
    pub waiting_approval: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProgressView {
    pub requirements: Vec<RequirementProgress>,
    pub batches: Vec<BatchProgress>,
    pub unclassified: TaskCounts,
    pub gantt: Vec<GanttRow>,
    pub gantt_truncated: bool,
    pub open: Vec<OpenTaskView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QualityView {
    pub verify: VerifyQualityView,
    pub flaky: FlakyView,
    pub rework: ReworkQualityView,
    pub reviews: ReviewsQualityView,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifyQualityView {
    pub names: Vec<String>,
    pub by_name: Vec<VerifyByNameView>,
    pub series: Vec<VerifySeriesPoint>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifyByNameView {
    pub name: String,
    pub passed: usize,
    pub failed: usize,
    pub interrupted: usize,
    pub pass_rate: Option<f64>,
    pub first_passed: usize,
    pub first_total: usize,
    pub first_pass_rate: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifySeriesPoint {
    pub at: u64,
    pub by_name: BTreeMap<String, VerifyBucketCell>,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifyBucketCell {
    pub passed: usize,
    pub failed: usize,
    pub first_passed: usize,
    pub first_total: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FlakyView {
    pub failed: usize,
    pub passed_on_rerun: usize,
    pub tests: Vec<FlakyTestView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FlakyTestView {
    pub verify_name: String,
    pub test: String,
    pub failed: usize,
    pub passed_on_rerun: usize,
    pub last_at: u64,
    pub branch: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReworkQualityView {
    pub chains_done: usize,
    pub reworked: usize,
    pub rework_tasks: usize,
    pub rate: Option<f64>,
    pub avg_rounds: Option<f64>,
    pub series: Vec<ReworkSeriesPoint>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReworkSeriesPoint {
    pub at: u64,
    pub chains_done: usize,
    pub reworked: usize,
    pub rate: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewsQualityView {
    pub count: usize,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
    pub first_pass_rate: Option<f64>,
    pub open_must: usize,
    pub by_batch: Vec<ReviewByBatchView>,
    pub items: Vec<ReviewItemView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewByBatchView {
    pub batch_id: String,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewItemView {
    pub task_id: String,
    pub code: String,
    pub root: String,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
    pub verdict: String,
    pub report_path: Option<String>,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EfficiencyView {
    pub task_wait: DurationMetricView,
    pub task_work: DurationMetricView,
    pub verify: Vec<VerifyDurationView>,
    pub resources: Vec<ResourceUsageView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DurationMetricView {
    pub count: usize,
    pub p50: Option<u64>,
    pub p90: Option<u64>,
    pub series: Vec<DurationSeriesPoint>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DurationSeriesPoint {
    pub at: u64,
    pub p50: Option<u64>,
    pub count: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifyDurationView {
    pub name: String,
    pub count: usize,
    pub queue_p50: Option<u64>,
    pub queue_p90: Option<u64>,
    pub run_p50: Option<u64>,
    pub run_p90: Option<u64>,
    pub turnaround_p50: Option<u64>,
    pub turnaround_p90: Option<u64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResourceUsageView {
    pub name: String,
    pub limit: usize,
    pub utilization: f64,
    pub parallel: Option<f64>,
    pub saturation: Option<f64>,
    pub running: usize,
    pub queued: usize,
    pub series: Vec<ResourceSeriesPoint>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResourceSeriesPoint {
    pub at: u64,
    pub utilization: f64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DashboardMemberView {
    pub session_id: String,
    pub display_name: String,
    pub role: String,
    pub agent: String,
    pub profile: Option<String>,
    pub color_index: Option<u8>,
    pub load: MemberLoadView,
    pub done: usize,
    pub rework_done: usize,
    pub reworks: usize,
    pub reviews: MemberReviewSummaryView,
    pub state: MemberStateView,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberLoadView {
    pub open: usize,
    pub queued: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberReviewSummaryView {
    pub latest: Option<u8>,
    pub average: Option<f64>,
    pub series: Vec<MemberReviewPoint>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberReviewPoint {
    pub at: u64,
    pub score: u8,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberContextView {
    pub tokens: u64,
    pub window: u64,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberStateView {
    pub live_state: String,
    pub attention: Option<watchdog::Attention>,
    pub vacation: Option<MemberVacation>,
    pub sleeping_at: Option<u64>,
    pub quota: Option<quota::MemberQuota>,
    pub limits: Vec<transcript::Limit>,
    pub context: Option<MemberContextView>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DashboardUsageResponse {
    pub generated_at: u64,
    pub window: WindowView,
    pub by_agent: Vec<usage::TeamAgentUsage>,
}

// ---------------------------------------------------------------------------------------------------------------------
// 純函式計算核心
// ---------------------------------------------------------------------------------------------------------------------

/// 最近秩法（nearest-rank）百分位；輸入切片會複製並排序，空陣列回 `None`。
pub(crate) fn percentile(values: &[u64], p: f64) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    let mut sorted = values.to_vec();
    sorted.sort_unstable();
    let rank = (p * sorted.len() as f64).ceil() as usize;
    let idx = rank.saturating_sub(1).min(sorted.len() - 1);
    Some(sorted[idx])
}

fn round_rate(value: f64) -> f64 {
    (value * 10_000.0).round() / 10_000.0
}

fn ratio(num: usize, den: usize) -> Option<f64> {
    (den > 0).then(|| round_rate(num as f64 / den as f64))
}

/// 區間聯集的總長度（輸入為 `[start, end)`，先裁切至 `[clip_from, clip_to)`）。
pub(crate) fn union_length(intervals: &[(u64, u64)], clip_from: u64, clip_to: u64) -> u64 {
    if clip_from >= clip_to {
        return 0;
    }
    let mut clipped: Vec<(u64, u64)> = intervals
        .iter()
        .filter_map(|&(s, e)| {
            let cs = s.max(clip_from);
            let ce = e.min(clip_to);
            (cs < ce).then_some((cs, ce))
        })
        .collect();
    if clipped.is_empty() {
        return 0;
    }
    clipped.sort_unstable();
    let mut total = 0u64;
    let (mut cur_s, mut cur_e) = clipped[0];
    for (s, e) in clipped.into_iter().skip(1) {
        if s <= cur_e {
            cur_e = cur_e.max(e);
        } else {
            total = total.saturating_add(cur_e - cur_s);
            cur_s = s;
            cur_e = e;
        }
    }
    total.saturating_add(cur_e - cur_s)
}

fn sum_clipped_length(intervals: &[(u64, u64)], clip_from: u64, clip_to: u64) -> u64 {
    if clip_from >= clip_to {
        return 0;
    }
    intervals
        .iter()
        .filter_map(|&(s, e)| {
            let cs = s.max(clip_from);
            let ce = e.min(clip_to);
            (cs < ce).then_some(ce - cs)
        })
        .sum()
}

fn is_open_status(status: &str) -> bool {
    matches!(
        status,
        "pending" | "running" | "waiting_approval" | "blocked"
    )
}

/// `awaitingApproval` 與 `awaitingAnswer` 歸「等你」，等待統籌指示保留在進行中。
fn is_waiting_incident_kind(kind: &str) -> bool {
    matches!(kind, "awaitingApproval" | "awaitingAnswer")
}

fn in_span(ts: u64, from: u64, to: u64) -> bool {
    ts >= from && ts < to
}

struct ResolvedTask {
    row: TaskRow,
    delivered: Option<u64>,
    end: Option<u64>,
    blocked_since: Option<u64>,
    time_incomplete: bool,
    root_code: String,
    effective_requirement_id: Option<String>,
    effective_batch_id: Option<String>,
    classified: bool,
    incidents: Vec<IncidentView>,
    waiting_approval: bool,
    stuck: bool,
    stuck_since: Option<u64>,
}

/// 純函式：將資料庫列與即時成員狀態彙總為完整的面板回應。
pub(crate) fn compute_dashboard(
    input: &DashboardInput,
    window: &ResolvedWindow,
    now_ms: u64,
) -> DashboardResponse {
    let from = window.from;
    let to = window.to;
    let bounds = usage::bucket_bounds(window.zone, from, to, window.bucket);
    let bucket_index: HashMap<u64, usize> = bounds
        .iter()
        .enumerate()
        .map(|(idx, &at)| (at, idx))
        .collect();
    let bucket_end_at = |idx: usize| -> u64 { bounds.get(idx + 1).copied().unwrap_or(to).min(to) };

    // 1. 準備事件與派送嘗試的時間退回索引（送達時間僅退回 attempt.written_at / queued_at，不讀 dispatch 事件）。
    let mut first_done_event: HashMap<&str, u64> = HashMap::new();
    let mut first_cancelled_event: HashMap<&str, u64> = HashMap::new();
    let mut latest_blocked_event: HashMap<&str, u64> = HashMap::new();
    for ev in &input.events {
        match ev.kind.as_str() {
            "task_done" => {
                first_done_event
                    .entry(ev.task_id.as_str())
                    .and_modify(|ts| *ts = (*ts).min(ev.created_at))
                    .or_insert(ev.created_at);
            }
            "task_cancelled" => {
                first_cancelled_event
                    .entry(ev.task_id.as_str())
                    .and_modify(|ts| *ts = (*ts).min(ev.created_at))
                    .or_insert(ev.created_at);
            }
            "task_blocked" => {
                latest_blocked_event
                    .entry(ev.task_id.as_str())
                    .and_modify(|ts| *ts = (*ts).max(ev.created_at))
                    .or_insert(ev.created_at);
            }
            _ => {}
        }
    }

    // 最早一次派送嘗試（輸入已按 queued_at ASC, rowid ASC 排序，仍依 queued_at 取最早者）。
    let mut first_attempt: HashMap<&str, &AttemptRow> = HashMap::new();
    for att in &input.attempts {
        first_attempt
            .entry(att.task_id.as_str())
            .and_modify(|cur| {
                if att.queued_at < cur.queued_at {
                    *cur = att;
                }
            })
            .or_insert(att);
    }

    // 2. 建立批次 → 需求映射與未解除看守事故分組（保留同任務多筆事故）。
    let batch_req_map: HashMap<&str, Option<&str>> = input
        .batches
        .iter()
        .map(|b| (b.id.as_str(), b.requirement_id.as_deref()))
        .collect();

    let mut incidents_by_task: HashMap<&str, Vec<&IncidentRow>> = HashMap::new();
    for inc in &input.incidents {
        incidents_by_task
            .entry(inc.task_id.as_str())
            .or_default()
            .push(inc);
    }
    for list in incidents_by_task.values_mut() {
        list.sort_by(|a, b| (a.priority, a.since, &a.id).cmp(&(b.priority, b.since, &b.id)));
    }

    // 3. 解析返工鏈（依 code 追溯至根任務，防循環）。
    let code_to_idx: HashMap<String, usize> = input
        .tasks
        .iter()
        .enumerate()
        .map(|(idx, t)| (t.code.to_ascii_uppercase(), idx))
        .collect();

    let mut root_indices: Vec<usize> = Vec::with_capacity(input.tasks.len());
    let mut chain_members: HashMap<usize, Vec<usize>> = HashMap::new();
    for idx in 0..input.tasks.len() {
        let mut cur = idx;
        let mut visited = HashSet::new();
        visited.insert(cur);
        while let Some(parent_code) = input.tasks[cur].rework_of.as_deref() {
            let key = parent_code.trim().to_ascii_uppercase();
            let Some(&parent_idx) = code_to_idx.get(&key) else {
                break;
            };
            if !visited.insert(parent_idx) {
                break;
            }
            cur = parent_idx;
        }
        root_indices.push(cur);
        chain_members.entry(cur).or_default().push(idx);
    }

    // 4. 計算每項任務的有效需求、有效批次、已歸類、退回時間與事故狀態。
    let mut chain_classified: HashMap<usize, bool> = HashMap::new();
    for (&root_idx, members) in &chain_members {
        let is_classified = members.len() > 1
            || members.iter().any(|&i| {
                input.tasks[i].requirement_id.is_some() || input.tasks[i].batch_id.is_some()
            });
        chain_classified.insert(root_idx, is_classified);
    }

    let resolve_direct_req = |t: &TaskRow| -> Option<String> {
        if let Some(req) = &t.requirement_id {
            return Some(req.clone());
        }
        t.batch_id
            .as_deref()
            .and_then(|bid| batch_req_map.get(bid).copied().flatten())
            .map(str::to_string)
    };

    let mut resolved_tasks: Vec<ResolvedTask> = Vec::with_capacity(input.tasks.len());
    for (idx, row) in input.tasks.iter().enumerate() {
        let root_idx = root_indices[idx];
        let root_row = &input.tasks[root_idx];
        let is_rework = idx != root_idx || row.rework_of.is_some();

        let effective_batch_id = row.batch_id.clone().or_else(|| {
            if is_rework {
                root_row.batch_id.clone()
            } else {
                None
            }
        });
        let effective_requirement_id = resolve_direct_req(row).or_else(|| {
            if is_rework {
                resolve_direct_req(root_row)
            } else {
                None
            }
        });

        let delivered = row.delivered_at.or_else(|| {
            first_attempt
                .get(row.id.as_str())
                .map(|att| att.written_at.unwrap_or(att.queued_at))
        });
        let end = match row.status.as_str() {
            "done" => row
                .finished_at
                .or_else(|| first_done_event.get(row.id.as_str()).copied()),
            "cancelled" => row
                .finished_at
                .or_else(|| first_cancelled_event.get(row.id.as_str()).copied()),
            _ => None,
        };
        let blocked_since = (row.status == "blocked")
            .then(|| latest_blocked_event.get(row.id.as_str()).copied())
            .flatten();

        let ended = matches!(row.status.as_str(), "done" | "cancelled");
        let time_incomplete = if ended {
            delivered.is_none() || end.is_none()
        } else {
            false
        };

        let raw_incidents = incidents_by_task
            .get(row.id.as_str())
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let incidents: Vec<IncidentView> = raw_incidents
            .iter()
            .map(|inc| IncidentView {
                id: inc.id.clone(),
                kind: inc.kind.clone(),
                since: inc.since,
                reason: inc.reason.clone(),
            })
            .collect();
        let waiting_approval = row.status == "waiting_approval"
            || incidents.iter().any(|i| is_waiting_incident_kind(&i.kind));
        let non_waiting_since = incidents
            .iter()
            .filter(|i| !is_waiting_incident_kind(&i.kind) && i.kind != "awaitingInstruction")
            .map(|i| i.since)
            .min();
        let stuck =
            is_open_status(&row.status) && (non_waiting_since.is_some() || row.status == "blocked");
        let stuck_since = match (non_waiting_since, blocked_since) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };

        resolved_tasks.push(ResolvedTask {
            row: row.clone(),
            delivered,
            end,
            blocked_since,
            time_incomplete,
            root_code: root_row.code.clone(),
            effective_requirement_id,
            effective_batch_id,
            classified: *chain_classified.get(&root_idx).unwrap_or(&false),
            incidents,
            waiting_approval,
            stuck,
            stuck_since,
        });
    }

    let task_id_to_idx: HashMap<&str, usize> = resolved_tasks
        .iter()
        .enumerate()
        .map(|(i, t)| (t.row.id.as_str(), i))
        .collect();

    // 5. 計算每條鏈的根任務是否「已完成」（根任務本身 done 且整條鏈上所有返工都是 done 或 cancelled）
    //    以及根任務鏈上是否有卡住（用於需求／批次的 stuck 數）。
    let mut root_chain_done: HashMap<usize, bool> = HashMap::new();
    let mut root_chain_stuck: HashMap<usize, bool> = HashMap::new();
    for (&root_idx, members) in &chain_members {
        let root_done = resolved_tasks[root_idx].row.status == "done"
            && members.iter().all(|&m| {
                m == root_idx
                    || matches!(resolved_tasks[m].row.status.as_str(), "done" | "cancelled")
            });
        let chain_stuck = members.iter().any(|&m| resolved_tasks[m].stuck);
        root_chain_done.insert(root_idx, root_done);
        root_chain_stuck.insert(root_idx, chain_stuck);
    }

    // 6. 覆蓋比例（窗內任務：created_at ∈ [from, to) 或 end ∈ [from, to)）。
    let mut cov_tasks = 0usize;
    let mut cov_classified = 0usize;
    for t in &resolved_tasks {
        let in_win =
            in_span(t.row.created_at, from, to) || t.end.is_some_and(|end| in_span(end, from, to));
        if in_win {
            cov_tasks += 1;
            if t.classified {
                cov_classified += 1;
            }
        }
    }

    // 7. 進度：只計根任務，返工不進分子分母。
    let mut req_counts: HashMap<&str, TaskCounts> = HashMap::new();
    let mut batch_counts: HashMap<&str, TaskCounts> = HashMap::new();
    let mut unclassified_counts = TaskCounts::default();

    for (&root_idx, _) in &chain_members {
        let root = &resolved_tasks[root_idx];
        let is_done = *root_chain_done.get(&root_idx).unwrap_or(&false);
        let is_cancelled = root.row.status == "cancelled";
        let is_open = !is_done && !is_cancelled;
        let is_stuck = *root_chain_stuck.get(&root_idx).unwrap_or(&false);

        let add_to = |counts: &mut TaskCounts| {
            counts.total += 1;
            if is_done {
                counts.done += 1;
            } else if is_cancelled {
                counts.cancelled += 1;
            } else if is_open {
                counts.open += 1;
            }
            if is_stuck {
                counts.stuck += 1;
            }
        };

        if !root.classified {
            add_to(&mut unclassified_counts);
        } else {
            if let Some(req_id) = root.effective_requirement_id.as_deref() {
                add_to(req_counts.entry(req_id).or_default());
            }
            if let Some(batch_id) = root.effective_batch_id.as_deref() {
                add_to(batch_counts.entry(batch_id).or_default());
            }
        }
    }

    let mut visible_req_ids: HashSet<&str> = HashSet::new();
    let requirements: Vec<RequirementProgress> = input
        .requirements
        .iter()
        .filter(|r| r.status == "open" || r.finished_at.is_some_and(|fin| in_span(fin, from, to)))
        .map(|r| {
            visible_req_ids.insert(r.id.as_str());
            RequirementProgress {
                id: r.id.clone(),
                title: r.title.clone(),
                quote: r.quote.clone(),
                status: r.status.clone(),
                created_at: r.created_at,
                finished_at: r.finished_at,
                tasks: req_counts.remove(r.id.as_str()).unwrap_or_default(),
            }
        })
        .collect();

    let batches: Vec<BatchProgress> = input
        .batches
        .iter()
        .filter(|b| {
            matches!(b.status.as_str(), "running" | "integrating")
                || b.ended_at.is_some_and(|end| in_span(end, from, to))
                || b.requirement_id
                    .as_deref()
                    .is_some_and(|rid| visible_req_ids.contains(rid))
        })
        .map(|b| BatchProgress {
            id: b.id.clone(),
            requirement_id: b.requirement_id.clone(),
            title: b.title.clone(),
            status: b.status.clone(),
            merged_commit: b.merged_commit.clone(),
            started_at: b.started_at,
            ended_at: b.ended_at,
            integrating_at: b.integrating_at,
            tasks: batch_counts.remove(b.id.as_str()).unwrap_or_default(),
        })
        .collect();

    // 8. 甘特圖：
    //    - 進行中任務：created_at < to；
    //    - 已結束有 end：created_at < to && end >= from；
    //    - 已結束缺 end：改用 created_at 判斷（created_at >= from && created_at < to），不重複出現在每個窗。
    let mut gantt_candidates: Vec<&ResolvedTask> = resolved_tasks
        .iter()
        .filter(|t| {
            if is_open_status(&t.row.status) {
                t.row.created_at < to
            } else if let Some(end) = t.end {
                t.row.created_at < to && end >= from
            } else {
                in_span(t.row.created_at, from, to)
            }
        })
        .collect();
    gantt_candidates.sort_by(|a, b| {
        a.row
            .created_at
            .cmp(&b.row.created_at)
            .then_with(|| a.row.code.cmp(&b.row.code))
    });
    let gantt_truncated = gantt_candidates.len() > GANTT_MAX_ROWS;
    if gantt_truncated {
        let keep_from = gantt_candidates.len() - GANTT_MAX_ROWS;
        gantt_candidates = gantt_candidates.split_off(keep_from);
    }
    let gantt: Vec<GanttRow> = gantt_candidates
        .into_iter()
        .map(|t| GanttRow {
            task_id: t.row.id.clone(),
            code: t.row.code.clone(),
            title: t.row.title.clone(),
            assignee: t.row.assignee_session_id.clone(),
            requirement_id: t.effective_requirement_id.clone(),
            batch_id: t.effective_batch_id.clone(),
            rework_of: t.row.rework_of.clone(),
            root: t.root_code.clone(),
            status: t.row.status.clone(),
            created_at: t.row.created_at,
            delivered: t.delivered,
            end: t.end,
            time_incomplete: t.time_incomplete,
            incidents: t.incidents.clone(),
            waiting_approval: t.waiting_approval,
        })
        .collect();

    // 9. 異常與進行中清單：
    //    排序：卡住（持續時間由長到短，即 stuck_since 由小到大）→ 等你 → 其他進行中（送達時間由舊到新）。
    let mut open_tasks: Vec<&ResolvedTask> = resolved_tasks
        .iter()
        .filter(|t| is_open_status(&t.row.status))
        .collect();
    open_tasks.sort_by(|a, b| {
        let tier = |t: &ResolvedTask| -> u8 {
            if t.stuck {
                0
            } else if t.waiting_approval {
                1
            } else {
                2
            }
        };
        tier(a)
            .cmp(&tier(b))
            .then_with(|| {
                if a.stuck && b.stuck {
                    // 持續時間由長到短 → 起點時間由小到大。
                    a.stuck_since
                        .unwrap_or(u64::MAX)
                        .cmp(&b.stuck_since.unwrap_or(u64::MAX))
                } else {
                    a.delivered
                        .unwrap_or(a.row.created_at)
                        .cmp(&b.delivered.unwrap_or(b.row.created_at))
                }
            })
            .then_with(|| a.row.created_at.cmp(&b.row.created_at))
            .then_with(|| a.row.code.cmp(&b.row.code))
    });
    let open: Vec<OpenTaskView> = open_tasks
        .into_iter()
        .map(|t| OpenTaskView {
            task_id: t.row.id.clone(),
            code: t.row.code.clone(),
            title: t.row.title.clone(),
            assignee: t.row.assignee_session_id.clone(),
            requirement_id: t.effective_requirement_id.clone(),
            batch_id: t.effective_batch_id.clone(),
            status: t.row.status.clone(),
            delivered: t.delivered,
            incidents: t.incidents.clone(),
            blocked_since: t.blocked_since,
            waiting_approval: t.waiting_approval,
        })
        .collect();

    // 10. 任務完成、等待與處理時長（1.3.1）＋ 前一窗對比。
    let mut tasks_done_count = 0usize;
    let mut tasks_done_series = vec![0usize; bounds.len()];
    let mut wait_values: Vec<u64> = Vec::new();
    let mut work_values: Vec<u64> = Vec::new();
    let mut wait_by_bucket: Vec<Vec<u64>> = vec![Vec::new(); bounds.len()];
    let mut work_by_bucket: Vec<Vec<u64>> = vec![Vec::new(); bounds.len()];

    let mut prev_done_count = 0usize;
    let mut prev_work_values: Vec<u64> = Vec::new();

    for t in &resolved_tasks {
        if t.row.status != "done" {
            continue;
        }
        let Some(end) = t.end else {
            continue;
        };
        if in_span(end, from, to) {
            tasks_done_count += 1;
            let b_at = usage::bucket_start(window.zone, end, window.bucket);
            if let Some(&b_idx) = bucket_index.get(&b_at) {
                tasks_done_series[b_idx] += 1;
                if let Some(del) = t.delivered {
                    if !t.time_incomplete && del >= t.row.created_at && end >= del {
                        let wait = del - t.row.created_at;
                        let work = end - del;
                        wait_values.push(wait);
                        work_values.push(work);
                        wait_by_bucket[b_idx].push(wait);
                        work_by_bucket[b_idx].push(work);
                    }
                }
            } else if let Some(del) = t.delivered {
                if !t.time_incomplete && del >= t.row.created_at && end >= del {
                    wait_values.push(del - t.row.created_at);
                    work_values.push(end - del);
                }
            }
        } else if let Some(prev) = window.previous {
            if in_span(end, prev.from, prev.to) {
                prev_done_count += 1;
                if let Some(del) = t.delivered {
                    if !t.time_incomplete && del >= t.row.created_at && end >= del {
                        prev_work_values.push(end - del);
                    }
                }
            }
        }
    }

    let task_wait_series: Vec<DurationSeriesPoint> = bounds
        .iter()
        .enumerate()
        .map(|(i, &at)| DurationSeriesPoint {
            at,
            p50: percentile(&wait_by_bucket[i], 0.5),
            count: wait_by_bucket[i].len(),
        })
        .collect();
    let task_work_series: Vec<DurationSeriesPoint> = bounds
        .iter()
        .enumerate()
        .map(|(i, &at)| DurationSeriesPoint {
            at,
            p50: percentile(&work_by_bucket[i], 0.5),
            count: work_by_bucket[i].len(),
        })
        .collect();
    let task_work_p50 = percentile(&work_values, 0.5);
    let task_work_p90 = percentile(&work_values, 0.9);
    let prev_task_work_p50 = window
        .previous
        .and_then(|_| percentile(&prev_work_values, 0.5));

    // 11. 驗證通過率、首次通過率、偶發失敗、排隊與執行時長、資源佔用（1.2.1、1.2.4、1.3.2、1.3.3）。
    let mut verify_names: Vec<String> = Vec::new();
    for name in &input.verify_config_names {
        if !verify_names.contains(name) {
            verify_names.push(name.clone());
        }
    }
    for v in &input.verifies {
        if !verify_names.contains(&v.name) {
            verify_names.push(v.name.clone());
        }
    }

    // 依 (name, tree, definition_hash) 分組求首次結果與是否同組曾通過（判斷偶發失敗）。
    // 缺 queuedAt 的紀錄不參與「首次」與偶發重跑排序，避免以 0 排第一污染結果。
    type VerifyGroupKey<'a> = (&'a str, &'a str, &'a str);
    let mut groups: HashMap<VerifyGroupKey<'_>, Vec<&VerifyRow>> = HashMap::new();
    for v in &input.verifies {
        if v.queued_at.is_none() {
            continue;
        }
        groups
            .entry((v.name.as_str(), v.tree.as_str(), v.definition_hash.as_str()))
            .or_default()
            .push(v);
    }
    let mut first_job_ids: HashSet<&str> = HashSet::new();
    let mut group_has_passed_after: HashMap<&str, bool> = HashMap::new();
    for jobs in groups.values_mut() {
        jobs.sort_by_key(|j| j.queued_at.unwrap_or(u64::MAX));
        if let Some(first) = jobs.first() {
            first_job_ids.insert(first.id.as_str());
        }
        // 1.2.4：同一組裡，一次失敗之後在同一組又有通過，這次失敗就算「重跑後通過」。
        for (i, j) in jobs.iter().enumerate() {
            if j.status == "failed" {
                let passed_later = jobs[i + 1..].iter().any(|later| later.status == "passed");
                if passed_later {
                    group_has_passed_after.insert(j.id.as_str(), true);
                }
            }
        }
    }

    let mut verify_by_name_acc: HashMap<&str, (usize, usize, usize, usize, usize)> = HashMap::new();
    let mut verify_series_cells: Vec<BTreeMap<String, VerifyBucketCell>> =
        vec![BTreeMap::new(); bounds.len()];
    let mut headline_first_passed = 0usize;
    let mut headline_first_total = 0usize;
    let mut prev_first_passed = 0usize;
    let mut prev_first_total = 0usize;
    let mut bucket_first_passed = vec![0usize; bounds.len()];
    let mut bucket_first_total = vec![0usize; bounds.len()];

    let mut flaky_failed = 0usize;
    let mut flaky_passed_on_rerun = 0usize;
    // 窗內每個 (verifyName, test) 的總失敗次數（含偶發與非偶發，供偶發失敗表的 failed 欄使用）。
    let mut test_failed_total: HashMap<(String, String), usize> = HashMap::new();
    struct FlakyTestAcc {
        verify_name: String,
        test: String,
        passed_on_rerun: usize,
        last_at: u64,
        branch: Option<String>,
    }
    let mut flaky_tests_map: HashMap<(String, String), FlakyTestAcc> = HashMap::new();

    // 驗證排隊／執行／周轉時長（依名稱）
    let mut verify_durations: HashMap<&str, (Vec<u64>, Vec<u64>, Vec<u64>)> = HashMap::new();

    for v in &input.verifies {
        let finished_ms = v.finished.or(v.finished_at);
        let Some(fin) = finished_ms else {
            continue;
        };
        let is_first = first_job_ids.contains(v.id.as_str());

        if in_span(fin, from, to) {
            let entry = verify_by_name_acc.entry(v.name.as_str()).or_default();
            let b_idx = bucket_index
                .get(&usage::bucket_start(window.zone, fin, window.bucket))
                .copied();
            match v.status.as_str() {
                "passed" => {
                    entry.0 += 1;
                    if let Some(bi) = b_idx {
                        verify_series_cells[bi]
                            .entry(v.name.clone())
                            .or_default()
                            .passed += 1;
                    }
                    if is_first {
                        entry.3 += 1;
                        entry.4 += 1;
                        headline_first_passed += 1;
                        headline_first_total += 1;
                        if let Some(bi) = b_idx {
                            verify_series_cells[bi]
                                .entry(v.name.clone())
                                .or_default()
                                .first_passed += 1;
                            verify_series_cells[bi]
                                .entry(v.name.clone())
                                .or_default()
                                .first_total += 1;
                            bucket_first_passed[bi] += 1;
                            bucket_first_total[bi] += 1;
                        }
                    }
                }
                "failed" => {
                    entry.1 += 1;
                    flaky_failed += 1;
                    let passed_rerun = group_has_passed_after.contains_key(v.id.as_str());
                    for test_name in &v.failed_tests {
                        *test_failed_total
                            .entry((v.name.clone(), test_name.clone()))
                            .or_default() += 1;
                    }
                    if passed_rerun {
                        flaky_passed_on_rerun += 1;
                        for test_name in &v.failed_tests {
                            let key = (v.name.clone(), test_name.clone());
                            let acc = flaky_tests_map.entry(key).or_insert_with(|| FlakyTestAcc {
                                verify_name: v.name.clone(),
                                test: test_name.clone(),
                                passed_on_rerun: 0,
                                last_at: fin,
                                branch: v.branch.clone(),
                            });
                            acc.passed_on_rerun += 1;
                            if fin >= acc.last_at {
                                acc.last_at = fin;
                                acc.branch = v.branch.clone();
                            }
                        }
                    }
                    if let Some(bi) = b_idx {
                        verify_series_cells[bi]
                            .entry(v.name.clone())
                            .or_default()
                            .failed += 1;
                    }
                    if is_first {
                        entry.4 += 1;
                        headline_first_total += 1;
                        if let Some(bi) = b_idx {
                            verify_series_cells[bi]
                                .entry(v.name.clone())
                                .or_default()
                                .first_total += 1;
                            bucket_first_total[bi] += 1;
                        }
                    }
                }
                "interrupted" => {
                    entry.2 += 1;
                }
                _ => {}
            }

            // 排隊／執行／周轉：passed、failed、interrupted 皆算（1.3.2）；缺 queuedAt 者不計時長。
            if matches!(v.status.as_str(), "passed" | "failed" | "interrupted") {
                if let (Some(queued_at), Some(started)) = (v.queued_at, v.started_at) {
                    let dur_entry = verify_durations.entry(v.name.as_str()).or_default();
                    if started >= queued_at {
                        dur_entry.0.push(started - queued_at);
                    }
                    if fin >= started {
                        dur_entry.1.push(fin - started);
                    }
                    if fin >= queued_at {
                        dur_entry.2.push(fin - queued_at);
                    }
                }
            }
        } else if let Some(prev) = window.previous {
            if is_first && in_span(fin, prev.from, prev.to) {
                match v.status.as_str() {
                    "passed" => {
                        prev_first_passed += 1;
                        prev_first_total += 1;
                    }
                    "failed" => {
                        prev_first_total += 1;
                    }
                    _ => {}
                }
            }
        }
    }

    let verify_by_name: Vec<VerifyByNameView> = verify_names
        .iter()
        .map(|name| {
            let (passed, failed, interrupted, first_passed, first_total) = verify_by_name_acc
                .get(name.as_str())
                .copied()
                .unwrap_or_default();
            VerifyByNameView {
                name: name.clone(),
                passed,
                failed,
                interrupted,
                pass_rate: ratio(passed, passed + failed),
                first_passed,
                first_total,
                first_pass_rate: ratio(first_passed, first_total),
            }
        })
        .collect();

    let verify_series: Vec<VerifySeriesPoint> = bounds
        .iter()
        .zip(verify_series_cells)
        .map(|(&at, by_name)| VerifySeriesPoint { at, by_name })
        .collect();

    let mut flaky_tests: Vec<FlakyTestView> = flaky_tests_map
        .into_iter()
        .map(|(key, a)| {
            let total_failed = test_failed_total
                .get(&key)
                .copied()
                .unwrap_or(a.passed_on_rerun)
                .max(a.passed_on_rerun);
            FlakyTestView {
                verify_name: a.verify_name,
                test: a.test,
                failed: total_failed,
                passed_on_rerun: a.passed_on_rerun,
                last_at: a.last_at,
                branch: a.branch,
            }
        })
        .collect();
    flaky_tests.sort_by(|a, b| {
        b.failed
            .cmp(&a.failed)
            .then_with(|| b.passed_on_rerun.cmp(&a.passed_on_rerun))
            .then_with(|| b.last_at.cmp(&a.last_at))
            .then_with(|| a.test.cmp(&b.test))
    });

    let mut efficiency_verify: Vec<VerifyDurationView> = verify_names
        .iter()
        .filter_map(|name| {
            let (q, r, t) = verify_durations.get(name.as_str())?;
            let count = q.len().max(r.len()).max(t.len());
            (count > 0).then(|| VerifyDurationView {
                name: name.clone(),
                count,
                queue_p50: percentile(q, 0.5),
                queue_p90: percentile(q, 0.9),
                run_p50: percentile(r, 0.5),
                run_p90: percentile(r, 0.9),
                turnaround_p50: percentile(t, 0.5),
                turnaround_p90: percentile(t, 0.9),
            })
        })
        .collect();
    efficiency_verify.sort_by(|a, b| {
        let a_sum = a.queue_p50.unwrap_or(0) + a.run_p50.unwrap_or(0);
        let b_sum = b.queue_p50.unwrap_or(0) + b.run_p50.unwrap_or(0);
        b_sum.cmp(&a_sum).then_with(|| a.name.cmp(&b.name))
    });

    // 資源佔用（1.3.3）：按 resource 分組求區間聯集佔用率與各桶佔用率。
    let mut resource_map: BTreeMap<&str, (usize, usize, usize, Vec<(u64, u64)>)> = BTreeMap::new();
    for v in &input.verifies {
        let entry = resource_map
            .entry(v.resource.as_str())
            .or_insert_with(|| (1, 0, 0, Vec::new()));
        if v.limit > 0 {
            entry.0 = v.limit;
        }
        match v.status.as_str() {
            "running" => entry.1 += 1,
            "queued" => entry.2 += 1,
            _ => {}
        }
        if let Some(started) = v.started_at {
            let interval_end = v.finished.or(v.finished_at).unwrap_or(now_ms).max(started);
            if started < to && interval_end > from {
                entry.3.push((started, interval_end));
            }
        }
    }
    let window_span_ms = to.saturating_sub(from).max(1) as f64;
    let resources: Vec<ResourceUsageView> = resource_map
        .into_iter()
        .map(|(name, (limit, running, queued, intervals))| {
            let limit = limit.max(1);
            let u_len = union_length(&intervals, from, to);
            let utilization = round_rate(u_len as f64 / window_span_ms);
            let (parallel, saturation) = if limit > 1 {
                let s_len = sum_clipped_length(&intervals, from, to) as f64;
                (
                    Some(round_rate(s_len / window_span_ms)),
                    Some(round_rate(s_len / (limit as f64 * window_span_ms))),
                )
            } else {
                (None, None)
            };
            let series: Vec<ResourceSeriesPoint> = bounds
                .iter()
                .enumerate()
                .map(|(i, &b_start)| {
                    let b_from = b_start.max(from);
                    let b_to = bucket_end_at(i);
                    let b_span = b_to.saturating_sub(b_from);
                    let u = if b_span > 0 {
                        round_rate(union_length(&intervals, b_from, b_to) as f64 / b_span as f64)
                    } else {
                        0.0
                    };
                    ResourceSeriesPoint {
                        at: b_start,
                        utilization: u,
                    }
                })
                .collect();
            ResourceUsageView {
                name: name.to_string(),
                limit,
                utilization,
                parallel,
                saturation,
                running,
                queued,
                series,
            }
        })
        .collect();

    // 12. 返工率：只算已歸類鏈；平均返工輪數採與返工率完全相同的完成鏈口徑。
    let mut chains_done = 0usize;
    let mut chains_reworked = 0usize;
    let mut chains_rework_rounds = 0usize;
    let mut prev_chains_done = 0usize;
    let mut prev_chains_reworked = 0usize;
    let mut rework_bucket_done = vec![0usize; bounds.len()];
    let mut rework_bucket_reworked = vec![0usize; bounds.len()];

    for (&root_idx, members) in &chain_members {
        let root = &resolved_tasks[root_idx];
        if !root.classified || root.row.status != "done" {
            continue;
        }
        let Some(end) = root.end else {
            continue;
        };
        let rounds = members.len().saturating_sub(1);
        let has_rework = rounds > 0;
        if in_span(end, from, to) {
            chains_done += 1;
            chains_rework_rounds += rounds;
            if has_rework {
                chains_reworked += 1;
            }
            if let Some(&bi) =
                bucket_index.get(&usage::bucket_start(window.zone, end, window.bucket))
            {
                rework_bucket_done[bi] += 1;
                if has_rework {
                    rework_bucket_reworked[bi] += 1;
                }
            }
        } else if let Some(prev) = window.previous {
            if in_span(end, prev.from, prev.to) {
                prev_chains_done += 1;
                if has_rework {
                    prev_chains_reworked += 1;
                }
            }
        }
    }

    let mut rework_tasks_in_window = 0usize;
    let mut member_reworks_in_window: HashMap<&str, usize> = HashMap::new();
    for (idx, t) in resolved_tasks.iter().enumerate() {
        let root_idx = root_indices[idx];
        let is_rework = idx != root_idx || t.row.rework_of.is_some();
        if is_rework && t.classified && in_span(t.row.created_at, from, to) {
            rework_tasks_in_window += 1;
            // 返工歸在根任務負責人身上，不算在接手返工的人身上。
            if let Some(root_assignee) = resolved_tasks[root_idx].row.assignee_session_id.as_deref()
            {
                *member_reworks_in_window.entry(root_assignee).or_default() += 1;
            }
        }
    }

    let rework_series: Vec<ReworkSeriesPoint> = bounds
        .iter()
        .enumerate()
        .map(|(i, &at)| ReworkSeriesPoint {
            at,
            chains_done: rework_bucket_done[i],
            reworked: rework_bucket_reworked[i],
            rate: ratio(rework_bucket_reworked[i], rework_bucket_done[i]),
        })
        .collect();
    let rework_rate = ratio(chains_reworked, chains_done);
    let prev_rework_rate = window
        .previous
        .and_then(|_| ratio(prev_chains_reworked, prev_chains_done));

    // 13. 審查（1.2.3）：只算已歸類鏈；一次通過率取鏈上最早審查，未清除必修取鏈上最新審查（不受窗影響）。
    let mut chain_reviews: HashMap<usize, Vec<&TaskReviewRow>> = HashMap::new();
    for rev in &input.task_reviews {
        let Some(&t_idx) = task_id_to_idx.get(rev.task_id.as_str()) else {
            continue;
        };
        let root_idx = root_indices[t_idx];
        if !resolved_tasks[root_idx].classified {
            continue;
        }
        chain_reviews.entry(root_idx).or_default().push(rev);
    }
    let mut rev_first_pass = 0usize;
    let mut rev_first_total = 0usize;
    let mut rev_open_must = 0usize;
    for revs in chain_reviews.values_mut() {
        revs.sort_by_key(|r| r.created_at);
        if let Some(first) = revs.first() {
            if in_span(first.created_at, from, to) {
                rev_first_total += 1;
                if first.verdict == "pass" {
                    rev_first_pass += 1;
                }
            }
        }
        if let Some(latest) = revs.last() {
            if latest.must > 0 && latest.verdict != "pass" {
                rev_open_must += 1;
            }
        }
    }

    let mut rev_count = 0usize;
    let mut rev_must = 0u64;
    let mut rev_should = 0u64;
    let mut rev_optional = 0u64;
    let mut rev_by_batch_map: HashMap<String, (u64, u64, u64)> = HashMap::new();
    let mut rev_items: Vec<ReviewItemView> = Vec::new();
    for rev in &input.task_reviews {
        if !in_span(rev.created_at, from, to) {
            continue;
        }
        let Some(&t_idx) = task_id_to_idx.get(rev.task_id.as_str()) else {
            continue;
        };
        let task = &resolved_tasks[t_idx];
        if !task.classified {
            continue;
        }
        rev_count += 1;
        rev_must += rev.must;
        rev_should += rev.should;
        rev_optional += rev.optional;
        if let Some(batch_id) = &task.effective_batch_id {
            let entry = rev_by_batch_map.entry(batch_id.clone()).or_default();
            entry.0 += rev.must;
            entry.1 += rev.should;
            entry.2 += rev.optional;
        }
        rev_items.push(ReviewItemView {
            task_id: rev.task_id.clone(),
            code: task.row.code.clone(),
            root: task.root_code.clone(),
            must: rev.must,
            should: rev.should,
            optional: rev.optional,
            verdict: rev.verdict.clone(),
            report_path: rev.report_path.clone(),
            created_at: rev.created_at,
        });
    }
    rev_items.sort_by(|a, b| {
        b.created_at
            .cmp(&a.created_at)
            .then_with(|| a.code.cmp(&b.code))
    });
    let mut rev_by_batch: Vec<ReviewByBatchView> = rev_by_batch_map
        .into_iter()
        .map(|(batch_id, (must, should, optional))| ReviewByBatchView {
            batch_id,
            must,
            should,
            optional,
        })
        .collect();
    rev_by_batch.sort_by(|a, b| {
        b.must
            .cmp(&a.must)
            .then_with(|| b.should.cmp(&a.should))
            .then_with(|| a.batch_id.cmp(&b.batch_id))
    });

    // 14. 成員：負載、窗內完成數與返工完成數、根任務返工數、評分序列與窗內平均、即時狀態。
    let mut member_open_count: HashMap<&str, usize> = HashMap::new();
    let mut member_done_count: HashMap<&str, (usize, usize)> = HashMap::new();
    for (idx, t) in resolved_tasks.iter().enumerate() {
        let Some(assignee) = t.row.assignee_session_id.as_deref() else {
            continue;
        };
        if is_open_status(&t.row.status) {
            *member_open_count.entry(assignee).or_default() += 1;
        }
        if t.row.status == "done" && t.end.is_some_and(|e| in_span(e, from, to)) {
            let entry = member_done_count.entry(assignee).or_default();
            entry.0 += 1;
            let is_rework = idx != root_indices[idx] || t.row.rework_of.is_some();
            if is_rework {
                entry.1 += 1;
            }
        }
    }

    let mut member_reviews_map: HashMap<&str, Vec<&MemberReviewRow>> = HashMap::new();
    for r in &input.member_reviews {
        member_reviews_map
            .entry(r.member_session_id.as_str())
            .or_default()
            .push(r);
    }
    for list in member_reviews_map.values_mut() {
        list.sort_by_key(|r| r.created_at);
    }

    let members: Vec<DashboardMemberView> = input
        .members
        .iter()
        .map(|m| {
            let open_n = member_open_count
                .get(m.session_id.as_str())
                .copied()
                .unwrap_or(0);
            let (done_n, rework_done_n) = member_done_count
                .get(m.session_id.as_str())
                .copied()
                .unwrap_or((0, 0));
            let reworks_n = member_reworks_in_window
                .get(m.session_id.as_str())
                .copied()
                .unwrap_or(0);
            let rev_list = member_reviews_map
                .get(m.session_id.as_str())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let latest = rev_list.last().map(|r| r.score);
            let in_win_scores: Vec<u64> = rev_list
                .iter()
                .filter(|r| in_span(r.created_at, from, to))
                .map(|r| u64::from(r.score))
                .collect();
            let average = (!in_win_scores.is_empty()).then(|| {
                let sum: u64 = in_win_scores.iter().sum();
                ((sum as f64 / in_win_scores.len() as f64) * 100.0).round() / 100.0
            });
            let series = rev_list
                .iter()
                .map(|r| MemberReviewPoint {
                    at: r.created_at,
                    score: r.score,
                })
                .collect();
            DashboardMemberView {
                session_id: m.session_id.clone(),
                display_name: m.display_name.clone(),
                role: m.role.clone(),
                agent: m.agent.clone(),
                profile: m.profile.clone(),
                color_index: m.color_index,
                load: MemberLoadView {
                    open: open_n,
                    queued: m.queued,
                },
                done: done_n,
                rework_done: rework_done_n,
                reworks: reworks_n,
                reviews: MemberReviewSummaryView {
                    latest,
                    average,
                    series,
                },
                state: m.state.clone(),
            }
        })
        .collect();

    let verify_first_pass_series: Vec<Option<f64>> = bounds
        .iter()
        .enumerate()
        .map(|(i, _)| ratio(bucket_first_passed[i], bucket_first_total[i]))
        .collect();
    let rework_rate_series: Vec<Option<f64>> = rework_series.iter().map(|p| p.rate).collect();
    let task_work_headline_series: Vec<Option<u64>> =
        task_work_series.iter().map(|p| p.p50).collect();

    DashboardResponse {
        generated_at: now_ms,
        as_of_seq: input.as_of_seq,
        revision: input.revision,
        stale: false,
        window: window.view(),
        previous: window.previous,
        coverage: CoverageView {
            tasks: cov_tasks,
            classified: cov_classified,
        },
        headline: HeadlineView {
            tasks_done: CountHeadline {
                value: tasks_done_count,
                previous: window.previous.map(|_| prev_done_count),
                series: tasks_done_series,
            },
            verify_first_pass_rate: RateHeadline {
                value: ratio(headline_first_passed, headline_first_total),
                previous: window
                    .previous
                    .and_then(|_| ratio(prev_first_passed, prev_first_total)),
                series: verify_first_pass_series,
            },
            rework_rate: RateHeadline {
                value: rework_rate,
                previous: prev_rework_rate,
                series: rework_rate_series,
            },
            task_work_p50: DurationHeadline {
                value: task_work_p50,
                p90: task_work_p90,
                previous: prev_task_work_p50,
                series: task_work_headline_series,
            },
        },
        progress: ProgressView {
            requirements,
            batches,
            unclassified: unclassified_counts,
            gantt,
            gantt_truncated,
            open,
        },
        quality: QualityView {
            verify: VerifyQualityView {
                names: verify_names,
                by_name: verify_by_name,
                series: verify_series,
            },
            flaky: FlakyView {
                failed: flaky_failed,
                passed_on_rerun: flaky_passed_on_rerun,
                tests: flaky_tests,
            },
            rework: ReworkQualityView {
                chains_done,
                reworked: chains_reworked,
                rework_tasks: rework_tasks_in_window,
                rate: rework_rate,
                avg_rounds: ratio(chains_rework_rounds, chains_done),
                series: rework_series,
            },
            reviews: ReviewsQualityView {
                count: rev_count,
                must: rev_must,
                should: rev_should,
                optional: rev_optional,
                first_pass_rate: ratio(rev_first_pass, rev_first_total),
                open_must: rev_open_must,
                by_batch: rev_by_batch,
                items: rev_items,
            },
        },
        efficiency: EfficiencyView {
            task_wait: DurationMetricView {
                count: wait_values.len(),
                p50: percentile(&wait_values, 0.5),
                p90: percentile(&wait_values, 0.9),
                series: task_wait_series,
            },
            task_work: DurationMetricView {
                count: work_values.len(),
                p50: task_work_p50,
                p90: task_work_p90,
                series: task_work_series,
            },
            verify: efficiency_verify,
            resources,
        },
        members,
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// 資料庫唯讀載入與版本指紋
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CacheVersion {
    pub as_of_seq: i64,
    pub revision: u64,
    pub verify_count: i64,
    pub verify_max_finished: i64,
}

fn read_cache_version(conn: &Connection, team_id: &str) -> Result<CacheVersion> {
    let revision = revision();
    let as_of_seq: i64 = conn.query_row(
        "SELECT COALESCE(MAX(seq), 0) FROM team_events WHERE team_id = ?1",
        [team_id],
        |r| r.get(0),
    )?;
    let (verify_count, verify_max_finished): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(MAX(finished), 0) FROM team_verify WHERE team = ?1",
        [team_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(CacheVersion {
        as_of_seq,
        revision,
        verify_count,
        verify_max_finished,
    })
}

fn read_earliest_timestamp(conn: &Connection, team_id: &str) -> Result<Option<u64>> {
    let task_min: Option<i64> = conn.query_row(
        "SELECT MIN(created_at) FROM team_tasks WHERE team_id = ?1",
        [team_id],
        |r| r.get(0),
    )?;
    let verify_min: Option<i64> = conn.query_row(
        "SELECT MIN(finished) FROM team_verify WHERE team = ?1 AND finished IS NOT NULL",
        [team_id],
        |r| r.get(0),
    )?;
    let event_min: Option<i64> = conn.query_row(
        "SELECT MIN(created_at) FROM team_events WHERE team_id = ?1",
        [team_id],
        |r| r.get(0),
    )?;
    Ok([task_min, verify_min, event_min]
        .into_iter()
        .flatten()
        .filter(|&v| v > 0)
        .map(|v| v as u64)
        .min())
}

fn read_task_reviews_all(conn: &Connection, team_id: &str) -> Result<Vec<TaskReviewRow>> {
    let mut stmt = conn.prepare(
        "SELECT task_id, must_count, should_count, optional_count, verdict, report_path, created_at
         FROM team_task_reviews
         WHERE team_id = ?1
         ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TaskReviewRow {
                task_id: row.get(0)?,
                must: row.get::<_, i64>(1)?.max(0) as u64,
                should: row.get::<_, i64>(2)?.max(0) as u64,
                optional: row.get::<_, i64>(3)?.max(0) as u64,
                verdict: row.get(4)?,
                report_path: row.get(5)?,
                created_at: row.get::<_, i64>(6)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn parse_verify_limit(raw: Option<Value>) -> usize {
    match raw {
        Some(Value::Number(n)) => n.as_u64().unwrap_or(1).max(1) as usize,
        Some(Value::String(s)) => s
            .trim()
            .parse::<usize>()
            .ok()
            .filter(|&v| v > 0)
            .unwrap_or(1),
        _ => 1,
    }
}

fn parse_failed_tests_json(raw: Option<String>) -> Vec<String> {
    let Some(text) = raw else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<String>>(&text).unwrap_or_default()
}

fn kind_priority_of(kind: &str) -> u8 {
    match kind {
        "roundLimit" => 0,
        "awaitingApproval" => 1,
        "exited" => 2,
        "disconnected" => 3,
        "sleeping" => 4,
        "noConclusion" => 5,
        "notStarted" => 6,
        "sendFailed" => 7,
        "awaitingAnswer" => 8,
        "noProgress" => 9,
        "awaitingInstruction" => 10,
        _ => 11,
    }
}

pub(super) fn read_open_incidents(conn: &Connection, team_id: &str) -> Result<Vec<IncidentRow>> {
    // 僅納入目前未結束任務、當前負責人與最新一次派送嘗試的未解除事故（同一任務可有多件）；
    // 同時相容早期無派送紀錄或無負責人的測試列（比 `watchdog::active` 略寬），
    // 損壞 JSON 列由 `json_valid(i.data) = 1` 直接略過。
    let mut stmt = conn.prepare(SQL_OPEN_INCIDENTS)?;
    let rows = stmt.query_map([team_id], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, i64>(3)?.max(0) as u64,
            row.get::<_, String>(4)?,
        ))
    })?;
    let mut out = Vec::new();
    for item in rows {
        let (id, task_id, kind, since, data_raw) = item?;
        let Ok(data) = serde_json::from_str::<Value>(&data_raw) else {
            continue;
        };
        let reason = data["reason"]
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| kind.clone());
        let priority = kind_priority_of(&kind);
        out.push(IncidentRow {
            id,
            task_id,
            kind,
            priority,
            since,
            reason,
        });
    }
    Ok(out)
}

pub(crate) fn load_dashboard_input_from_conn(
    conn: &Connection,
    team_id: &str,
    version: CacheVersion,
    verify_config_names: Vec<String>,
) -> Result<DashboardInput> {
    let requirements = dashboard::read_requirements(conn, team_id)?;
    let batches = dashboard::read_batches(conn, team_id)?;

    let tasks: Vec<TaskRow> = {
        let mut stmt = conn.prepare(SQL_TASKS_FOR_DASHBOARD)?;
        let rows = stmt
            .query_map([team_id], |row| {
                Ok(TaskRow {
                    id: row.get(0)?,
                    code: row.get(1)?,
                    assignee_session_id: row.get(2)?,
                    title: row.get(3)?,
                    status: row.get(4)?,
                    created_at: row.get::<_, i64>(5)?.max(0) as u64,
                    delivered_at: row.get::<_, Option<i64>>(6)?.map(|v| v.max(0) as u64),
                    finished_at: row.get::<_, Option<i64>>(7)?.map(|v| v.max(0) as u64),
                    requirement_id: row.get(8)?,
                    batch_id: row.get(9)?,
                    rework_of: row.get(10)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    let attempts: Vec<AttemptRow> = {
        let mut stmt = conn.prepare(
            "SELECT task_id, queued_at, written_at
             FROM team_task_attempts
             WHERE team_id = ?1
             ORDER BY queued_at ASC, rowid ASC",
        )?;
        let rows = stmt
            .query_map([team_id], |row| {
                Ok(AttemptRow {
                    task_id: row.get(0)?,
                    queued_at: row.get::<_, i64>(1)?.max(0) as u64,
                    written_at: row.get::<_, Option<i64>>(2)?.map(|v| v.max(0) as u64),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    let events: Vec<EventTimeRow> = {
        let mut stmt = conn.prepare(SQL_EVENT_TIMES)?;
        let rows = stmt
            .query_map([team_id], |row| {
                Ok(EventTimeRow {
                    task_id: row.get(0)?,
                    kind: row.get(1)?,
                    created_at: row.get::<_, i64>(2)?.max(0) as u64,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    let verifies: Vec<VerifyRow> = {
        let mut stmt = conn.prepare(SQL_VERIFY_FOR_DASHBOARD)?;
        let rows = stmt
            .query_map([team_id], |row| {
                let limit_val: Option<rusqlite::types::Value> = row.get(7)?;
                let limit_json = limit_val.map(|v| match v {
                    rusqlite::types::Value::Integer(n) => Value::from(n),
                    rusqlite::types::Value::Real(f) => Value::from(f as u64),
                    rusqlite::types::Value::Text(s) => Value::from(s),
                    _ => Value::Null,
                });
                Ok(VerifyRow {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    tree: row.get(2)?,
                    resource: row.get(3)?,
                    status: row.get(4)?,
                    finished: row.get::<_, Option<i64>>(5)?.map(|v| v.max(0) as u64),
                    definition_hash: row.get::<_, Option<String>>(6)?.unwrap_or_default(),
                    limit: parse_verify_limit(limit_json),
                    queued_at: row
                        .get::<_, Option<i64>>(8)?
                        .filter(|&v| v > 0)
                        .map(|v| v as u64),
                    started_at: row.get::<_, Option<i64>>(9)?.map(|v| v.max(0) as u64),
                    finished_at: row.get::<_, Option<i64>>(10)?.map(|v| v.max(0) as u64),
                    branch: row.get(11)?,
                    failed_tests: parse_failed_tests_json(row.get(12)?),
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    let incidents = read_open_incidents(conn, team_id)?;
    let task_reviews = read_task_reviews_all(conn, team_id)?;

    let member_reviews: Vec<MemberReviewRow> = {
        let mut stmt = conn.prepare(
            "SELECT member_session_id, score, created_at
             FROM team_reviews
             WHERE team_id = ?1 AND COALESCE(target_role,'member')='member'
             ORDER BY created_at ASC, rowid ASC",
        )?;
        let rows = stmt
            .query_map([team_id], |row| {
                Ok(MemberReviewRow {
                    member_session_id: row.get(0)?,
                    score: row.get::<_, i64>(1)?.clamp(0, 100) as u8,
                    created_at: row.get::<_, i64>(2)?.max(0) as u64,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    Ok(DashboardInput {
        as_of_seq: version.as_of_seq,
        revision: version.revision,
        verify_config_names,
        requirements,
        batches,
        tasks,
        attempts,
        events,
        verifies,
        incidents,
        task_reviews,
        member_reviews,
        members: Vec::new(),
    })
}

/// 輕量讀取任務狀態以供 `turn_task` 與 `watchdog::member_attention` 使用，不選取 `prompt`。
pub(crate) fn read_live_tasks_no_prompt(conn: &Connection, team_id: &str) -> Result<Vec<TeamTask>> {
    let mut stmt = conn.prepare(SQL_LIVE_TASKS_NO_PROMPT)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TeamTask {
                id: row.get(0)?,
                team_id: team_id.to_string(),
                code: String::new(),
                assignee_session_id: row.get(1)?,
                title: String::new(),
                prompt: None,
                status: row.get(2)?,
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: row.get::<_, i64>(3)?.max(0) as u64,
                updated_at: 0,
                delivered_at: row.get::<_, Option<i64>>(4)?.map(|v| v.max(0) as u64),
                finished_at: None,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 僅讀取面板所需的成員即時狀態：直接查 `team_members`、統籌狀態、看守活動事故與不含 `prompt` 的任務狀態，
/// 並結合記憶體中的會話即時狀態，不經由 `TaskSnapshot::load`／`summary_from_tasks` 讀取任何任務 `prompt`。
pub(super) fn live_member_inputs(state: &AppState, team: &TeamRecord) -> Result<Vec<MemberInput>> {
    let (members, leadership, light_tasks, attention) = {
        let db = state.store.0.lock().unwrap();
        let members = read_members(&db, &team.id)?;
        let leadership = leadership::effective_leader(&db, &team.id)?;
        let light_tasks = read_live_tasks_no_prompt(&db, &team.id)?;
        // 看守事故若存在損壞 JSON 或讀取異常，先記警告日誌再退回空值，不拖垮整個面板。
        let attention = match watchdog::active(&db, &team.id) {
            Ok(active) => active,
            Err(err) => {
                crate::log_warn!(
                    "团队面板读取看守事故失败（team={}），已退回空值：{err:#}",
                    team.id
                );
                HashMap::new()
            }
        };
        (members, leadership, light_tasks, attention)
    };
    let live_map = state.sessions.live.lock().unwrap().clone();
    let exhausted = state.quota.exhausted(now());
    let parked_counts = parked_pending_counts(&state.store, &team.id);

    let mut out = Vec::with_capacity(members.len());
    for member in members {
        let effective = leadership.is_effective(&member.session_id);
        let deputy = member.role == "acting_leader";
        let archived_seat = deputy && !leadership.is_current_deputy(&member.session_id);
        if archived_seat {
            continue;
        }
        let pending = is_pending_session(&member.session_id);
        let vacation = member.vacation();
        let on_vacation = vacation.is_some();
        let runtime = if pending {
            None
        } else {
            live_map.get(&member.session_id)
        };
        let stored: Option<SessionInfo> = if pending {
            None
        } else {
            state.store.session(&member.session_id).ok()
        };
        let (agent, status, context_window) = match (runtime, stored) {
            (Some(rt), _) => {
                let info = rt.info.lock().unwrap();
                (info.agent.clone(), info.status.clone(), info.context_window)
            }
            (None, Some(info)) => (info.agent, info.status, info.context_window),
            (None, None) if pending => (member.agent.clone(), "standby".to_string(), None),
            (None, None) => (member.agent.clone(), "ended".to_string(), None),
        };
        let (cli_state, pending_approvals, live_queue) = match runtime {
            Some(rt) => {
                let cli = rt
                    .cli
                    .lock()
                    .unwrap()
                    .map(|(s, _)| s)
                    .unwrap_or(CliState::Unknown);
                let (approvals, queue_len) = member_pending_counts(rt);
                (cli, approvals, queue_len)
            }
            None => (CliState::Unknown, 0, 0),
        };
        let queued = live_queue + parked_counts.get(&member.session_id).copied().unwrap_or(0);
        let assigned_task = turn_task(&state.store, &light_tasks, &member.session_id);
        let quota = quota::MemberQuota::of(&exhausted, &agent);
        let live_state = member_live_state(
            cli_state,
            pending_approvals,
            on_vacation,
            quota.is_some(),
            pending,
            assigned_task.map(|t| t.status.as_str()),
            &status,
            member.sleeping_at.is_some(),
        )
        .to_string();

        let cli_status = member_cli_status(&member.session_id);
        let limits = cli_status
            .as_ref()
            .and_then(|s| s.limits.clone())
            .unwrap_or_default();
        let context = cli_status.as_ref().and_then(|s| {
            Some(MemberContextView {
                tokens: s.context_tokens?,
                window: context_window.or(s.context_window)?,
            })
        });
        let color_index = (!leadership::is_leadership_seat(&member.role) && !effective)
            .then_some(member.color_index)
            .flatten();
        let role = member_effective_role(&member.role, effective);
        let member_att = watchdog::member_attention(&attention, &light_tasks, &member.session_id);
        let turn_task_id = assigned_task.map(|task| task.id.clone());
        out.push(MemberInput {
            session_id: member.session_id,
            display_name: member.display_name,
            role,
            agent,
            profile: member.profile,
            color_index,
            queued,
            state: MemberStateView {
                live_state,
                attention: member_att,
                vacation,
                sleeping_at: member.sleeping_at,
                quota,
                limits,
                context,
            },
            turn_task_id,
        });
    }
    Ok(out)
}

/// 命中快取時只更新 `generatedAt` 與即時 `members[].state`／`load.queued`，不重算整個面板。
fn refresh_live_member_states(
    response: &mut DashboardResponse,
    live: &[MemberInput],
    now_ms: u64,
    stale: bool,
) {
    response.generated_at = now_ms;
    response.stale = stale;
    let map: HashMap<&str, &MemberInput> =
        live.iter().map(|m| (m.session_id.as_str(), m)).collect();
    for item in &mut response.members {
        if let Some(fresh) = map.get(item.session_id.as_str()) {
            item.state = fresh.state.clone();
            item.load.queued = fresh.queued;
        }
    }
}

/// 收集團隊全部相關會話（現任成員＋統籌＋歷史事件／嘗試／統籌任期出現過的舊會話）綁定過的 CLI 對話。
fn collect_team_usage_targets(
    state: &AppState,
    team_id: &str,
) -> Result<Vec<(&'static str, String)>> {
    let session_ids: HashSet<String> = {
        let conn = state.store.0.lock().unwrap();
        let mut ids = HashSet::new();
        for sql in [
            "SELECT session_id FROM team_members WHERE team_id = ?1",
            "SELECT DISTINCT session_id FROM team_events WHERE team_id = ?1 AND session_id IS NOT NULL",
            "SELECT DISTINCT session_id FROM team_task_attempts WHERE team_id = ?1 AND session_id IS NOT NULL",
            "SELECT DISTINCT primary_session_id FROM team_leader_terms WHERE team_id = ?1 AND primary_session_id IS NOT NULL",
            "SELECT DISTINCT deputy_session_id FROM team_leader_terms WHERE team_id = ?1 AND deputy_session_id IS NOT NULL",
        ] {
            let mut stmt = conn.prepare(sql)?;
            let rows = stmt.query_map([team_id], |row| row.get::<_, String>(0))?;
            for item in rows {
                let sid = item?;
                if !sid.is_empty() && !is_pending_session(&sid) {
                    ids.insert(sid);
                }
            }
        }
        ids
    };

    let native = &state.sessions.native;
    let mut wanted: Vec<(&'static str, String)> = Vec::new();
    let mut seen: HashSet<(&'static str, String)> = HashSet::new();
    for sid in session_ids {
        let Ok(Some((agent, conv_ids))) = state.sessions.usage_targets(&sid) else {
            continue;
        };
        let Some(harness_id) = native.harness(&agent).map(|h| h.id()) else {
            continue;
        };
        for cid in conv_ids {
            if seen.insert((harness_id, cid.clone())) {
                wanted.push((harness_id, cid));
            }
        }
    }
    Ok(wanted)
}

// ---------------------------------------------------------------------------------------------------------------------
// Single-Flight 快取（2.2 與 2.3 節）
// ---------------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct CacheKey {
    pub team_id: String,
    pub range_key: String,
    pub tz_minutes: i32,
}

impl CacheKey {
    fn from_window(team_id: &str, query: &DashboardQuery, window: &ResolvedWindow) -> Self {
        let range_key = if query.from.is_some() && query.to.is_some() {
            format!("custom:{}:{}", window.from / 60_000, window.to / 60_000)
        } else {
            window.range.clone()
        };
        Self {
            team_id: team_id.to_string(),
            range_key,
            tz_minutes: window.tz_minutes,
        }
    }
}

pub(crate) struct CacheEntry<V, T> {
    version: V,
    computed_at: Instant,
    last_used: Instant,
    value: T,
}

type InFlightSlot<T> = Arc<(
    Mutex<Option<std::result::Result<(T, bool), String>>>,
    Condvar,
)>;

/// 領頭執行緒的 Drop 守衛：不論正常返回或 panic unwind，皆保證移除 `in_flight` 並喚醒所有等待者，
/// 避免同一快取鍵永久卡死。
struct InFlightGuard<'a, T: Clone> {
    in_flight: &'a Mutex<HashMap<CacheKey, InFlightSlot<T>>>,
    key: CacheKey,
    slot: InFlightSlot<T>,
    completed: bool,
}

impl<'a, T: Clone> InFlightGuard<'a, T> {
    fn finish(mut self, outcome: std::result::Result<(T, bool), String>) {
        self.publish(outcome);
        self.completed = true;
    }

    fn publish(&self, outcome: std::result::Result<(T, bool), String>) {
        {
            let mut map = self
                .in_flight
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            map.remove(&self.key);
        }
        let (lock, cv) = &*self.slot;
        let mut guard = lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        *guard = Some(outcome);
        cv.notify_all();
    }
}

impl<T: Clone> Drop for InFlightGuard<'_, T> {
    fn drop(&mut self) {
        if !self.completed {
            self.publish(Err("统计中断，请重试".into()));
        }
    }
}

/// 泛型單飛快取（主面板與用量共用，合併消除重複並保證領頭 panic 不卡死）。
pub(crate) struct SingleFlightCache<V, T> {
    entries: Mutex<HashMap<CacheKey, CacheEntry<V, T>>>,
    in_flight: Mutex<HashMap<CacheKey, InFlightSlot<T>>>,
}

impl<V, T: Clone> SingleFlightCache<V, T> {
    pub(crate) fn new() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            in_flight: Mutex::new(HashMap::new()),
        }
    }

    fn prune_locked(entries: &mut HashMap<CacheKey, CacheEntry<V, T>>, now_inst: Instant) {
        entries.retain(|_, v| now_inst.duration_since(v.last_used) <= CACHE_IDLE_TTL);
        while entries.len() >= CACHE_MAX_ENTRIES {
            let oldest_key = entries
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone());
            let Some(k) = oldest_key else {
                break;
            };
            entries.remove(&k);
        }
    }

    fn lookup(
        &self,
        key: &CacheKey,
        now_inst: Instant,
        check_hit: &impl Fn(&CacheEntry<V, T>) -> Option<bool>,
    ) -> Option<(T, bool)> {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        entries.retain(|_, v| now_inst.duration_since(v.last_used) <= CACHE_IDLE_TTL);
        if let Some(hit) = entries.get_mut(key) {
            if let Some(stale) = check_hit(hit) {
                hit.last_used = now_inst;
                return Some((hit.value.clone(), stale));
            }
        }
        None
    }

    /// 取得或單飛計算快取項目。`check_hit` 回傳 `Some(stale)` 表示命中快取，`None` 表示需重算。
    pub(crate) fn get_or_compute(
        &self,
        key: CacheKey,
        version: V,
        now_inst: Instant,
        check_hit: impl Fn(&CacheEntry<V, T>) -> Option<bool>,
        compute: impl FnOnce() -> Result<T>,
    ) -> Result<(T, bool)> {
        if let Some(hit) = self.lookup(&key, now_inst, &check_hit) {
            return Ok(hit);
        }

        // Single-flight：同一鍵若已有其他執行緒在算，直接等待它的結果。
        let (slot, is_leader) = {
            let mut map = self
                .in_flight
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if let Some(existing) = map.get(&key) {
                (Arc::clone(existing), false)
            } else {
                let created: InFlightSlot<T> = Arc::new((Mutex::new(None), Condvar::new()));
                map.insert(key.clone(), Arc::clone(&created));
                (created, true)
            }
        };

        if !is_leader {
            let (lock, cv) = &*slot;
            let mut guard = lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            while guard.is_none() {
                guard = cv
                    .wait(guard)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
            return match guard.as_ref().unwrap() {
                Ok((val, stale)) => Ok((val.clone(), *stale)),
                Err(msg) => bail!("{msg}"),
            };
        }

        let inflight_guard = InFlightGuard {
            in_flight: &self.in_flight,
            key: key.clone(),
            slot,
            completed: false,
        };

        // 成為領頭後再查一次快取，避免在第一次查快取與登記 in_flight 之間另一領頭剛寫入快取時重複計算。
        if let Some(hit) = self.lookup(&key, now_inst, &check_hit) {
            inflight_guard.finish(Ok(hit.clone()));
            return Ok(hit);
        }

        let computed = compute();
        if let Ok(val) = &computed {
            let mut entries = self
                .entries
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            Self::prune_locked(&mut entries, now_inst);
            entries.insert(
                key,
                CacheEntry {
                    version,
                    computed_at: now_inst,
                    last_used: now_inst,
                    value: val.clone(),
                },
            );
        }

        let shared_outcome = computed
            .as_ref()
            .map(|v| (v.clone(), false))
            .map_err(|e| format!("{e:#}"));
        inflight_guard.finish(shared_outcome);
        computed.map(|v| (v, false))
    }
}

pub(crate) type SingleFlightDashboardCache = SingleFlightCache<CacheVersion, DashboardResponse>;

impl SingleFlightDashboardCache {
    /// 主面板快取查詢策略：同版本 60 秒內直接命中，版本變動但未滿 10 秒回舊結果並標 `stale: true`。
    pub(crate) fn get_or_compute_dashboard(
        &self,
        key: CacheKey,
        version: CacheVersion,
        now_inst: Instant,
        compute: impl FnOnce() -> Result<DashboardResponse>,
    ) -> Result<(DashboardResponse, bool)> {
        self.get_or_compute(
            key,
            version,
            now_inst,
            |entry| {
                let age = now_inst.duration_since(entry.computed_at);
                if entry.version == version && age < DASHBOARD_FRESH_TTL {
                    Some(false)
                } else if entry.version != version && age < DASHBOARD_MIN_RECOMPUTE_INTERVAL {
                    Some(true)
                } else {
                    None
                }
            },
            compute,
        )
    }
}

type SingleFlightUsageCache = SingleFlightCache<(), DashboardUsageResponse>;

impl SingleFlightUsageCache {
    /// 用量快取查詢策略：未強制刷新時 5 分鐘內直接命中。
    fn get_or_compute_usage(
        &self,
        key: CacheKey,
        force_refresh: bool,
        now_inst: Instant,
        compute: impl FnOnce() -> Result<DashboardUsageResponse>,
    ) -> Result<DashboardUsageResponse> {
        self.get_or_compute(
            key,
            (),
            now_inst,
            |entry| {
                (!force_refresh && now_inst.duration_since(entry.computed_at) < USAGE_FRESH_TTL)
                    .then_some(false)
            },
            compute,
        )
        .map(|(resp, _)| resp)
    }
}

static DASHBOARD_CACHE: LazyLock<SingleFlightDashboardCache> =
    LazyLock::new(SingleFlightDashboardCache::new);
static DASHBOARD_USAGE_CACHE: LazyLock<SingleFlightUsageCache> =
    LazyLock::new(SingleFlightUsageCache::new);

// ---------------------------------------------------------------------------------------------------------------------
// Axum 路由處理器
// ---------------------------------------------------------------------------------------------------------------------

/// `GET /api/v1/teams/{id}/dashboard`
pub(super) async fn dashboard(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: std::result::Result<Query<DashboardQuery>, QueryRejection>,
) -> ApiResult<Json<DashboardResponse>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    tokio::task::spawn_blocking(move || build_dashboard_response(&state, &id, &query))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
}

fn build_dashboard_response(
    state: &AppState,
    team_id: &str,
    query: &DashboardQuery,
) -> ApiResult<DashboardResponse> {
    let team = load_team(&state.store, team_id)
        .map_err(ApiError::bad)?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    let now_ms = now();
    let (version, earliest) = {
        let conn = state.store.0.lock().unwrap();
        let ver = read_cache_version(&conn, &team.id).map_err(ApiError::bad)?;
        let earliest = if query.range.as_deref() == Some("all")
            && query.from.is_none()
            && query.to.is_none()
        {
            read_earliest_timestamp(&conn, &team.id).map_err(ApiError::bad)?
        } else {
            None
        };
        (ver, earliest)
    };
    let window = resolve_window(query, now_ms, earliest).map_err(WindowError::into_api_error)?;
    let key = CacheKey::from_window(&team.id, query, &window);
    let live_members = live_member_inputs(state, &team).map_err(ApiError::bad)?;
    let now_inst = Instant::now();

    let (mut response, stale) = DASHBOARD_CACHE
        .get_or_compute_dashboard(key, version, now_inst, || {
            let verify_names = find_project(&state.store, &team.project_id)
                .ok()
                .map(|p| verify::configured_names(FsPath::new(&p.path)))
                .unwrap_or_default();
            let mut input = {
                let conn = state.store.0.lock().unwrap();
                load_dashboard_input_from_conn(&conn, &team.id, version, verify_names)?
            };
            input.members = live_members.clone();
            Ok(compute_dashboard(&input, &window, now_ms))
        })
        .map_err(ApiError::bad)?;

    refresh_live_member_states(&mut response, &live_members, now_ms, stale);
    Ok(response)
}

/// `GET /api/v1/teams/{id}/dashboard/usage`
pub(super) async fn dashboard_usage(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: std::result::Result<Query<DashboardQuery>, QueryRejection>,
) -> ApiResult<Json<DashboardUsageResponse>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    tokio::task::spawn_blocking(move || build_dashboard_usage_response(&state, &id, &query))
        .await
        .map_err(ApiError::bad)?
        .map(Json)
}

fn build_dashboard_usage_response(
    state: &AppState,
    team_id: &str,
    query: &DashboardQuery,
) -> ApiResult<DashboardUsageResponse> {
    let team = load_team(&state.store, team_id)
        .map_err(ApiError::bad)?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    let now_ms = now();
    let earliest =
        if query.range.as_deref() == Some("all") && query.from.is_none() && query.to.is_none() {
            let conn = state.store.0.lock().unwrap();
            read_earliest_timestamp(&conn, &team.id).map_err(ApiError::bad)?
        } else {
            None
        };
    let window = resolve_window(query, now_ms, earliest).map_err(WindowError::into_api_error)?;
    let key = CacheKey::from_window(&team.id, query, &window);
    let force_refresh = query
        .refresh
        .as_deref()
        .is_some_and(|v| matches!(v, "1" | "true" | "yes"));
    let now_inst = Instant::now();

    DASHBOARD_USAGE_CACHE
        .get_or_compute_usage(key, force_refresh, now_inst, || {
            let wanted = collect_team_usage_targets(state, &team.id)?;
            let report = usage::team_report(
                window.zone,
                &state.sessions.native.harnesses,
                &wanted,
                window.from,
                window.to,
                window.bucket,
                now_ms,
                &state.usage,
            );
            Ok(DashboardUsageResponse {
                generated_at: now_ms,
                window: window.view(),
                by_agent: report.by_agent,
            })
        })
        .map_err(ApiError::bad)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Barrier;

    fn sample_window(from: u64, to: u64, bucket: BucketKind, tz_minutes: i32) -> ResolvedWindow {
        let span = to - from;
        ResolvedWindow {
            from,
            to,
            range: "7d".into(),
            bucket,
            zone: Zone::Fixed(tz_minutes * 60),
            tz_minutes,
            previous: from
                .checked_sub(span)
                .map(|pf| TimeSpan { from: pf, to: from }),
        }
    }

    fn base_task(id: &str, code: &str, status: &str, created_at: u64) -> TaskRow {
        TaskRow {
            id: id.into(),
            code: code.into(),
            assignee_session_id: Some("s1".into()),
            title: format!("任务 {code}"),
            status: status.into(),
            created_at,
            delivered_at: None,
            finished_at: None,
            requirement_id: None,
            batch_id: None,
            rework_of: None,
        }
    }

    fn base_member(session_id: &str, name: &str) -> MemberInput {
        MemberInput {
            session_id: session_id.into(),
            display_name: name.into(),
            role: "worker".into(),
            agent: "codex".into(),
            profile: Some("default".into()),
            color_index: Some(0),
            queued: 0,
            state: MemberStateView::default(),
            turn_task_id: None,
        }
    }

    #[test]
    fn window_resolution_and_tz_buckets() {
        let now_ms = 1_765_200_000_000u64; // 2025-12-08T13:20:00Z

        // 預設 7d 與前一窗
        let w7 = resolve_window(&DashboardQuery::default(), now_ms, None).unwrap();
        assert_eq!(w7.range, "7d");
        assert_eq!(w7.bucket, BucketKind::Day);
        assert_eq!(w7.to - w7.from, 7 * DAY_MS);
        assert_eq!(
            w7.previous,
            Some(TimeSpan {
                from: w7.from - 7 * DAY_MS,
                to: w7.from,
            })
        );

        // 24h 用小時桶
        let w24 = resolve_window(
            &DashboardQuery {
                range: Some("24h".into()),
                tz: Some(480),
                ..Default::default()
            },
            now_ms,
            None,
        )
        .unwrap();
        assert_eq!(w24.bucket, BucketKind::Hour);
        assert_eq!(w24.tz_minutes, 480);

        // all 超過 90 天切週桶，且無前一窗
        let w_all_long = resolve_window(
            &DashboardQuery {
                range: Some("all".into()),
                ..Default::default()
            },
            now_ms,
            Some(now_ms - 100 * DAY_MS),
        )
        .unwrap();
        assert_eq!(w_all_long.bucket, BucketKind::Week);
        assert_eq!(w_all_long.previous, None);

        let w_all_short = resolve_window(
            &DashboardQuery {
                range: Some("all".into()),
                ..Default::default()
            },
            now_ms,
            Some(now_ms - 10 * DAY_MS),
        )
        .unwrap();
        assert_eq!(w_all_short.bucket, BucketKind::Day);
        assert_eq!(w_all_short.previous, None);

        // 自訂區間超 180 天回 RangeTooLong，單邊或反序回 InvalidParams
        assert_eq!(
            resolve_window(
                &DashboardQuery {
                    from: Some(now_ms - 181 * DAY_MS),
                    to: Some(now_ms),
                    ..Default::default()
                },
                now_ms,
                None,
            )
            .unwrap_err(),
            WindowError::RangeTooLong
        );
        assert_eq!(
            resolve_window(
                &DashboardQuery {
                    from: Some(now_ms),
                    to: None,
                    ..Default::default()
                },
                now_ms,
                None,
            )
            .unwrap_err(),
            WindowError::InvalidParams
        );
        assert_eq!(
            resolve_window(
                &DashboardQuery {
                    from: Some(now_ms),
                    to: Some(now_ms),
                    ..Default::default()
                },
                now_ms,
                None,
            )
            .unwrap_err(),
            WindowError::InvalidParams
        );
        assert_eq!(
            resolve_window(
                &DashboardQuery {
                    range: Some("99d".into()),
                    ..Default::default()
                },
                now_ms,
                None,
            )
            .unwrap_err(),
            WindowError::InvalidParams
        );

        // 跨日分桶：2026-12-08T01:00:00Z 在 UTC+8 是 12-08 09:00，在 UTC-5 是 12-07 20:00
        let ts_utc = 1_796_691_600_000u64; // 2026-12-08T01:00:00Z
        let from = ts_utc - 2 * DAY_MS;
        let to = ts_utc + DAY_MS;
        let mut t = base_task("t1", "T1", "done", ts_utc - 60_000);
        t.delivered_at = Some(ts_utc - 30_000);
        t.finished_at = Some(ts_utc);
        let input = DashboardInput {
            tasks: vec![t],
            ..Default::default()
        };

        let r_plus8 = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 480), to);
        let r_minus5 =
            compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, -300), to);
        assert_eq!(r_plus8.headline.tasks_done.value, 1);
        assert_eq!(r_minus5.headline.tasks_done.value, 1);
        let b_plus8 = r_plus8
            .efficiency
            .task_work
            .series
            .iter()
            .find(|p| p.count == 1)
            .unwrap()
            .at;
        let b_minus5 = r_minus5
            .efficiency
            .task_work
            .series
            .iter()
            .find(|p| p.count == 1)
            .unwrap()
            .at;
        // UTC+8 12-08 零點 vs UTC-5 12-07 零點，兩者相差 11 小時（24 - 13）
        assert_ne!(b_plus8, b_minus5);
        assert_eq!(
            b_plus8,
            usage::bucket_start(Zone::Fixed(480 * 60), ts_utc, BucketKind::Day)
        );
        assert_eq!(
            b_minus5,
            usage::bucket_start(Zone::Fixed(-300 * 60), ts_utc, BucketKind::Day)
        );
    }

    #[test]
    fn time_fallbacks_r2_no_dispatch_and_incomplete_excluded() {
        let base = 1_765_000_000_000u64;
        let from = base;
        let to = base + 7 * DAY_MS;

        // T1：缺 finished_at 與 delivered_at，由 attempt.written_at 與最早 task_done 補齊
        let t1 = base_task("id1", "T1", "done", base + 10_000);
        // T2：缺 delivered_at，attempt 無 written_at 退回 queued_at；cancelled 缺 finished_at 退回 task_cancelled
        let t2 = base_task("id2", "T2", "cancelled", base + 20_000);
        // T3：缺 delivered_at 且無 attempt，只有 dispatch 事件 → 必須標 timeIncomplete 且不進等待／處理統計，但仍計入 tasksDone
        let mut t3 = base_task("id3", "T3", "done", base + 30_000);
        t3.finished_at = Some(base + 130_000);
        // T4：done 但既無 finished_at 也無 task_done → timeIncomplete
        let mut t4 = base_task("id4", "T4", "done", base + 40_000);
        t4.delivered_at = Some(base + 41_000);

        let input = DashboardInput {
            tasks: vec![t1, t2, t3, t4],
            attempts: vec![
                AttemptRow {
                    task_id: "id1".into(),
                    queued_at: base + 11_000,
                    written_at: Some(base + 12_000),
                },
                AttemptRow {
                    task_id: "id1".into(),
                    queued_at: base + 15_000,
                    written_at: Some(base + 16_000),
                },
                AttemptRow {
                    task_id: "id2".into(),
                    queued_at: base + 21_500,
                    written_at: None,
                },
            ],
            events: vec![
                // T1 有兩則 task_done，應取最早一則
                EventTimeRow {
                    task_id: "id1".into(),
                    kind: "task_done".into(),
                    created_at: base + 52_000,
                },
                EventTimeRow {
                    task_id: "id1".into(),
                    kind: "task_done".into(),
                    created_at: base + 99_000,
                },
                EventTimeRow {
                    task_id: "id2".into(),
                    kind: "task_cancelled".into(),
                    created_at: base + 60_000,
                },
                // 即使傳入 dispatch 事件，亦不作為送達時間
                EventTimeRow {
                    task_id: "id3".into(),
                    kind: "dispatch".into(),
                    created_at: base + 30_050,
                },
            ],
            ..Default::default()
        };

        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);
        // T1（退回 task_done）與 T3（有 finished_at）皆落在窗內 → 完成數 2；T4 缺 end 不算
        assert_eq!(resp.headline.tasks_done.value, 2);

        let g1 = resp.progress.gantt.iter().find(|r| r.code == "T1").unwrap();
        assert_eq!(g1.delivered, Some(base + 12_000));
        assert_eq!(g1.end, Some(base + 52_000));
        assert!(!g1.time_incomplete);

        let g2 = resp.progress.gantt.iter().find(|r| r.code == "T2").unwrap();
        assert_eq!(g2.delivered, Some(base + 21_500));
        assert_eq!(g2.end, Some(base + 60_000));
        assert!(!g2.time_incomplete);

        let g3 = resp.progress.gantt.iter().find(|r| r.code == "T3").unwrap();
        assert_eq!(g3.delivered, None);
        assert_eq!(g3.end, Some(base + 130_000));
        assert!(g3.time_incomplete);

        let g4 = resp.progress.gantt.iter().find(|r| r.code == "T4").unwrap();
        assert_eq!(g4.end, None);
        assert!(g4.time_incomplete);

        // 等待與處理只計入時間完整且 status=done 的 T1（排除缺 delivered 的 T3、cancelled 的 T2、缺 end 的 T4）
        assert_eq!(resp.efficiency.task_wait.count, 1);
        assert_eq!(resp.efficiency.task_wait.p50, Some(2_000));
        assert_eq!(resp.efficiency.task_work.count, 1);
        assert_eq!(resp.efficiency.task_work.p50, Some(40_000));
    }

    #[test]
    fn classification_rework_chains_and_reviews() {
        let base = 1_765_000_000_000u64;
        let from = base;
        let to = base + 7 * DAY_MS;

        let reqs = vec![
            dashboard::TeamRequirement {
                team_id: "tm1".into(),
                id: "R1".into(),
                title: "需求一".into(),
                quote: Some("使用者原話".into()),
                status: "open".into(),
                created_at: base,
                updated_at: base,
                finished_at: None,
                plan_required: false,
            },
            dashboard::TeamRequirement {
                team_id: "tm1".into(),
                id: "R2".into(),
                title: "需求二".into(),
                quote: None,
                status: "open".into(),
                created_at: base,
                updated_at: base,
                finished_at: None,
                plan_required: false,
            },
        ];
        let batches = vec![
            dashboard::TeamBatch {
                team_id: "tm1".into(),
                id: "B1".into(),
                requirement_id: Some("R1".into()),
                title: "第一批".into(),
                status: "running".into(),
                merged_commit: None,
                started_at: base,
                updated_at: base,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            },
            dashboard::TeamBatch {
                team_id: "tm1".into(),
                id: "B_CROSS".into(),
                requirement_id: None,
                title: "跨需求批次".into(),
                status: "running".into(),
                merged_commit: None,
                started_at: base,
                updated_at: base,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            },
        ];

        // T1：屬於 B1（R1），已完成，有兩層返工 T2 -> T1、T3 -> T2
        let mut t1 = base_task("id1", "T1", "done", base + 1_000);
        t1.delivered_at = Some(base + 2_000);
        t1.finished_at = Some(base + 10_000);
        t1.batch_id = Some("B1".into());
        // T2：返工自 T1，未填 requirement/batch → 繼承 T1 的 R1 / B1，已完成
        let mut t2 = base_task("id2", "T2", "done", base + 5_000);
        t2.delivered_at = Some(base + 5_500);
        t2.finished_at = Some(base + 8_000);
        t2.rework_of = Some("T1".into());
        // T3：返工自 T2（兩層返工仍找回 T1），仍在進行中 → T1 整條鏈尚未完成
        let mut t3 = base_task("id3", "T3", "running", base + 9_000);
        t3.delivered_at = Some(base + 9_100);
        t3.rework_of = Some("T2".into());

        // T4：批次是 B1（R1），但任務自己指定 R2 → 有效需求聽任務的 R2；已完成且一次通過
        let mut t4 = base_task("id4", "T4", "done", base + 12_000);
        t4.delivered_at = Some(base + 12_100);
        t4.finished_at = Some(base + 15_000);
        t4.requirement_id = Some("R2".into());
        t4.batch_id = Some("B1".into());

        // T5：屬於跨需求批次 B_CROSS
        let mut t5 = base_task("id5", "T5", "done", base + 16_000);
        t5.delivered_at = Some(base + 16_100);
        t5.finished_at = Some(base + 20_000);
        t5.batch_id = Some("B_CROSS".into());

        // T6：完全未歸類 → 只進 unclassified，不進返工率與一次通過率
        let mut t6 = base_task("id6", "T6", "done", base + 21_000);
        t6.delivered_at = Some(base + 21_100);
        t6.finished_at = Some(base + 25_000);

        let task_reviews = vec![
            // T1 鏈第一次審查 rework（must=2），返工 T2 第二次審查 pass（must=0）
            TaskReviewRow {
                task_id: "id1".into(),
                must: 2,
                should: 1,
                optional: 0,
                verdict: "rework".into(),
                report_path: Some("/tmp/r1.md".into()),
                created_at: base + 4_000,
            },
            TaskReviewRow {
                task_id: "id2".into(),
                must: 0,
                should: 1,
                optional: 2,
                verdict: "pass".into(),
                report_path: None,
                created_at: base + 8_500,
            },
            // T4 鏈一次通過
            TaskReviewRow {
                task_id: "id4".into(),
                must: 0,
                should: 0,
                optional: 1,
                verdict: "pass".into(),
                report_path: None,
                created_at: base + 14_000,
            },
            // T5 鏈最新仍需返工且有 must=1 → 計入 open_must
            TaskReviewRow {
                task_id: "id5".into(),
                must: 1,
                should: 0,
                optional: 0,
                verdict: "rework".into(),
                report_path: None,
                created_at: base + 19_000,
            },
            // 未歸類 T6 的審查不應進一次通過率與 open_must
            TaskReviewRow {
                task_id: "id6".into(),
                must: 3,
                should: 0,
                optional: 0,
                verdict: "rework".into(),
                report_path: None,
                created_at: base + 24_000,
            },
        ];

        let input = DashboardInput {
            requirements: reqs,
            batches,
            tasks: vec![t1, t2, t3, t4, t5, t6],
            task_reviews,
            ..Default::default()
        };

        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);

        // 涵蓋比例：6 項中 T1..T5（5 項）已歸類，T6 未歸類
        assert_eq!(resp.coverage.tasks, 6);
        assert_eq!(resp.coverage.classified, 5);
        assert_eq!(resp.progress.unclassified.total, 1);
        assert_eq!(resp.progress.unclassified.done, 1);

        // 兩層返工都指回 T1
        let g3 = resp.progress.gantt.iter().find(|r| r.code == "T3").unwrap();
        assert_eq!(g3.root, "T1");
        assert_eq!(g3.requirement_id.as_deref(), Some("R1"));
        assert_eq!(g3.batch_id.as_deref(), Some("B1"));

        // T1 因 T3 尚未結束，在 R1 與 B1 中不算 done（open=1, done=0）
        let r1 = resp
            .progress
            .requirements
            .iter()
            .find(|r| r.id == "R1")
            .unwrap();
        assert_eq!(r1.tasks.total, 1);
        assert_eq!(r1.tasks.done, 0);
        assert_eq!(r1.tasks.open, 1);

        // T4 需求聽自己的 R2
        let r2 = resp
            .progress
            .requirements
            .iter()
            .find(|r| r.id == "R2")
            .unwrap();
        assert_eq!(r2.tasks.total, 1);
        assert_eq!(r2.tasks.done, 1);

        // 跨需求批次 B_CROSS 獨立存在且正確計數
        let b_cross = resp
            .progress
            .batches
            .iter()
            .find(|b| b.id == "B_CROSS")
            .unwrap();
        assert_eq!(b_cross.requirement_id, None);
        assert_eq!(b_cross.tasks.total, 1);
        assert_eq!(b_cross.tasks.done, 1);

        // 返工率與平均返工輪數：已歸類根任務 T1（2 輪返工）、T4（0）、T5（0）均在窗內結束（3 條鏈）→ rate 1/3、avgRounds 2/3
        assert_eq!(resp.quality.rework.chains_done, 3);
        assert_eq!(resp.quality.rework.reworked, 1);
        assert_eq!(resp.quality.rework.rework_tasks, 2);
        assert_eq!(resp.quality.rework.rate, Some(0.3333));
        assert_eq!(resp.quality.rework.avg_rounds, Some(0.6667));
        // 無完成鏈時 avgRounds 為 None
        let empty_resp = compute_dashboard(
            &DashboardInput::default(),
            &sample_window(from, to, BucketKind::Day, 0),
            to,
        );
        assert_eq!(empty_resp.quality.rework.avg_rounds, None);

        // 審查一次通過率：已歸類 3 條鏈（T1 第一次 rework、T4 pass、T5 rework）→ 1/3
        assert_eq!(resp.quality.reviews.first_pass_rate, Some(0.3333));
        // 未清除必修：T1 最新是 pass（已清除）、T5 最新 rework 且 must=1（未清除）、T6 未歸類不計 → 1
        assert_eq!(resp.quality.reviews.open_must, 1);
        // 返工 T2 沒有 batch_id，其審查 rv2 歸入根任務批次 B1（與 rv1、rv3 合計）
        let b1_rev = resp
            .quality
            .reviews
            .by_batch
            .iter()
            .find(|b| b.batch_id == "B1")
            .unwrap();
        assert_eq!(b1_rev.must, 2);
        assert_eq!(b1_rev.should, 2);
        assert_eq!(b1_rev.optional, 3);
    }

    #[test]
    fn gantt_intersection_opt1_truncation_and_r1_incidents() {
        let base = 1_765_000_000_000u64;
        let from = base + 5 * DAY_MS;
        let to = base + 12 * DAY_MS;

        // 已結束但缺 end 的早期任務（created_at < from）不應出現在本窗
        let old_incomplete = base_task("old", "T_OLD", "done", base + DAY_MS);
        // 已結束但缺 end、created_at 落在窗內的任務應出現
        let in_win_incomplete = base_task("inw", "T_INW", "done", from + DAY_MS);

        // 確認看守事故在進度清單的排序。
        let mut tasks = vec![old_incomplete, in_win_incomplete];
        let mut incidents = Vec::new();
        let all_kinds = [
            "roundLimit",
            "awaitingApproval",
            "exited",
            "disconnected",
            "sleeping",
            "noConclusion",
            "notStarted",
            "sendFailed",
            "awaitingAnswer",
            "noProgress",
            "awaitingInstruction",
        ];
        for (i, kind) in all_kinds.iter().enumerate() {
            let tid = format!("tk_{i}");
            let mut t = base_task(&tid, &format!("T{i}"), "running", from + 1000 + i as u64);
            t.delivered_at = Some(from + 2000 + i as u64);
            tasks.push(t);
            incidents.push(IncidentRow {
                id: format!("inc_{i}"),
                task_id: tid,
                kind: (*kind).into(),
                priority: kind_priority_of(kind),
                since: from + 10_000 + (i as u64) * 1_000,
                reason: format!("原因 {kind}"),
            });
        }
        // 同一任務掛第二件事故，驗證陣列保留多件
        incidents.push(IncidentRow {
            id: "inc_extra".into(),
            task_id: "tk_0".into(),
            kind: "noProgress".into(),
            priority: kind_priority_of("noProgress"),
            since: from + 50_000,
            reason: "15 分钟无进展".into(),
        });
        // 另加一個 blocked 與一個正常進行中任務
        let mut t_blocked = base_task("tk_blk", "T_BLK", "blocked", from + 500);
        t_blocked.delivered_at = Some(from + 600);
        tasks.push(t_blocked);
        let mut t_plain = base_task("tk_ok", "T_OK", "running", from + 700);
        t_plain.delivered_at = Some(from + 800);
        tasks.push(t_plain);

        let input = DashboardInput {
            tasks,
            incidents,
            events: vec![EventTimeRow {
                task_id: "tk_blk".into(),
                kind: "task_blocked".into(),
                created_at: from + 5_000,
            }],
            ..Default::default()
        };

        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);
        assert!(resp.progress.gantt.iter().all(|r| r.code != "T_OLD"));
        assert!(resp.progress.gantt.iter().any(|r| r.code == "T_INW"));

        // 包含 11 種事故，以及 blocked、plain。
        assert_eq!(resp.progress.open.len(), 13);

        // tk_0 有 2 件事故皆保留
        let o0 = resp
            .progress
            .open
            .iter()
            .find(|o| o.task_id == "tk_0")
            .unwrap();
        assert_eq!(o0.incidents.len(), 2);
        assert!(!o0.waiting_approval);

        // awaitingApproval 與 awaitingAnswer 歸 waitingApproval=true（等你）
        let o_app = resp
            .progress
            .open
            .iter()
            .find(|o| o.task_id == "tk_1")
            .unwrap();
        let o_ans = resp
            .progress
            .open
            .iter()
            .find(|o| o.task_id == "tk_8")
            .unwrap();
        assert!(o_app.waiting_approval);
        assert!(o_ans.waiting_approval);

        // 排序：卡住（blocked 與其餘 8 種事故，共 9 項，since 越早越前）→ 等你（2 項）→ 一般進行中（1 項）
        assert_eq!(resp.progress.open[0].task_id, "tk_blk"); // since = from + 5_000 最久
        let pos_waiting_min = resp
            .progress
            .open
            .iter()
            .position(|o| o.waiting_approval)
            .unwrap();
        let pos_plain = resp
            .progress
            .open
            .iter()
            .position(|o| o.task_id == "tk_ok")
            .unwrap();
        assert_eq!(pos_waiting_min, 9);
        let instruction = resp
            .progress
            .open
            .iter()
            .position(|r| r.task_id == "tk_10")
            .unwrap();
        assert!(instruction >= 11 && pos_plain >= 11);
        assert!(!resp.progress.open[instruction].waiting_approval);
        assert_eq!(kind_priority_of("awaitingInstruction"), 10);

        // 400 列截斷
        let many_tasks: Vec<TaskRow> = (0..420)
            .map(|i| {
                let mut t = base_task(
                    &format!("m{i}"),
                    &format!("TM{i}"),
                    "done",
                    from + (i as u64) * 1_000,
                );
                t.delivered_at = Some(from + (i as u64) * 1_000 + 100);
                t.finished_at = Some(from + (i as u64) * 1_000 + 500);
                t
            })
            .collect();
        let resp_trunc = compute_dashboard(
            &DashboardInput {
                tasks: many_tasks,
                ..Default::default()
            },
            &sample_window(from, to, BucketKind::Day, 0),
            to,
        );
        assert!(resp_trunc.progress.gantt_truncated);
        assert_eq!(resp_trunc.progress.gantt.len(), 400);
        // 保留最近 400 筆（TM20..TM419）
        assert_eq!(resp_trunc.progress.gantt.first().unwrap().code, "TM20");
        assert_eq!(resp_trunc.progress.gantt.last().unwrap().code, "TM419");
    }

    #[test]
    fn verify_rates_flaky_and_log_parsing_with_backfill() {
        let base = 1_765_000_000_000u64;
        let from = base;
        let to = base + 3 * DAY_MS;

        let verifies = vec![
            // 組 A（同 name/tree/hash）：第一次 failed，重跑 passed → 偶發
            VerifyRow {
                id: "v1".into(),
                name: "后端测试".into(),
                tree: "treeA".into(),
                resource: "build-01".into(),
                status: "failed".into(),
                finished: Some(base + 10_000),
                definition_hash: "h1".into(),
                limit: 1,
                queued_at: Some(base + 1_000),
                started_at: Some(base + 4_000),
                finished_at: Some(base + 10_000),
                branch: Some("team/a".into()),
                failed_tests: vec!["mod::flaky_case".into()],
            },
            VerifyRow {
                id: "v2".into(),
                name: "后端测试".into(),
                tree: "treeA".into(),
                resource: "build-01".into(),
                status: "passed".into(),
                finished: Some(base + 30_000),
                definition_hash: "h1".into(),
                limit: 1,
                queued_at: Some(base + 15_000),
                started_at: Some(base + 20_000),
                finished_at: Some(base + 30_000),
                branch: Some("team/a".into()),
                failed_tests: vec![],
            },
            // 組 B（不同 tree）：failed，後來組 C 通過不算組 B 偶發
            VerifyRow {
                id: "v3".into(),
                name: "后端测试".into(),
                tree: "treeB".into(),
                resource: "build-01".into(),
                status: "failed".into(),
                finished: Some(base + 50_000),
                definition_hash: "h1".into(),
                limit: 1,
                queued_at: Some(base + 40_000),
                started_at: Some(base + 42_000),
                finished_at: Some(base + 50_000),
                branch: Some("team/b".into()),
                failed_tests: vec!["mod::flaky_case".into(), "mod::real_bug".into()],
            },
            VerifyRow {
                id: "v4".into(),
                name: "后端测试".into(),
                tree: "treeC".into(),
                resource: "build-01".into(),
                status: "passed".into(),
                finished: Some(base + 2 * DAY_MS + 10_000),
                definition_hash: "h1".into(),
                limit: 1,
                queued_at: Some(base + 2 * DAY_MS),
                started_at: Some(base + 2 * DAY_MS + 1_000),
                finished_at: Some(base + 2 * DAY_MS + 10_000),
                branch: Some("team/c".into()),
                failed_tests: vec![],
            },
            // 中斷：不進分母，但計入 interrupted 與排隊／執行耗時
            VerifyRow {
                id: "v5".into(),
                name: "后端测试".into(),
                tree: "treeD".into(),
                resource: "build-01".into(),
                status: "interrupted".into(),
                finished: Some(base + 70_000),
                definition_hash: "h1".into(),
                limit: 1,
                queued_at: Some(base + 60_000),
                started_at: Some(base + 65_000),
                finished_at: Some(base + 70_000),
                branch: None,
                failed_tests: vec![],
            },
        ];

        let input = DashboardInput {
            verify_config_names: vec!["后端测试".into()],
            verifies,
            ..Default::default()
        };
        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);

        let by = &resp.quality.verify.by_name[0];
        assert_eq!(by.passed, 2);
        assert_eq!(by.failed, 2);
        assert_eq!(by.interrupted, 1);
        assert_eq!(by.pass_rate, Some(0.5));
        // 首次通過：組 A failed、組 B failed、組 C passed（組 D interrupted 不進分母）→ 1/3
        assert_eq!(by.first_passed, 1);
        assert_eq!(by.first_total, 3);
        assert_eq!(by.first_pass_rate, Some(0.3333));

        // 中間一天沒有驗證，series 應為 None（不是 0.0）
        assert!(resp.headline.verify_first_pass_rate.series.contains(&None));

        // 偶發：總失敗 2 次中只有 v1 同組重跑通過；
        // mod::flaky_case 窗內總失敗 2 次（v1 偶發 + v3 真實失敗）、其中同組重跑通過 1 次，mod::real_bug 從未重跑通過不進表
        assert_eq!(resp.quality.flaky.failed, 2);
        assert_eq!(resp.quality.flaky.passed_on_rerun, 1);
        assert_eq!(resp.quality.flaky.tests.len(), 1);
        assert_eq!(resp.quality.flaky.tests[0].test, "mod::flaky_case");
        assert_eq!(resp.quality.flaky.tests[0].failed, 2);
        assert_eq!(resp.quality.flaky.tests[0].passed_on_rerun, 1);

        // 三種日誌樣式解析與解析不出名稱
        let log_sample = "\
running 3 tests
失败：teams::dashboard::case_a
test usage::tests::case_b ... FAILED
test/pages/team_dashboard_test.dart :: renders kpi cards
失败：teams::dashboard::case_a
error[E0425]: cannot find value
";
        assert_eq!(
            verify::parse_failed_tests(log_sample),
            vec![
                "teams::dashboard::case_a".to_string(),
                "usage::tests::case_b".to_string(),
                "test/pages/team_dashboard_test.dart :: renders kpi cards".to_string(),
            ]
        );
        assert!(verify::parse_failed_tests("error[E0308]: mismatched types\n").is_empty());

        // 資料庫舊紀錄回填
        let dir = tempfile::tempdir().unwrap();
        let log1 = dir.path().join("v_old1.log");
        let log2 = dir.path().join("v_old2.log");
        std::fs::write(&log1, "失败：foo::bar\n").unwrap();
        std::fs::write(&log2, "error: compile failed\n").unwrap();
        let store = Store::open(dir.path()).unwrap();
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
                 VALUES (?1, 't1', '后端测试', 'tr1', 'build-01', 'failed', 1000, ?2)",
                params![
                    "v_old1",
                    json!({ "logPath": log1.to_string_lossy() }).to_string()
                ],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
                 VALUES (?1, 't1', '后端测试', 'tr2', 'build-01', 'failed', 1001, ?2)",
                params![
                    "v_old2",
                    json!({ "logPath": log2.to_string_lossy() }).to_string()
                ],
            )
            .unwrap();
            verify::backfill_failed_tests(&conn).unwrap();
            let d1: String = conn
                .query_row(
                    "SELECT json_extract(data, '$.failedTests') FROM team_verify WHERE id = 'v_old1'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            let d2: String = conn
                .query_row(
                    "SELECT json_extract(data, '$.failedTests') FROM team_verify WHERE id = 'v_old2'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(d1, r#"["foo::bar"]"#);
            assert_eq!(d2, "[]");
        }
    }

    #[test]
    fn percentiles_and_build_01_resource_utilization() {
        // 最近秩法百分位：1、2、5、100 筆
        assert_eq!(percentile(&[], 0.5), None);
        assert_eq!(percentile(&[42], 0.5), Some(42));
        assert_eq!(percentile(&[42], 0.9), Some(42));
        assert_eq!(percentile(&[20, 10], 0.5), Some(10));
        assert_eq!(percentile(&[20, 10], 0.9), Some(20));
        assert_eq!(percentile(&[50, 10, 40, 20, 30], 0.5), Some(30));
        assert_eq!(percentile(&[50, 10, 40, 20, 30], 0.9), Some(50));
        let hundred: Vec<u64> = (1..=100).collect();
        assert_eq!(percentile(&hundred, 0.5), Some(50));
        assert_eq!(percentile(&hundred, 0.9), Some(90));

        // limit 解析：字串、缺失與無效值皆當 1
        assert_eq!(parse_verify_limit(Some(json!("1"))), 1);
        assert_eq!(parse_verify_limit(Some(json!("2"))), 2);
        assert_eq!(parse_verify_limit(Some(json!("bad"))), 1);
        assert_eq!(parse_verify_limit(None), 1);

        // build-01 資源佔用：重疊區間聯集、執行中畫到 now、截到窗內、limit=1 vs limit=2
        let from = 1_000_000u64;
        let to = 1_100_000u64; // 窗長 100_000
        let verifies = vec![
            // limit=1 資源：前段伸出窗外 [950_000, 1_030_000)（截為 30_000），另加 running [1_080_000, now=1_100_000)（20_000）→ 佔用率 0.5
            VerifyRow {
                id: "r1".into(),
                name: "a".into(),
                tree: "t1".into(),
                resource: "build-01".into(),
                status: "passed".into(),
                finished: Some(1_030_000),
                definition_hash: "h".into(),
                limit: 1,
                queued_at: Some(940_000),
                started_at: Some(950_000),
                finished_at: Some(1_030_000),
                branch: None,
                failed_tests: vec![],
            },
            VerifyRow {
                id: "r2".into(),
                name: "a".into(),
                tree: "t2".into(),
                resource: "build-01".into(),
                status: "running".into(),
                finished: None,
                definition_hash: "h".into(),
                limit: 1,
                queued_at: Some(1_079_000),
                started_at: Some(1_080_000),
                finished_at: None,
                branch: None,
                failed_tests: vec![],
            },
            // limit=2 資源：兩區間 [1_000_000, 1_060_000) 與 [1_020_000, 1_080_000)
            // 聯集長度 = 80_000（utilization 0.8），總長 = 120_000（parallel 1.2，saturation 0.6）
            VerifyRow {
                id: "r3".into(),
                name: "b".into(),
                tree: "t3".into(),
                resource: "pool2".into(),
                status: "passed".into(),
                finished: Some(1_060_000),
                definition_hash: "h".into(),
                limit: 2,
                queued_at: Some(1_000_000),
                started_at: Some(1_000_000),
                finished_at: Some(1_060_000),
                branch: None,
                failed_tests: vec![],
            },
            VerifyRow {
                id: "r4".into(),
                name: "b".into(),
                tree: "t4".into(),
                resource: "pool2".into(),
                status: "passed".into(),
                finished: Some(1_080_000),
                definition_hash: "h".into(),
                limit: 2,
                queued_at: Some(1_020_000),
                started_at: Some(1_020_000),
                finished_at: Some(1_080_000),
                branch: None,
                failed_tests: vec![],
            },
        ];

        let resp = compute_dashboard(
            &DashboardInput {
                verifies,
                ..Default::default()
            },
            &sample_window(from, to, BucketKind::Hour, 0),
            to,
        );
        let res1 = resp
            .efficiency
            .resources
            .iter()
            .find(|r| r.name == "build-01")
            .unwrap();
        assert_eq!(res1.limit, 1);
        assert_eq!(res1.utilization, 0.5);
        assert_eq!(res1.parallel, None);
        assert_eq!(res1.saturation, None);
        assert_eq!(res1.running, 1);

        let res2 = resp
            .efficiency
            .resources
            .iter()
            .find(|r| r.name == "pool2")
            .unwrap();
        assert_eq!(res2.limit, 2);
        assert_eq!(res2.utilization, 0.8);
        assert_eq!(res2.parallel, Some(1.2));
        assert_eq!(res2.saturation, Some(0.6));
    }

    #[test]
    fn members_reassignment_rework_attribution_and_reviews() {
        let base = 1_765_000_000_000u64;
        let from = base + 5 * DAY_MS;
        let to = base + 12 * DAY_MS;

        // 根任務 T1 由 s1 負責（已轉派後的最終負責人）；返工 T2 由 s2 完成
        let mut t1 = base_task("t1", "T1", "done", from + 1_000);
        t1.assignee_session_id = Some("s1".into());
        t1.delivered_at = Some(from + 1_500);
        t1.finished_at = Some(from + 5_000);
        t1.batch_id = Some("B1".into());

        let mut t2 = base_task("t2", "T2", "done", from + 6_000);
        t2.assignee_session_id = Some("s2".into());
        t2.delivered_at = Some(from + 6_500);
        t2.finished_at = Some(from + 9_000);
        t2.rework_of = Some("T1".into());

        let input = DashboardInput {
            tasks: vec![t1, t2],
            members: vec![base_member("s1", "成員甲"), base_member("s2", "成員乙")],
            member_reviews: vec![
                // 窗外一次舊評分 + 窗內兩次評分
                MemberReviewRow {
                    member_session_id: "s1".into(),
                    score: 60,
                    created_at: base + DAY_MS,
                },
                MemberReviewRow {
                    member_session_id: "s1".into(),
                    score: 80,
                    created_at: from + 2_000,
                },
                MemberReviewRow {
                    member_session_id: "s1".into(),
                    score: 90,
                    created_at: from + 8_000,
                },
            ],
            ..Default::default()
        };

        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);
        let m1 = resp.members.iter().find(|m| m.session_id == "s1").unwrap();
        let m2 = resp.members.iter().find(|m| m.session_id == "s2").unwrap();

        // s1 完成 1 項一般任務、被記 1 次返工（根任務負責人）
        assert_eq!(m1.done, 1);
        assert_eq!(m1.rework_done, 0);
        assert_eq!(m1.reworks, 1);
        assert_eq!(m1.reviews.series.len(), 3);
        assert_eq!(m1.reviews.latest, Some(90));
        assert_eq!(m1.reviews.average, Some(85.0));

        // s2 完成 1 項返工任務（done 含全部完成數，rework_done 另計返工完成數），不背負返工次數
        assert_eq!(m2.done, 1);
        assert_eq!(m2.rework_done, 1);
        assert_eq!(m2.reworks, 0);
    }

    #[test]
    fn single_flight_cache_hit_stale_recompute_dedup_and_eviction() {
        let cache = Arc::new(SingleFlightDashboardCache::new());
        let key = CacheKey {
            team_id: "team1".into(),
            range_key: "7d".into(),
            tz_minutes: 480,
        };
        let v1 = CacheVersion {
            as_of_seq: 10,
            revision: 100,
            verify_count: 0,
            verify_max_finished: 0,
        };
        let v2 = CacheVersion {
            as_of_seq: 11,
            revision: 100,
            verify_count: 0,
            verify_max_finished: 0,
        };
        let v3 = CacheVersion {
            as_of_seq: 11,
            revision: 101,
            verify_count: 0,
            verify_max_finished: 0,
        };
        let w = sample_window(1_000, 1_000 + 7 * DAY_MS, BucketKind::Day, 480);
        let make_resp = |seq: i64, rev: u64| {
            compute_dashboard(
                &DashboardInput {
                    as_of_seq: seq,
                    revision: rev,
                    ..Default::default()
                },
                &w,
                1_000 + 7 * DAY_MS,
            )
        };

        let t0 = Instant::now();
        let calls = Arc::new(AtomicUsize::new(0));

        // 1. 首次未命中
        let (r, stale) = cache
            .get_or_compute_dashboard(key.clone(), v1, t0, || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(make_resp(10, 100))
            })
            .unwrap();
        assert!(!stale);
        assert_eq!(r.as_of_seq, 10);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // 2. 同版本 60 秒內命中
        let (_, stale) = cache
            .get_or_compute_dashboard(key.clone(), v1, t0 + Duration::from_secs(5), || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(make_resp(10, 100))
            })
            .unwrap();
        assert!(!stale);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // 3. asOfSeq 改變但在 10 秒最小重算間隔內 → 回舊值並標 stale=true
        let (r_stale, stale) = cache
            .get_or_compute_dashboard(key.clone(), v2, t0 + Duration::from_secs(6), || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(make_resp(11, 100))
            })
            .unwrap();
        assert!(stale);
        assert_eq!(r_stale.as_of_seq, 10);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // 4. 超過 10 秒後重算
        let (r_new, stale) = cache
            .get_or_compute_dashboard(key.clone(), v2, t0 + Duration::from_secs(11), || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(make_resp(11, 100))
            })
            .unwrap();
        assert!(!stale);
        assert_eq!(r_new.as_of_seq, 11);
        assert_eq!(calls.load(Ordering::SeqCst), 2);

        // 5. revision 改變且超過 10 秒 → 重算
        let (r_rev, stale) = cache
            .get_or_compute_dashboard(key.clone(), v3, t0 + Duration::from_secs(22), || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(make_resp(11, 101))
            })
            .unwrap();
        assert!(!stale);
        assert_eq!(r_rev.revision, 101);
        assert_eq!(calls.load(Ordering::SeqCst), 3);

        // 6. 並行 4 執行緒 single-flight：同鍵只算一次
        let sf_key = CacheKey {
            team_id: "team_sf".into(),
            range_key: "7d".into(),
            tz_minutes: 0,
        };
        let sf_calls = Arc::new(AtomicUsize::new(0));
        let barrier = Arc::new(Barrier::new(4));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let c = Arc::clone(&cache);
            let k = sf_key.clone();
            let cnt = Arc::clone(&sf_calls);
            let b = Arc::clone(&barrier);
            let w_clone = w.clone();
            handles.push(std::thread::spawn(move || {
                b.wait();
                c.get_or_compute_dashboard(k, v1, t0 + Duration::from_secs(30), || {
                    cnt.fetch_add(1, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(60));
                    Ok(compute_dashboard(
                        &DashboardInput::default(),
                        &w_clone,
                        10_000,
                    ))
                })
                .unwrap()
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(sf_calls.load(Ordering::SeqCst), 1);

        // 7. 鍵上限 16：插入 20 個不同鍵後仍不超過 16
        for i in 0..20 {
            let k = CacheKey {
                team_id: format!("evict_{i}"),
                range_key: "7d".into(),
                tz_minutes: 0,
            };
            cache
                .get_or_compute_dashboard(k, v1, t0 + Duration::from_secs(40 + i as u64), || {
                    Ok(make_resp(1, 1))
                })
                .unwrap();
        }
        assert!(cache.entries.lock().unwrap().len() <= CACHE_MAX_ENTRIES);
    }

    #[test]
    fn single_flight_leader_panic_does_not_wedge_cache_key() {
        let cache = Arc::new(SingleFlightCache::<u64, String>::new());
        let key = CacheKey {
            team_id: "team_panic".into(),
            range_key: "7d".into(),
            tz_minutes: 0,
        };
        let t0 = Instant::now();
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        // 領頭執行緒先進入 compute，等併發等待者就位後 panic。
        let c1 = Arc::clone(&cache);
        let k1 = key.clone();
        let leader = std::thread::spawn(move || {
            let _ = c1.get_or_compute(
                k1,
                1,
                t0,
                |_| None,
                || {
                    started_tx.send(()).unwrap();
                    release_rx.recv_timeout(Duration::from_secs(5)).unwrap();
                    panic!("simulated compute panic");
                },
            );
        });
        started_rx.recv_timeout(Duration::from_secs(5)).unwrap();

        // 併發等待者進入等待 slot，領頭 panic 後必須立即收到錯誤而非永久卡住。
        let c2 = Arc::clone(&cache);
        let k2 = key.clone();
        let (waiter_tx, waiter_rx) = std::sync::mpsc::channel();
        let waiter = std::thread::spawn(move || {
            let res = c2.get_or_compute(k2, 1, t0, |_| None, || Ok("unexpected".into()));
            let _ = waiter_tx.send(res);
        });

        // 輪詢等待 waiter 加入 in_flight slot（至多等 5 秒），再放行領頭 panic。
        let wait_deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < wait_deadline {
            let count = {
                let map = cache.in_flight.lock().unwrap();
                map.get(&key).map(Arc::strong_count).unwrap_or(0)
            };
            if count >= 3 {
                break;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        release_tx.send(()).unwrap();
        assert!(leader.join().is_err(), "領頭執行緒應發生 panic");

        let waiter_result = waiter_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("等待者在領頭 panic 後不得永久卡住");
        assert!(waiter_result.is_err());
        waiter.join().unwrap();

        // 同一個快取鍵的下一次請求必須能在期限內重新計算成功。
        let c3 = Arc::clone(&cache);
        let k3 = key.clone();
        let (next_tx, next_rx) = std::sync::mpsc::channel();
        let next = std::thread::spawn(move || {
            let res = c3.get_or_compute(
                k3,
                2,
                t0 + Duration::from_secs(1),
                |_| None,
                || Ok("recovered".into()),
            );
            let _ = next_tx.send(res);
        });
        let (val, stale) = next_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("領頭 panic 後同鍵的新請求不應卡死")
            .unwrap();
        assert_eq!(val, "recovered");
        assert!(!stale);
        next.join().unwrap();
    }

    #[test]
    fn corrupt_json_rows_and_missing_queued_at_do_not_break_dashboard() {
        let base = 1_765_000_000_000u64;
        let from = base;
        let to = base + 3 * DAY_MS;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, path) VALUES ('p1', 'demo', '/tmp/demo')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('tm1', '測試隊', 'p1', 0, 30, 'active', ?1, ?1)",
            params![base as i64],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at)
             VALUES ('task1', 'tm1', 'T1', 's1', '實作', 'prompt', 'running', ?1, ?1, ?2, NULL)",
            params![(base + 1_000) as i64, (base + 1_500) as i64],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at)
             VALUES ('att1', 'tm1', 'task1', 's1', 'q1', 'assign', 'd1', ?1, ?2)",
            params![(base + 1_100) as i64, (base + 1_500) as i64],
        )
        .unwrap();
        // 看守事故放一筆損壞 JSON 與一筆正常 JSON：損壞列應被略過、正常列保留。
        conn.execute(
            "INSERT INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, resolved_at, data)
             VALUES ('i_bad', 'tm1', 'task1', 'att1', 'noProgress', ?1, NULL, '{'),
                    ('i_ok', 'tm1', 'task1', 'att1', 'disconnected', ?2, NULL, '{\"sessionId\":\"s1\",\"reason\":\"连接中断，状态待确认\"}')",
            params![(base + 2_000) as i64, (base + 3_000) as i64],
        )
        .unwrap();
        // team_verify 放：
        // 1) 損壞 JSON 列 data='{'（略過，不讓查詢報錯）
        // 2) 合法 JSON 但缺 queuedAt 的 failed 列（同組 treeA/h1，不得因補 0 搶首次，也不得拉高排隊／周轉時長）
        // 3) 合法且帶 queuedAt 的 passed 列（同組 treeA/h1，應成為該組「首次」）
        conn.execute(
            "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
             VALUES ('v_bad', 'tm1', '后端测试', 'treeBad', 'build-01', 'failed', ?1, '{'),
                    ('v_no_q', 'tm1', '后端测试', 'treeA', 'build-01', 'failed', ?2, ?3),
                    ('v_ok', 'tm1', '后端测试', 'treeA', 'build-01', 'passed', ?4, ?5)",
            params![
                (base + 10_000) as i64,
                (base + 20_000) as i64,
                json!({
                    "definitionHash": "h1",
                    "limit": "1",
                    "startedAt": base + 18_000,
                    "finishedAt": base + 20_000,
                })
                .to_string(),
                (base + 30_000) as i64,
                json!({
                    "definitionHash": "h1",
                    "limit": "1",
                    "queuedAt": base + 25_000,
                    "startedAt": base + 26_000,
                    "finishedAt": base + 30_000,
                })
                .to_string(),
            ],
        )
        .unwrap();

        let ver = read_cache_version(&conn, "tm1").unwrap();
        let input = load_dashboard_input_from_conn(&conn, "tm1", ver, vec!["后端测试".into()])
            .expect("含損壞 JSON 列時面板資料載入不應報錯");
        assert_eq!(input.incidents.len(), 1);
        assert_eq!(input.incidents[0].id, "i_ok");
        assert_eq!(input.verifies.len(), 2);
        assert!(input.verifies.iter().all(|v| v.id != "v_bad"));
        let v_no_q = input.verifies.iter().find(|v| v.id == "v_no_q").unwrap();
        assert_eq!(v_no_q.queued_at, None);

        let resp = compute_dashboard(&input, &sample_window(from, to, BucketKind::Day, 0), to);
        let by = &resp.quality.verify.by_name[0];
        // 按次計入 v_no_q(failed) 與 v_ok(passed)；但首次只由有 queuedAt 的 v_ok 勝出（1/1）
        assert_eq!(by.passed, 1);
        assert_eq!(by.failed, 1);
        assert_eq!(by.first_passed, 1);
        assert_eq!(by.first_total, 1);
        assert_eq!(by.first_pass_rate, Some(1.0));
        // 驗證時長只計算有 queuedAt 的 v_ok：排隊 1000ms、執行 4000ms、周轉 5000ms（不被缺 queuedAt 拉成天文數字）
        let dur = &resp.efficiency.verify[0];
        assert_eq!(dur.count, 1);
        assert_eq!(dur.queue_p50, Some(1_000));
        assert_eq!(dur.run_p50, Some(4_000));
        assert_eq!(dur.turnaround_p50, Some(5_000));
    }

    #[test]
    fn sql_never_selects_payload_and_sqlite_loader_filters_correctly() {
        // 查詢文字斷言：絕不選取 payload_json、prompt 或 tail，且全部 json_extract 皆有 json_valid 保護
        assert!(!SQL_EVENT_TIMES.contains("payload_json"));
        assert!(!SQL_TASKS_FOR_DASHBOARD.contains("prompt"));
        assert!(!SQL_TASKS_FOR_DASHBOARD.contains("updated_at"));
        assert!(!SQL_LIVE_TASKS_NO_PROMPT.contains("prompt"));
        assert!(!SQL_VERIFY_FOR_DASHBOARD.contains("tail"));
        assert!(SQL_VERIFY_FOR_DASHBOARD.contains("json_valid(data)"));
        assert!(SQL_OPEN_INCIDENTS.contains("json_valid(i.data)"));

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let conn = store.0.lock().unwrap();
        conn.execute(
            "INSERT INTO projects (id, name, path) VALUES ('p1', 'demo', '/tmp/demo')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at)
             VALUES ('tm1', '測試隊', 'p1', 0, 30, 'active', 1000, 1000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at)
             VALUES ('task1', 'tm1', 'T1', 's_new', '實作接口', '很長的提示詞不應讀取', 'running', 1000, 2000, 1500, NULL)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at)
             VALUES ('att_old', 'tm1', 'task1', 's_old', 'q_old', 'assign', 'd1', 1100, 1200),
                    ('att_new', 'tm1', 'task1', 's_new', 'q_new', 'reassign', 'd2', 1400, 1500)",
            [],
        )
        .unwrap();
        // 舊 attempt 與舊負責人的遺留事故不應出現；最新 attempt 的兩件事故都應出現
        conn.execute(
            "INSERT INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, resolved_at, data)
             VALUES ('i_old', 'tm1', 'task1', 'att_old', 'noProgress', 1300, NULL, '{\"sessionId\":\"s_old\",\"reason\":\"舊事故\"}'),
                    ('i_cur1', 'tm1', 'task1', 'att_new', 'noProgress', 1600, NULL, '{\"sessionId\":\"s_new\",\"reason\":\"15 分钟无进展\"}'),
                    ('i_cur2', 'tm1', 'task1', 'att_new', 'disconnected', 1700, NULL, '{\"sessionId\":\"s_new\",\"reason\":\"连接中断，状态待确认\"}')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO team_events (team_id, seq, kind, session_id, task_id, payload_json, created_at)
             VALUES ('tm1', 1, 'task_done', 's_new', 'task1', '{\"huge\":\"not-read\"}', 1800)",
            [],
        )
        .unwrap();

        // 驗證輕量成員任務查詢不會載入 prompt
        let live_tasks = read_live_tasks_no_prompt(&conn, "tm1").unwrap();
        assert_eq!(live_tasks.len(), 1);
        assert_eq!(live_tasks[0].id, "task1");
        assert_eq!(live_tasks[0].prompt, None);

        let ver = read_cache_version(&conn, "tm1").unwrap();
        let before = load_dashboard_input_from_conn(&conn, "tm1", ver, vec![]).unwrap();
        assert_eq!(before.incidents.len(), 2);
        assert!(before.incidents.iter().all(|i| i.id != "i_old"));

        // 改 updated_at 後重算完全不影響任何指標
        conn.execute(
            "UPDATE team_tasks SET updated_at = 999999999 WHERE id = 'task1'",
            [],
        )
        .unwrap();
        let after = load_dashboard_input_from_conn(&conn, "tm1", ver, vec![]).unwrap();
        let w = sample_window(0, 10_000, BucketKind::Hour, 0);
        let j1 = serde_json::to_value(compute_dashboard(&before, &w, 10_000)).unwrap();
        let j2 = serde_json::to_value(compute_dashboard(&after, &w, 10_000)).unwrap();
        assert_eq!(j1, j2);
    }

    #[test]
    fn live_member_inputs_matches_summary_from_tasks() {
        use crate::teams::tests::{sample_member, team as sample_team};

        // 1. 覆蓋共用函式 member_live_state 的所有優先序分支。
        assert_eq!(
            member_live_state(
                CliState::Waiting,
                0,
                false,
                true,
                false,
                None,
                "running",
                false
            ),
            "quota_exhausted"
        );
        assert_eq!(
            member_live_state(
                CliState::Waiting,
                0,
                true,
                true,
                false,
                None,
                "running",
                false
            ),
            "waiting_approval"
        );
        assert_eq!(
            member_live_state(
                CliState::Unknown,
                1,
                false,
                false,
                false,
                None,
                "ended",
                false
            ),
            "waiting_approval"
        );
        assert_eq!(
            member_live_state(CliState::Busy, 0, true, true, false, None, "running", false),
            "running"
        );
        assert_eq!(
            member_live_state(CliState::Idle, 0, true, true, false, None, "running", false),
            "vacation"
        );
        assert_eq!(
            member_live_state(
                CliState::Idle,
                0,
                false,
                true,
                false,
                None,
                "running",
                false
            ),
            "quota_exhausted"
        );
        assert_eq!(
            member_live_state(
                CliState::Unknown,
                0,
                false,
                false,
                true,
                None,
                "standby",
                false
            ),
            "standby"
        );
        assert_eq!(
            member_live_state(
                CliState::Idle,
                0,
                false,
                false,
                false,
                Some("blocked"),
                "running",
                false
            ),
            "blocked"
        );
        assert_eq!(
            member_live_state(
                CliState::Idle,
                0,
                false,
                false,
                false,
                Some("done"),
                "running",
                false
            ),
            "done"
        );
        assert_eq!(
            member_live_state(
                CliState::Idle,
                0,
                false,
                false,
                false,
                None,
                "running",
                false
            ),
            "idle"
        );
        assert_eq!(
            member_live_state(
                CliState::Unknown,
                0,
                false,
                false,
                false,
                None,
                "ended",
                true
            ),
            "sleeping"
        );
        assert_eq!(
            member_live_state(
                CliState::Unknown,
                0,
                false,
                false,
                false,
                Some("done"),
                "ended",
                false
            ),
            "done"
        );
        assert_eq!(
            member_live_state(
                CliState::Unknown,
                0,
                false,
                false,
                false,
                None,
                "ended",
                false
            ),
            "ended"
        );

        // 2. 端對端比對：同一團隊分別透過 summary_from_tasks 與 live_member_inputs 計算，逐位成員結果必須完全一致。
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project_dir = dir.path().join("proj");
        std::fs::create_dir(&project_dir).unwrap();
        let mut team = sample_team("team-live-parity");
        team.project_id = state
            .store
            .add_project("測試專案", project_dir.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();

        let leader = sample_member(&team.id, "s-leader", "统筹", "leader", false, 0);
        let mut archived_deputy = sample_member(
            &team.id,
            "s-old-deputy",
            "旧代理",
            "acting_leader",
            false,
            1,
        );
        archived_deputy.agent = "codex".into();
        let mut vacationing = sample_member(&team.id, "s-vac", "休假成员", "member", false, 2);
        vacationing.vacation_since = Some(1_000);
        let mut sleeping = sample_member(&team.id, "s-sleep", "休眠成员", "member", false, 3);
        sleeping.sleeping_at = Some(2_000);
        let standby = sample_member(&team.id, "pending:standby", "待命成员", "member", false, 4);
        let done_worker = sample_member(&team.id, "s-done", "待验收成员", "member", false, 5);
        let stuck_worker = sample_member(&team.id, "s-stuck", "卡住成员", "member", false, 6);
        for m in [
            &leader,
            &archived_deputy,
            &vacationing,
            &sleeping,
            &standby,
            &done_worker,
            &stuck_worker,
        ] {
            insert_member(&state.store, m).unwrap();
        }

        {
            let db = state.store.0.lock().unwrap();
            db.execute(
                "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, prompt, status, created_at, updated_at, delivered_at, finished_at)
                 VALUES ('tk-done', ?1, 'T1', 's-done', '已完成待验收', '很长的提示词', 'done', 1000, 2000, 1200, 1900),
                        ('tk-stuck', ?1, 'T2', 's-stuck', '卡住中', '很长的提示词', 'running', 1500, 2100, 1600, NULL)",
                params![team.id],
            )
            .unwrap();
            // 讓 s-done 的任務由自己回報完成（未驗收 → turn_task 回傳該任務 → live_state="done"）
            db.execute(
                "INSERT INTO team_events (team_id, seq, kind, session_id, task_id, payload_json, created_at)
                 VALUES (?1, 1, 'task_done', 's-done', 'tk-done', '{}', 1900)",
                params![team.id],
            )
            .unwrap();
            db.execute(
                "INSERT INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at)
                 VALUES ('att-stuck', ?1, 'tk-stuck', 's-stuck', 'q1', 'assign', 'd1', 1550, 1600)",
                params![team.id],
            )
            .unwrap();
            db.execute(
                "INSERT INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, resolved_at, data)
                 VALUES ('inc-stuck', ?1, 'tk-stuck', 'att-stuck', 'noProgress', 3000, NULL,
                         '{\"id\":\"inc-stuck\",\"taskId\":\"tk-stuck\",\"attemptId\":\"att-stuck\",\"sessionId\":\"s-stuck\",\"kind\":\"noProgress\",\"since\":3000,\"evidenceLevel\":\"log\",\"deliveryState\":\"delivered\",\"reason\":\"15 分钟无进展\",\"actions\":[]}')",
                params![team.id],
            )
            .unwrap();
        }

        let snapshot = TaskSnapshot::load(&state.store, &team.id, TaskScope::Open).unwrap();
        let summary = summary_from_tasks(&state, team.clone(), &snapshot).unwrap();
        let from_summary: Vec<_> = summary
            .members
            .into_iter()
            .filter(|m| !m.leadership_seat_archived)
            .collect();
        let from_dashboard = live_member_inputs(&state, &team).unwrap();

        assert_eq!(from_dashboard.len(), from_summary.len());
        assert_eq!(from_dashboard.len(), 6, "應排除已封存的舊代理席位");
        for (dash_m, sum_m) in from_dashboard.iter().zip(from_summary.iter()) {
            assert_eq!(dash_m.session_id, sum_m.session_id);
            assert_eq!(dash_m.display_name, sum_m.display_name);
            assert_eq!(dash_m.role, sum_m.role);
            assert_eq!(dash_m.agent, sum_m.agent);
            assert_eq!(dash_m.profile, sum_m.profile);
            assert_eq!(dash_m.queued, sum_m.queue_length);
            assert_eq!(dash_m.state.live_state, sum_m.live_state);
            assert_eq!(
                serde_json::to_value(&dash_m.state.attention).unwrap(),
                serde_json::to_value(&sum_m.attention).unwrap()
            );
            assert_eq!(dash_m.state.vacation, sum_m.vacation);
            assert_eq!(dash_m.state.quota, sum_m.quota);
        }
        // 核實幾種關鍵狀態都真的測到
        let state_of = |sid: &str| {
            from_dashboard
                .iter()
                .find(|m| m.session_id == sid)
                .unwrap()
                .state
                .live_state
                .as_str()
        };
        assert_eq!(state_of("s-vac"), "vacation");
        assert_eq!(state_of("s-sleep"), "sleeping");
        assert_eq!(state_of("pending:standby"), "standby");
        assert_eq!(state_of("s-done"), "done");
        assert_eq!(state_of("s-stuck"), "ended");
    }

    #[test]
    fn open_task_view_carries_optional_requirement_and_batch_ids() {
        let now = 1_796_714_716_245u64;
        let window = ResolvedWindow {
            from: now - 7 * DAY_MS,
            to: now,
            range: "7d".into(),
            bucket: BucketKind::Day,
            zone: Zone::Fixed(8 * 3600),
            tz_minutes: 480,
            previous: Some(TimeSpan {
                from: now - 14 * DAY_MS,
                to: now - 7 * DAY_MS,
            }),
        };
        let input = DashboardInput {
            as_of_seq: 12,
            revision: 3,
            verify_config_names: vec![],
            requirements: vec![],
            batches: vec![],
            tasks: vec![
                TaskRow {
                    id: "tk-root".into(),
                    code: "T100".into(),
                    assignee_session_id: Some("s-fe".into()),
                    title: "原始需求任务".into(),
                    status: "done".into(),
                    created_at: now - 1_200_000,
                    delivered_at: Some(now - 1_100_000),
                    finished_at: Some(now - 700_000),
                    requirement_id: Some("R9".into()),
                    batch_id: Some("B4".into()),
                    rework_of: None,
                },
                TaskRow {
                    id: "tk-rework".into(),
                    code: "T103".into(),
                    assignee_session_id: Some("s-fe".into()),
                    title: "返工任务（仅带 rework_of）".into(),
                    status: "waiting_approval".into(),
                    created_at: now - 300_000,
                    delivered_at: Some(now - 250_000),
                    finished_at: None,
                    requirement_id: None,
                    batch_id: None,
                    rework_of: Some("T100".into()),
                },
                TaskRow {
                    id: "tk-classified".into(),
                    code: "T101".into(),
                    assignee_session_id: Some("s-fe".into()),
                    title: "已归类进行中任务".into(),
                    status: "running".into(),
                    created_at: now - 600_000,
                    delivered_at: Some(now - 500_000),
                    finished_at: None,
                    requirement_id: Some("R9".into()),
                    batch_id: Some("B4".into()),
                    rework_of: None,
                },
                TaskRow {
                    id: "tk-unclassified".into(),
                    code: "T102".into(),
                    assignee_session_id: Some("s-be".into()),
                    title: "未归类进行中任务".into(),
                    status: "running".into(),
                    created_at: now - 400_000,
                    delivered_at: Some(now - 300_000),
                    finished_at: None,
                    requirement_id: None,
                    batch_id: None,
                    rework_of: None,
                },
            ],
            attempts: vec![],
            events: vec![],
            verifies: vec![],
            incidents: vec![],
            task_reviews: vec![],
            member_reviews: vec![],
            members: vec![],
        };

        let out = compute_dashboard(&input, &window, now);
        let classified = out
            .progress
            .open
            .iter()
            .find(|t| t.task_id == "tk-classified")
            .expect("應包含已歸類進行中任務");
        assert_eq!(classified.requirement_id.as_deref(), Some("R9"));
        assert_eq!(classified.batch_id.as_deref(), Some("B4"));
        let classified_json = serde_json::to_value(classified).unwrap();
        assert_eq!(classified_json["requirementId"], "R9");
        assert_eq!(classified_json["batchId"], "B4");

        // 只帶 rework_of、本身未寫 requirement_id／batch_id 的返工任務，須繼承根任務的有效歸類。
        let rework = out
            .progress
            .open
            .iter()
            .find(|t| t.task_id == "tk-rework")
            .expect("應包含返工進行中任務");
        assert_eq!(rework.requirement_id.as_deref(), Some("R9"));
        assert_eq!(rework.batch_id.as_deref(), Some("B4"));
        let rework_json = serde_json::to_value(rework).unwrap();
        assert_eq!(rework_json["requirementId"], "R9");
        assert_eq!(rework_json["batchId"], "B4");

        let unclassified = out
            .progress
            .open
            .iter()
            .find(|t| t.task_id == "tk-unclassified")
            .expect("應包含未歸類進行中任務");
        assert_eq!(unclassified.requirement_id, None);
        assert_eq!(unclassified.batch_id, None);
        let unclassified_json = serde_json::to_value(unclassified).unwrap();
        assert!(unclassified_json.get("requirementId").is_none());
        assert!(unclassified_json.get("batchId").is_none());
    }
}
