//! 多 Agent 團隊協作：以群聊式時間線聚合多個標準原生會話，負責團隊建置、成員管理、
//! 任務分派／重試／轉派、訊息路由（Leader 統籌或 `@成员` 定向排隊）與增量事件廣播。

use crate::{
    approvals::Outcome,
    cmdline::Shell,
    http::{ApiError, ApiResult},
    queue::CliState,
    sessions::{Launch, LeaderControlDenial, LeaderInputAuth, Manager, Runtime},
    storage::{now, Credential, Project, SessionInfo, Store},
    transcript::{self, Status},
    AppState,
};
use anyhow::{bail, Context, Result};
use axum::{
    extract::{Extension, Path, Query, State},
    http::StatusCode,
    response::IntoResponse,
    routing::{get, post},
    Json, Router,
};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, LazyLock, Mutex, MutexGuard, TryLockError,
    },
    time::Duration,
};
use uuid::Uuid;

pub(crate) mod attempts;
pub mod dashboard;
pub mod dashboard_summary;
pub(crate) mod detail;
// 流程頁與時間線的只讀投影。
pub(crate) mod flow;
mod flow_deliveries;
mod flow_records;
mod flow_waits;
mod timeline;
pub use flow_deliveries::{cli_deliver, DeliverArgs};
pub use flow_records::{
    cli_depend_add, cli_depend_remove, cli_step_add, cli_step_set, cli_step_skip,
};
pub use flow_waits::{
    cli_gate_cancel, cli_gate_list, cli_gate_open, cli_gate_resolve, cli_wait_cancel,
    cli_wait_open, cli_wait_resolve,
};
pub mod handoff;
pub(crate) mod headers;
pub(crate) mod heartbeat;
pub(crate) mod leader_leave;
pub mod leadership;
mod notice;
mod notice_markdown;
pub(crate) mod outbox;
mod progress;
pub use progress::cli_progress;
mod quota;
pub(crate) mod replies;
mod review_report;
mod reviews;
pub mod verify;
mod watchdog;
// 團隊規則與後續工作的呼叫點。
mod admission;
pub mod member_limits;
mod process_watch;
pub mod rules;
use notice::{
    forget_notices, notice_member_task, notice_step, queue_notice, turn_task, wake_and_notify,
    Notice, NoticeKind, NoticeStep,
};

const DEDUP_WINDOW_MS: u64 = 60_000;

/// 團隊資料修訂號：任何團隊、成員、任務、時間線或成員 CLI 狀態變動即遞增，工作區事件通道據此即時推送。
/// 從啟動時的毫秒數乘以 1000 起算，隨摘要送給頁面（`TeamSummary::revision`）：後端重新啟動後只會更大，
/// 頁面照它認出手上的摘要比較新、不被晚到的舊摘要蓋掉（每毫秒變動不到 1000 次就不會倒退）。
static TEAMS_REVISION: LazyLock<AtomicU64> =
    LazyLock::new(|| AtomicU64::new(now().saturating_mul(1000)));

pub fn revision() -> u64 {
    TEAMS_REVISION.load(Ordering::SeqCst)
}

static POLLER_WAKE: LazyLock<tokio::sync::Notify> = LazyLock::new(tokio::sync::Notify::new);

fn wake_poller() {
    POLLER_WAKE.notify_one();
}

pub(crate) fn bump_revision() {
    TEAMS_REVISION.fetch_add(1, Ordering::SeqCst);
    wake_poller();
    crate::events::notify();
}

/// 每個團隊各自的鎖（原本全站共用一把，合併、啟動成員時拿著好幾秒，連不屬於
/// 團隊的會話，全站的審批都要等它）。順序一律先 `slow` 再 `write`，拿著 `write` 時不拿 `slow`。
#[derive(Default)]
struct TeamLocks {
    /// 短暫的資料讀改寫：任務代碼（T01、T02）、任務狀態、事件、審批投影、成員改指接替的會話。
    /// 拿著時不啟動 CLI、不跑 git。
    write: Mutex<()>,
    /// 會啟動 CLI 或跑 git 的操作（喚醒、派發、合併、歸檔清理）：同一團隊一次一個。自動休眠只在
    /// 拿得到時才做，不會在派發的中途結束成員。
    slow: Mutex<()>,
}

static LOCKS: LazyLock<Mutex<HashMap<String, Arc<TeamLocks>>>> = LazyLock::new(Default::default);

fn team_locks(team_id: &str) -> Arc<TeamLocks> {
    let mut locks = LOCKS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    Arc::clone(locks.entry(team_id.to_string()).or_default())
}

fn hold<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 錯誤的整串原因，外層的說明在前、用「：」接起來（「恢复成员「后端」的会话失败：会话进程已结束」）：
/// `with_context` 加的說明不蓋掉真正的原因（原本只回最外層的說明）。
fn describe(error: &anyhow::Error) -> String {
    let mut parts: Vec<String> = Vec::new();
    for cause in error.chain() {
        let text = cause.to_string();
        // 外層的說明已經寫進內層原因（`format!("…：{error}")`）時不重複。
        if !parts.last().is_some_and(|last| last.ends_with(&text)) {
            parts.push(text);
        }
    }
    parts.join("：")
}

/// 這個錯誤是伺服器自己的問題（讀寫資料庫、序列化），不是請求的問題。
fn internal(error: &anyhow::Error) -> bool {
    error
        .chain()
        .any(|cause| cause.is::<rusqlite::Error>() || cause.is::<serde_json::Error>())
}

/// 團隊接口回給頁面的錯誤：伺服器自己的問題回 500（`http.rs` 的 `log_failures` 照 5xx 記進日誌），
/// 其他是請求的問題（名稱、成員、任務狀態…）回 400。訊息寫出整串原因。
fn api_error(error: anyhow::Error) -> ApiError {
    if let Some(denial) = error.downcast_ref::<reviews::ReviewDenial>() {
        let status = if matches!(denial, reviews::ReviewDenial::MissingTeam) {
            StatusCode::NOT_FOUND
        } else {
            StatusCode::CONFLICT
        };
        return ApiError(status, denial.to_string());
    }
    if let Some(denial) = error.downcast_ref::<LeaderControlDenial>() {
        return ApiError(StatusCode::CONFLICT, denial.message().to_string());
    }
    if let Some(denial) = error.downcast_ref::<leadership::RouteUnavailable>() {
        return ApiError(StatusCode::CONFLICT, denial.to_string());
    }
    if internal(&error) {
        ApiError(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("团队数据读写失败：{}", describe(&error)),
        )
    } else {
        ApiError::bad(describe(&error))
    }
}

/// 在背景執行緒做一件團隊的事（讀寫資料庫、啟動 CLI、跑 git），錯誤照 `api_error` 分類；背景工作
/// 本身中止（panic）是伺服器的問題，回 500。
async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T> + Send + 'static,
) -> ApiResult<T> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| {
            ApiError(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("团队操作意外中止：{error}"),
            )
        })?
        .map_err(api_error)
}

/// 時間線一次給多少筆：打開團隊時給最新的這麼多筆，往前翻、增量讀取也是一頁這麼多。
pub const EVENT_PAGE: usize = 200;

const NAME_MAX_CHARS: usize = 60;
const MESSAGE_MAX_CHARS: usize = 8000;
const MAX_MEMBERS: usize = 12;
pub const DEFAULT_IDLE_SLEEP_MINUTES: u32 = 10;
const MAX_IDLE_SLEEP_MINUTES: u32 = 1440;
const PENDING_PREFIX: &str = "pending:";

pub fn is_pending_session(session_id: &str) -> bool {
    session_id.starts_with(PENDING_PREFIX)
}

/// 從單一會話升級成團隊：一次一個（檢查「已在團隊裡」與建立之間不讓另一次插進來）。
static UPGRADE: Mutex<()> = Mutex::new(());

fn new_pending_session_id() -> String {
    format!("{PENDING_PREFIX}{}", Uuid::new_v4())
}

fn clamp_idle_sleep(minutes: u32) -> u32 {
    minutes.min(MAX_IDLE_SLEEP_MINUTES)
}

fn validate_name(raw: &str, label: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().count() > NAME_MAX_CHARS {
        bail!("请输入 1–{NAME_MAX_CHARS} 字的{label}");
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("{label}不能包含换行");
    }
    Ok(trimmed.to_string())
}

/// 成員名稱比對時的寫法：去掉頭尾空白、不分大小寫（`Dev` 與 ` dev ` 算同一個名稱）。
fn name_key(name: &str) -> String {
    name.trim().to_lowercase()
}

/// 跟已有的名稱不重複的成員名稱：重複時接上「 2」「 3」…（從單一會話升級時，子會話的標題可能相同）。
fn unique_name(base: &str, taken: &mut HashSet<String>) -> String {
    let mut name = base.to_string();
    let mut n = 2;
    while !taken.insert(name_key(&name)) {
        name = format!("{base} {n}");
        n += 1;
    }
    name
}

/// 會話標題當成名稱用：換行與連續空白改成一個空白，超過 `max` 字時截短、結尾寫「…」。
fn flat_title(title: &str, max: usize) -> String {
    let flat = title.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= max {
        return flat;
    }
    let mut clipped: String = flat.chars().take(max - 1).collect();
    clipped.truncate(clipped.trim_end().len());
    clipped.push('…');
    clipped
}

/// 成員的 worktree 名稱：`team-<團隊前 6 碼>-m<序號>`，名稱裡有英數時接在後面（`team-abcdef-m2-frontend-lead`）。
/// 序號是成員在團隊裡的排序加一（`sort_order` 在團隊裡不重複，移除後再加入的成員拿新的）：名稱的 slug 相同
/// （`Dev 1` 與 `Dev-1`）、都是中文名稱也不會撞（原本只有 slug，撞名時成員啟動不了）。
/// 舊的 worktree 還在（成員的會話被刪掉後重新啟動）時由 `worktree::free_name` 改用下一個。
fn worktree_name(team_id: &str, display_name: &str, index: usize) -> String {
    let mut slug = String::new();
    for ch in display_name.chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch.to_ascii_lowercase());
        } else if !slug.is_empty() && !slug.ends_with('-') {
            slug.push('-');
        }
    }
    let slug: String = slug.chars().take(20).collect();
    let slug = slug.trim_matches('-');
    let short_team: String = team_id
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .take(6)
        .collect();
    let base = format!("team-{short_team}-m{}", index + 1);
    if slug.is_empty() {
        base
    } else {
        format!("{base}-{slug}")
    }
}

pub const DEFAULT_REWORK_LIMIT: u32 = 3;
pub const MIN_REWORK_LIMIT: u32 = 1;
pub const MAX_REWORK_LIMIT: u32 = 10;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamRecord {
    pub id: String,
    pub name: String,
    pub project_id: String,
    pub auto_worktree: bool,
    #[serde(default = "default_idle_sleep")]
    pub idle_sleep_minutes: u32,
    /// 成員做完一輪、任務暫停時自動通知統籌（團隊設定的「成员完成后通知统筹」，預設打開；見 `queue_notice`）。
    #[serde(default = "default_true")]
    pub notify_leader: bool,
    #[serde(default)]
    pub require_plan_approval: bool,
    #[serde(default = "default_rework_limit")]
    pub rework_limit: u32,
    #[serde(default)]
    pub watchdog_profile: watchdog::Profile,
    pub status: String,
    pub created_at: u64,
    pub updated_at: u64,
}

fn default_idle_sleep() -> u32 {
    DEFAULT_IDLE_SLEEP_MINUTES
}

fn default_rework_limit() -> u32 {
    DEFAULT_REWORK_LIMIT
}

fn validate_rework_limit(raw: i64) -> Result<u32> {
    if !(MIN_REWORK_LIMIT as i64..=MAX_REWORK_LIMIT as i64).contains(&raw) {
        bail!("返工次数上限须为 {MIN_REWORK_LIMIT} 至 {MAX_REWORK_LIMIT} 之间的整数");
    }
    Ok(raw as u32)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberVacation {
    pub since: u64,
    pub until: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamMemberRecord {
    pub team_id: String,
    pub session_id: String,
    pub display_name: String,
    pub role: String,
    pub use_worktree: bool,
    pub sort_order: i64,
    #[serde(default = "default_agent")]
    pub agent: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default)]
    pub role_prompt: Option<String>,
    #[serde(default)]
    pub sleeping_at: Option<u64>,
    #[serde(default)]
    pub vacation_since: Option<u64>,
    #[serde(default)]
    pub vacation_until: Option<u64>,
    #[serde(default)]
    pub color_index: Option<u8>,
}

impl TeamMemberRecord {
    pub fn on_vacation(&self) -> bool {
        self.vacation_since.is_some()
    }

    pub fn vacation(&self) -> Option<MemberVacation> {
        self.vacation_since.map(|since| MemberVacation {
            since,
            until: self.vacation_until,
        })
    }
}

fn default_agent() -> String {
    "claude".to_string()
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamTask {
    pub delivered_at: Option<u64>,
    pub finished_at: Option<u64>,
    pub id: String,
    pub team_id: String,
    pub code: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assignee_session_id: Option<String>,
    pub title: String,
    #[serde(default)]
    pub prompt: Option<String>,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_branch: Option<String>,
    #[serde(default)]
    pub requirement_id: Option<String>,
    #[serde(default)]
    pub batch_id: Option<String>,
    #[serde(default)]
    pub rework_of: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub notify_progress: bool,
    #[serde(default)]
    pub latest_review_result: Option<dashboard::TaskReviewResult>,
    pub created_at: u64,
    pub updated_at: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamEvent {
    pub seq: i64,
    pub team_id: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
    pub payload: Value,
    pub created_at: u64,
}

const LATEST_REPLY_MAX_CHARS: usize = 400;

/// 成員最近一則助理回覆的快取預覽（保留換行與 Markdown，最多 400 字）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberLatestReply {
    pub text: String,
    pub at: u64,
}

impl MemberLatestReply {
    fn from_status(entry: &MemberStatus) -> Option<Self> {
        let (_, raw, at) = entry.latest_reply.as_ref()?;
        Some(Self {
            text: raw.chars().take(LATEST_REPLY_MAX_CHARS).collect(),
            at: *at,
        })
    }
}

/// 成員即時檢視：結合資料庫成員設定與原生會話此刻的執行狀態。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamMemberView {
    pub session_id: String,
    pub display_name: String,
    pub role: String,
    pub leadership_seat: Option<&'static str>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub leadership_seat_archived: bool,
    pub is_effective_leader: bool,
    pub use_worktree: bool,
    pub sort_order: i64,
    pub color_index: Option<u8>,
    pub agent: String,
    pub args: Vec<String>,
    pub profile: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    pub role_prompt: Option<String>,
    pub cli_status: Option<Status>,
    pub quota: Option<quota::MemberQuota>,
    pub activity: Option<replies::Activity>,
    pub latest_reply: Option<MemberLatestReply>,
    pub vacation: Option<MemberVacation>,
    #[serde(flatten)]
    pub reviews: reviews::MemberReviews,
    pub status: String,
    pub live_state: String,
    pub pending_approvals: usize,
    pub attention: Option<watchdog::Attention>,
    pub queue_length: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_title: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamStats {
    pub pending_items: usize,
    pub flow_pending_count: usize,
    pub attention_count: usize,
    pub attention_tasks: usize,
    pub verify_running: usize,
    pub verify_queued: usize,
    pub total_tasks: usize,
    pub done_tasks: usize,
    pub running_members: usize,
    pub waiting_approvals: usize,
    pub blocked_tasks: usize,
    /// 還有東西沒進 base 的成員分支（有還沒合併的提交或沒提交的改動）：背景定時用 git 算，摘要只讀算好的
    /// （見 `UNMERGED`）。
    pub unmerged_branches: usize,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamSummary {
    #[serde(flatten)]
    pub leadership: leadership::View,
    pub id: String,
    pub name: String,
    pub project_id: String,
    pub auto_worktree: bool,
    pub idle_sleep_minutes: u32,
    pub notify_leader: bool,
    pub require_plan_approval: bool,
    pub rework_limit: u32,
    pub watchdog_profile: watchdog::Profile,
    pub watchdog: watchdog::Summary,
    pub status: String,
    pub created_at: u64,
    pub updated_at: u64,
    pub members: Vec<TeamMemberView>,
    pub requirements: Vec<dashboard::TeamRequirement>,
    pub batches: Vec<dashboard::TeamBatch>,
    pub stats: TeamStats,
    pub last_seq: i64,
    /// 沿用驗證未寫時間線時，讓這個團隊的工作膠囊更新清單。
    pub verify_request_revision: u64,
    /// 建這份摘要時的修訂號（見 `TEAMS_REVISION`）：頁面照它判斷兩份摘要哪一份比較新。
    pub revision: u64,
    /// 存著的團隊規則；舊團隊（沒存過）是 `null`，頁面照它顯示「当前团队沿用默认规则」。
    pub rules: Option<rules::TeamRules>,
    /// 生效的規則：沒存過時是 `legacy()`，`@default` 換成專案實際的預設分支。
    pub effective_rules: rules::TeamRules,
    pub rules_version: u64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamDetail {
    #[serde(flatten)]
    pub summary: TeamSummary,
    pub tasks: Vec<Value>,
    pub events: Vec<TeamEvent>,
    /// 這一頁之前還有更早的事件（打開團隊、往前翻時）：頁面帶 `beforeSeq` 接著往前讀。
    pub has_older: bool,
    /// 增量讀取（`afterSeq`）拿滿一頁、後面還有：頁面接著從這一頁最後一筆往後讀。
    pub has_more: bool,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateMemberSpec {
    pub display_name: String,
    pub agent: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub profile: Option<String>,
    #[serde(default)]
    pub context_window: Option<u64>,
    #[serde(default)]
    pub role_prompt: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default = "default_true")]
    pub use_worktree: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateTeamRequest {
    #[serde(default, deserialize_with = "watchdog::present")]
    pub watchdog_profile: Option<Value>,
    pub project_id: String,
    pub name: String,
    #[serde(default = "default_true")]
    pub auto_worktree: bool,
    #[serde(default)]
    pub idle_sleep_minutes: Option<u32>,
    #[serde(default = "default_true")]
    pub notify_leader: bool,
    #[serde(default)]
    pub require_plan_approval: bool,
    #[serde(default)]
    pub rework_limit: Option<i64>,
    pub members: Vec<CreateMemberSpec>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FromSessionRequest {
    #[serde(default)]
    pub name: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateTeamRequest {
    #[serde(default, deserialize_with = "watchdog::present")]
    pub watchdog_profile: Option<Value>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub auto_worktree: Option<bool>,
    #[serde(default)]
    pub idle_sleep_minutes: Option<u32>,
    #[serde(default)]
    pub notify_leader: Option<bool>,
    #[serde(default)]
    pub require_plan_approval: Option<bool>,
    #[serde(default)]
    pub rework_limit: Option<i64>,
    #[serde(default)]
    pub archived: Option<bool>,
    #[serde(default)]
    pub terminate_sessions: bool,
    #[serde(default)]
    pub cleanup_merged_worktrees: bool,
    /// 整份團隊規則；只有使用者能經這條路由改。
    #[serde(default)]
    pub rules: Option<Value>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SendMessageRequest {
    pub text: String,
    #[serde(default)]
    pub target_session_id: Option<String>,
    /// 發送頁面的非公開串流識別碼（與串流 `auth.page` 相同）。
    #[serde(default)]
    pub page: Option<String>,
    /// 發送裝置的非公開安裝識別碼（與串流 `auth.ownerKey` 相同）。
    #[serde(default)]
    pub owner_key: Option<String>,
}

fn deserialize_after_list<'de, D>(deserializer: D) -> std::result::Result<Vec<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum AfterValue {
        None,
        One(String),
        Many(Vec<String>),
    }
    match Option::<AfterValue>::deserialize(deserializer)? {
        None | Some(AfterValue::None) => Ok(Vec::new()),
        Some(AfterValue::One(one)) => {
            if one.trim().is_empty() {
                Ok(Vec::new())
            } else {
                Ok(vec![one])
            }
        }
        Some(AfterValue::Many(many)) => Ok(many),
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssignTaskRequest {
    #[serde(default)]
    pub task: Option<String>,
    #[serde(default)]
    pub now: bool,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub assignee_session_id: String,
    #[serde(default)]
    pub prompt: Option<String>,
    #[serde(default)]
    pub requirement_id: Option<String>,
    #[serde(default)]
    pub batch_id: Option<String>,
    #[serde(default)]
    pub rework_of: Option<String>,
    /// 階段、原名、要接上的計畫步驟、審查對象、下一步提示與同需求已完成前置任務（`teams/flow_records.rs`）。
    #[serde(default)]
    pub stage: Option<String>,
    #[serde(default)]
    pub stage_name: Option<String>,
    #[serde(default)]
    pub step: Option<String>,
    #[serde(default)]
    pub review_of: Option<String>,
    #[serde(default, alias = "nextHint")]
    pub next: Option<String>,
    #[serde(default, deserialize_with = "deserialize_after_list")]
    pub after: Vec<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReassignTaskRequest {
    pub assignee_session_id: String,
    #[serde(default)]
    pub note: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DetailQuery {
    /// 只要這個序號之後的事件（增量讀取）。
    #[serde(default)]
    pub after_seq: Option<i64>,
    /// 只要這個序號之前的事件（往前翻頁）；有 `afterSeq` 時不看。
    #[serde(default)]
    pub before_seq: Option<i64>,
    /// `1`：頁面看得懂精簡的詳情（見 `detail.rs`）。沒帶的是舊頁面，照舊給完整的任務、角色說明與評價。
    #[serde(default)]
    pub slim: Option<String>,
    /// 上次拿到的任務版本標記（`tasksRev`）：只回跟那一份不同的任務。
    #[serde(default)]
    pub tasks_rev: Option<String>,
    /// `1`：只要這一頁事件，不附摘要與任務（成員會話頁、往前翻頁）。
    #[serde(default)]
    pub events_only: Option<String>,
    /// 只要這一種事件；只在 `eventsOnly=1` 時有效。
    #[serde(default)]
    pub kind: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReportUpdateRequest {
    pub session_id: String,
    #[serde(default)]
    pub task_id: Option<String>,
    pub summary: String,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub waiting_on: Option<String>,
    pub page: Option<String>,
    pub owner_key: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergeTeamRequest {
    #[serde(default)]
    pub session_ids: Vec<String>,
    #[serde(default)]
    pub mode: Option<crate::worktree::Mode>,
    /// 合併前先提交 worktree 裡沒提交的改動：使用者明確選了才做，工作中、等你處理的成員跳過。預設不提交
    /// （原本預設提交，可能把做到一半的改動、沒被忽略的 `.env`、建置產物合進去）。
    #[serde(default)]
    pub commit_dirty: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamBranchChange {
    pub session_id: String,
    pub display_name: String,
    pub agent: String,
    pub branch: String,
    pub base: String,
    pub ahead: u32,
    /// worktree 裡沒提交的改動（檔案數）：預設的合併不帶這些，頁面在「分支改动」裡標出來。
    pub dirty_count: u32,
    pub merged: bool,
    pub files: Vec<String>,
    /// 成員此刻在工作或等你處理：選了「先提交」時合併會跳過它。
    pub working: bool,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ConflictParticipant {
    pub session_id: String,
    pub display_name: String,
    pub branch: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TeamFileConflict {
    pub file: String,
    pub members: Vec<ConflictParticipant>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamChangesReport {
    pub team_id: String,
    pub branches: Vec<TeamBranchChange>,
    pub conflicts: Vec<TeamFileConflict>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchMergeOutcome {
    pub session_id: String,
    pub display_name: String,
    pub branch: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commit: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commits: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// 選了「先提交」、但成員正在工作或等你處理：沒提交也沒合併。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub skipped: bool,
    /// 合併前替你提交了 worktree 裡沒提交的改動。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub auto_committed: bool,
    /// 沒選「先提交」：worktree 裡還有這麼多沒提交的改動，沒合併進去。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uncommitted: Option<u32>,
}

impl BranchMergeOutcome {
    fn failed(member: &TeamMemberRecord, branch: &str, error: String) -> Self {
        Self {
            session_id: member.session_id.clone(),
            display_name: member.display_name.clone(),
            branch: branch.to_string(),
            ok: false,
            commit: None,
            commits: None,
            error: Some(error),
            skipped: false,
            auto_committed: false,
            uncommitted: None,
        }
    }
}

/// 歸檔時結束會話、清理 worktree 的結果（`PATCH /teams/{id}` 的 `archive`）。
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveReport {
    /// 結束了這些成員的會話（名稱）。
    pub terminated: Vec<String>,
    /// 等了還沒結束的成員（程序可能還在寫檔，它的 worktree 不清理）。
    pub still_running: Vec<String>,
    /// 刪掉的 worktree（連同分支）。
    pub cleaned: Vec<CleanupItem>,
    /// 沒清理的 worktree 與原因。
    pub skipped: Vec<CleanupItem>,
}

/// 一個成員的 worktree 清理了沒有。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CleanupItem {
    pub session_id: String,
    pub display_name: String,
    pub branch: String,
    /// 沒清理的原因：`running`（用它的 CLI 還在跑）、`dirty`（有沒提交的改動）、`unmerged`（有還沒合併的
    /// 提交）、`failed`（刪除失敗，見 `message`）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// 「「A」、「B」」：時間線上列出成員。
fn quoted(names: impl IntoIterator<Item = impl AsRef<str>>) -> String {
    names
        .into_iter()
        .map(|name| format!("「{}」", name.as_ref()))
        .collect::<Vec<_>>()
        .join("、")
}

impl ArchiveReport {
    /// 因為這些原因沒清理的成員（名稱）。
    fn skipped_for(&self, reasons: &[&str]) -> Vec<&str> {
        self.skipped
            .iter()
            .filter(|item| item.reason.is_some_and(|reason| reasons.contains(&reason)))
            .map(|item| item.display_name.as_str())
            .collect()
    }

    /// 寫在時間線上的那一句；什麼都沒做時是 None。
    fn text(&self) -> Option<String> {
        let mut parts = Vec::new();
        if !self.terminated.is_empty() {
            parts.push(format!("已结束 {} 名成员的会话", self.terminated.len()));
        }
        if !self.still_running.is_empty() {
            parts.push(format!("{}的会话尚未结束", quoted(&self.still_running)));
        }
        if !self.cleaned.is_empty() {
            parts.push(format!(
                "已删除 {} 个已合并的 worktree 及其分支",
                self.cleaned.len()
            ));
        }
        let running = self.skipped_for(&["running"]);
        if !running.is_empty() {
            parts.push(format!(
                "{}的 CLI 仍在运行，worktree 未清理",
                quoted(running)
            ));
        }
        let kept = self.skipped_for(&["dirty", "unmerged"]);
        if !kept.is_empty() {
            parts.push(format!(
                "{}的分支尚未合并或有未提交的改动，已保留",
                quoted(kept)
            ));
        }
        let failed = self.skipped_for(&["failed"]);
        if !failed.is_empty() {
            parts.push(format!("{}的 worktree 未能删除", quoted(failed)));
        }
        (!parts.is_empty()).then(|| format!("归档时{}", parts.join("；")))
    }
}

/// `PATCH /teams/{id}` 的回覆：團隊摘要，歸檔時另帶結束會話、清理 worktree 的結果。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateTeamReply {
    #[serde(flatten)]
    pub summary: TeamSummary,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub archive: Option<ArchiveReport>,
}

/// 註冊全部團隊協作 REST 路由。
pub fn router() -> Router<Arc<AppState>> {
    // 記下這個後端啟動的時間：之前留下、還沒收場的審批卡在第一次輪詢時標成已失效。
    LazyLock::force(&BOOTED_AT);
    Router::new()
        .merge(leader_leave::router())
        .route("/teams", get(list_teams).post(create_team))
        .route("/teams/from-session/{session_id}", post(from_session))
        .route("/teams/{id}", get(team_detail).patch(update_team))
        .route("/teams/{id}/dashboard", get(dashboard_summary::dashboard))
        .route("/teams/{id}/flow", get(flow::flow))
        .route("/teams/{id}/timeline", get(timeline::timeline))
        .route(
            "/teams/{id}/waits/{wid}/resolve",
            post(flow_waits::resolve_http),
        )
        .route(
            "/teams/{id}/dashboard/usage",
            get(dashboard_summary::dashboard_usage),
        )
        .route("/teams/{id}/members", post(add_member))
        .route(
            "/teams/{id}/members/{session_id}",
            get(detail::member_profile)
                .delete(remove_member)
                .patch(update_member),
        )
        .route("/teams/{id}/members/{session_id}/wake", post(wake_member))
        .route(
            "/teams/{id}/members/{session_id}/vacation",
            post(set_member_vacation).delete(clear_member_vacation),
        )
        .route(
            "/teams/{id}/members/{session_id}/interrupt",
            post(interrupt_member_turn),
        )
        .route("/teams/{id}/messages", post(send_message))
        .route("/teams/{id}/reviews", get(reviews::list))
        .route("/teams/{id}/reviews/request", post(reviews::request))
        .route(
            "/teams/{id}/reviews/request-leader",
            post(reviews::request_leader),
        )
        .route("/teams/{id}/reviews/interview", post(reviews::interview))
        .route("/teams/{id}/verify", get(verify::list).post(verify::submit))
        .route("/teams/{id}/verify/{job}/log", get(verify::log))
        .route(
            "/teams/{id}/tasks",
            get(detail::ended_tasks).post(assign_task),
        )
        .route("/teams/{id}/tasks/{task_id}", get(detail::task_detail))
        .route("/teams/{id}/tasks/{task_id}/retry", post(retry_task))
        .route("/teams/{id}/tasks/{task_id}/reassign", post(reassign_task))
        .route("/teams/{id}/tasks/{task_id}/stop", post(stop_task))
        .route("/teams/{id}/tasks/{task_id}/cancel", post(cancel_task))
        .route(
            "/teams/{id}/tasks/{task_id}/watchdog/resend",
            post(watchdog::resend),
        )
        .route(
            "/teams/{id}/tasks/{task_id}/watchdog/remind",
            post(watchdog::remind),
        )
        .route(
            "/teams/{id}/tasks/{task_id}/watchdog/reassign",
            post(watchdog::reassign),
        )
        .route(
            "/teams/{id}/tasks/{task_id}/watchdog/last-reply",
            get(watchdog::last_reply),
        )
        .route("/teams/{id}/report", post(report_update))
        .route("/teams/{id}/changes", get(team_changes))
        .route("/teams/{id}/merge", post(merge_team))
}

// ---------------------------------------------------------------------------------------------------------------------
// 資料庫讀寫原語（高內聚、可直接進行單元測試）

fn insert_team(store: &Store, team: &TeamRecord) -> Result<()> {
    let conn = store.0.lock().unwrap();
    conn.execute(
        "INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at, notify_leader, watchdog_profile, require_plan_approval, rework_limit)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
        params![
            team.id,
            team.name,
            team.project_id,
            if team.auto_worktree { 1 } else { 0 },
            team.idle_sleep_minutes as i64,
            team.status,
            team.created_at as i64,
            team.updated_at as i64,
            i64::from(team.notify_leader),
            team.watchdog_profile.as_str(),
            i64::from(team.require_plan_approval),
            team.rework_limit as i64,
        ],
    )?;
    Ok(())
}

fn insert_member(store: &Store, member: &TeamMemberRecord) -> Result<()> {
    let args_json = serde_json::to_string(&member.args).unwrap_or_else(|_| "[]".to_string());
    let conn = store.0.lock().unwrap();
    let color_index: Option<u8> = if leadership::is_leadership_seat(&member.role) {
        None
    } else {
        match member
            .color_index
            .filter(|&idx| (idx as usize) < crate::storage::MEMBER_COLOR_COUNT)
        {
            Some(idx) => Some(idx),
            None => Some(crate::storage::next_team_member_color_index(
                &conn,
                &member.team_id,
            )?),
        }
    };
    conn.execute(
        "INSERT INTO team_members (team_id, session_id, display_name, role, use_worktree, sort_order, agent, args_json, profile, sleeping_at, joined_at, role_prompt, vacation_since, vacation_until, color_index, context_window)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
        params![
            member.team_id,
            member.session_id,
            member.display_name,
            member.role,
            if member.use_worktree { 1 } else { 0 },
            member.sort_order,
            member.agent,
            args_json,
            member.profile,
            member.sleeping_at.map(|v| v as i64),
            now(),
            member.role_prompt,
            member.vacation_since.map(|v| v as i64),
            member.vacation_until.map(|v| v as i64),
            color_index.map(i64::from),
            member.context_window.map(|v| v as i64),
        ],
    )?;
    Ok(())
}

/// 首次按需喚醒或從休眠恢復會話後，原子將成員、任務與歷史事件的 `session_id` 指向新的執行會話 ID。
fn replace_member_session(
    store: &Store,
    team_id: &str,
    old_session_id: &str,
    new_session_id: &str,
) -> Result<()> {
    // 接替可能改過模型或配置；同步保存新會話的設定，之後刪除再延遲啟動也沿用它。
    let replacement = (!is_pending_session(old_session_id))
        .then(|| store.session(new_session_id).ok())
        .flatten();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    tx.execute(
        "UPDATE team_members SET session_id = ?1, sleeping_at = NULL
         WHERE team_id = ?2 AND session_id = ?3",
        params![new_session_id, team_id, old_session_id],
    )?;
    leadership::replace_session(&tx, team_id, old_session_id, new_session_id)?;
    if let Some(info) = replacement.as_ref() {
        // 成員設定不能帶舊對話 ID 或 Tap-Code hook：刪除會話後啟動的是新對話，交給 CLI 介面清除恢復參數。
        let args = crate::sessions::reconnect::resume_args(
            &info.agent,
            &info.args,
            None,
            &crate::sessions::reconnect::Last::default(),
        );
        tx.execute(
            "UPDATE team_members SET agent = ?1, args_json = ?2, profile = ?3, context_window = ?4
             WHERE team_id = ?5 AND session_id = ?6",
            params![
                info.agent,
                serde_json::to_string(&args)?,
                info.profile,
                info.context_window.map(|v| v as i64),
                team_id,
                new_session_id
            ],
        )?;
    }
    tx.execute(
        "UPDATE team_tasks SET assignee_session_id = ?1
         WHERE team_id = ?2 AND assignee_session_id = ?3",
        params![new_session_id, team_id, old_session_id],
    )?;
    tx.execute(
        "UPDATE team_events SET session_id = ?1
         WHERE team_id = ?2 AND session_id = ?3",
        params![new_session_id, team_id, old_session_id],
    )?;
    reviews::replace_member(&tx, team_id, old_session_id, new_session_id)?;
    dashboard::replace_reviewer(&tx, team_id, old_session_id, new_session_id)?;
    flow_records::replace_session(&tx, team_id, old_session_id, new_session_id)?;
    outbox::replace_leader(
        &tx,
        team_id,
        old_session_id,
        new_session_id,
        replacement
            .as_ref()
            .and_then(|info| info.agent_session_id.as_deref()),
    )?;
    attempts::replace_session(
        &tx,
        team_id,
        old_session_id,
        new_session_id,
        replacement
            .as_ref()
            .and_then(|info| info.agent_session_id.as_deref()),
    )?;
    tx.commit()?;
    drop(conn);
    notice::replace_session(team_id, old_session_id, new_session_id);
    admission::rename_member(store, team_id, old_session_id, new_session_id);
    Ok(())
}

fn set_member_sleeping(
    store: &Store,
    team_id: &str,
    session_id: &str,
    sleeping_at: Option<u64>,
) -> Result<()> {
    let conn = store.0.lock().unwrap();
    conn.execute(
        "UPDATE team_members SET sleeping_at = ?1 WHERE team_id = ?2 AND session_id = ?3",
        params![sleeping_at.map(|v| v as i64), team_id, session_id],
    )?;
    Ok(())
}

fn set_member_vacation_db(
    store: &Store,
    team_id: &str,
    session_id: &str,
    since: Option<u64>,
    until: Option<u64>,
) -> Result<()> {
    let conn = store.0.lock().unwrap();
    conn.execute(
        "UPDATE team_members SET vacation_since = ?1, vacation_until = ?2 WHERE team_id = ?3 AND session_id = ?4",
        params![
            since.map(|v| v as i64),
            until.map(|v| v as i64),
            team_id,
            session_id,
        ],
    )?;
    Ok(())
}

fn format_utc_iso(ms: u64) -> String {
    let secs = (ms / 1000).min(i64::MAX as u64) as i64;
    jiff::Timestamp::from_second(secs)
        .map(|ts| ts.to_string())
        .unwrap_or_else(|_| ms.to_string())
}

fn vacation_status_text(until: Option<u64>) -> String {
    match until {
        Some(until) => format!("休假中（至 {} 回归）", format_utc_iso(until)),
        None => "休假中（需手动销假）".to_string(),
    }
}

fn ensure_not_on_vacation(member: &TeamMemberRecord) -> Result<()> {
    anyhow::ensure!(member.role != "acting_leader", "不能向临时统筹分派成员任务");
    if member.on_vacation() {
        bail!(
            "成员「{}」{}，请改派其他成员",
            member.display_name,
            vacation_status_text(member.vacation_until)
        );
    }
    Ok(())
}

fn paused_tasks_text(tasks: &[TeamTask]) -> String {
    tasks
        .iter()
        .map(|task| format!("{}「{}」", task.code, task.title))
        .collect::<Vec<_>>()
        .join("、")
}

/// 查詢成員已擱置（仍在待開始狀態且已從執行中佇列移出）的任務，按原本排隊順序排列。
fn parked_pending_tasks(store: &Store, team_id: &str, session_id: &str) -> Result<Vec<TeamTask>> {
    let conn = store.0.lock().unwrap();
    let mut latest_reviews = dashboard::latest_task_reviews(&conn, team_id)?;
    let mut stmt = conn.prepare(
        "SELECT id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, prompt, finished_at, requirement_id, batch_id, rework_of, notify_progress
         FROM team_tasks
         WHERE team_id = ?1 AND assignee_session_id = ?2 AND status = 'pending' AND queue_id IS NULL
         ORDER BY created_at ASC, rowid ASC",
    )?;
    let mut rows = stmt
        .query_map(params![team_id, session_id], |row| {
            Ok(TeamTask {
                delivered_at: row.get::<_, Option<i64>>(9)?.map(|at| at as u64),
                finished_at: row.get::<_, Option<i64>>(11)?.map(|at| at as u64),
                id: row.get(0)?,
                team_id: row.get(1)?,
                code: row.get(2)?,
                assignee_session_id: row.get(3)?,
                title: row.get(4)?,
                prompt: row.get(10)?,
                status: row.get(5)?,
                worktree_branch: row.get(6)?,
                requirement_id: row.get(12)?,
                batch_id: row.get(13)?,
                rework_of: row.get(14)?,
                notify_progress: row.get::<_, i64>(15)? != 0,
                latest_review_result: None,
                created_at: row.get::<_, i64>(7)? as u64,
                updated_at: row.get::<_, i64>(8)? as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for task in &mut rows {
        task.latest_review_result = latest_reviews.remove(&task.id);
    }
    Ok(rows)
}

fn parked_pending_counts(store: &Store, team_id: &str) -> HashMap<String, usize> {
    let conn = store.0.lock().unwrap();
    let Ok(mut stmt) = conn.prepare(
        "SELECT assignee_session_id, COUNT(*)
         FROM team_tasks
         WHERE team_id = ?1 AND assignee_session_id IS NOT NULL AND status = 'pending' AND queue_id IS NULL
         GROUP BY assignee_session_id",
    ) else {
        return HashMap::new();
    };
    let counts = stmt
        .query_map(params![team_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?.max(0) as usize,
            ))
        })
        .into_iter()
        .flatten()
        .flatten()
        .collect();
    counts
}

/// 開始休假時將成員尚未送出的排隊任務從即時佇列移出並保留在 `team_tasks`（`queue_id = NULL`），
/// 防止本輪結束時被自動送出或休眠時被標成失敗；正在傳送中的項目不打斷。呼叫時持有團隊的 `write`。
fn park_member_pending_tasks(
    store: &Store,
    sessions: &Manager,
    team_id: &str,
    session_id: &str,
) -> Result<Vec<TeamTask>> {
    let pending: Vec<(TeamTask, Option<String>)> = {
        let conn = store.0.lock().unwrap();
        let mut latest_reviews = dashboard::latest_task_reviews(&conn, team_id)?;
        let mut stmt = conn.prepare(
            "SELECT id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, prompt, finished_at, queue_id, requirement_id, batch_id, rework_of, notify_progress
             FROM team_tasks
             WHERE team_id = ?1 AND assignee_session_id = ?2 AND status = 'pending'
             ORDER BY created_at ASC, rowid ASC",
        )?;
        let mut rows = stmt
            .query_map(params![team_id, session_id], |row| {
                Ok((
                    TeamTask {
                        delivered_at: row.get::<_, Option<i64>>(9)?.map(|at| at as u64),
                        finished_at: row.get::<_, Option<i64>>(11)?.map(|at| at as u64),
                        id: row.get(0)?,
                        team_id: row.get(1)?,
                        code: row.get(2)?,
                        assignee_session_id: row.get(3)?,
                        title: row.get(4)?,
                        prompt: row.get(10)?,
                        status: row.get(5)?,
                        worktree_branch: row.get(6)?,
                        requirement_id: row.get(13)?,
                        batch_id: row.get(14)?,
                        rework_of: row.get(15)?,
                        notify_progress: row.get::<_, i64>(16)? != 0,
                        latest_review_result: None,
                        created_at: row.get::<_, i64>(7)? as u64,
                        updated_at: row.get::<_, i64>(8)? as u64,
                    },
                    row.get::<_, Option<String>>(12)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (task, _) in &mut rows {
            task.latest_review_result = latest_reviews.remove(&task.id);
        }
        rows
    };
    if pending.is_empty() {
        return Ok(Vec::new());
    }
    let runtime = sessions.live.lock().unwrap().get(session_id).cloned();
    let mut paused = Vec::new();
    for (task, queue_id) in pending {
        let mut sending = false;
        if let (Some(rt), Some(qid)) = (&runtime, queue_id.as_deref()) {
            let mut queue = rt.queue.lock().unwrap();
            if let Some(entry) = queue.items().iter().find(|entry| entry.id == qid) {
                if entry.state == crate::queue::Delivery::Sending {
                    sending = true;
                } else {
                    let _ = queue.remove(qid);
                    rt.touch();
                }
            }
        }
        if sending {
            continue;
        }
        if queue_id.is_some() {
            store.0.lock().unwrap().execute(
                "UPDATE team_tasks SET queue_id = NULL WHERE id = ?1",
                params![task.id],
            )?;
        }
        paused.push(task);
    }
    Ok(paused)
}

fn append_event(
    store: &Store,
    team_id: &str,
    kind: &str,
    session_id: Option<&str>,
    task_id: Option<&str>,
    payload: Value,
) -> Result<TeamEvent> {
    insert_event(
        &store.0.lock().unwrap(),
        team_id,
        kind,
        session_id,
        task_id,
        payload,
    )
}

fn insert_event(
    conn: &rusqlite::Connection,
    team_id: &str,
    kind: &str,
    session_id: Option<&str>,
    task_id: Option<&str>,
    payload: Value,
) -> Result<TeamEvent> {
    let at = now();
    let payload_json = serde_json::to_string(&payload)?;
    conn.execute(
        "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![team_id, kind, session_id, task_id, payload_json, at as i64],
    )?;
    let seq = conn.last_insert_rowid();
    conn.execute(
        "UPDATE teams SET updated_at = ?1 WHERE id = ?2",
        params![at as i64, team_id],
    )?;
    Ok(TeamEvent {
        seq,
        team_id: team_id.to_string(),
        kind: kind.to_string(),
        session_id: session_id.map(str::to_string),
        task_id: task_id.map(str::to_string),
        payload,
        created_at: at,
    })
}

pub fn load_teams(store: &Store, include_archived: bool) -> Result<Vec<TeamRecord>> {
    let conn = store.0.lock().unwrap();
    let sql = if include_archived {
        "SELECT id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at, notify_leader, watchdog_profile, require_plan_approval, rework_limit
         FROM teams ORDER BY updated_at DESC"
    } else {
        "SELECT id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at, notify_leader, watchdog_profile, require_plan_approval, rework_limit
         FROM teams WHERE status != 'archived' ORDER BY updated_at DESC"
    };
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt
        .query_map([], |row| {
            Ok(TeamRecord {
                id: row.get(0)?,
                name: row.get(1)?,
                project_id: row.get(2)?,
                auto_worktree: row.get::<_, i64>(3)? != 0,
                idle_sleep_minutes: row.get::<_, i64>(4)?.max(0) as u32,
                notify_leader: row.get::<_, i64>(8)? != 0,
                require_plan_approval: row.get::<_, i64>(10)? != 0,
                rework_limit: (row.get::<_, i64>(11)?)
                    .clamp(MIN_REWORK_LIMIT as i64, MAX_REWORK_LIMIT as i64)
                    as u32,
                watchdog_profile: watchdog::Profile::from_db(&row.get::<_, String>(9)?),
                status: row.get(5)?,
                created_at: row.get::<_, i64>(6)? as u64,
                updated_at: row.get::<_, i64>(7)? as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub fn load_team(store: &Store, team_id: &str) -> Result<Option<TeamRecord>> {
    let conn = store.0.lock().unwrap();
    conn.query_row(
        "SELECT id, name, project_id, auto_worktree, idle_sleep_minutes, status, created_at, updated_at, notify_leader, watchdog_profile, require_plan_approval, rework_limit
         FROM teams WHERE id = ?1",
        params![team_id],
        |row| {
            Ok(TeamRecord {
                id: row.get(0)?,
                name: row.get(1)?,
                project_id: row.get(2)?,
                auto_worktree: row.get::<_, i64>(3)? != 0,
                idle_sleep_minutes: row.get::<_, i64>(4)?.max(0) as u32,
                notify_leader: row.get::<_, i64>(8)? != 0,
                require_plan_approval: row.get::<_, i64>(10)? != 0,
                rework_limit: (row.get::<_, i64>(11)?).clamp(
                    MIN_REWORK_LIMIT as i64,
                    MAX_REWORK_LIMIT as i64,
                ) as u32,
                watchdog_profile: watchdog::Profile::from_db(&row.get::<_, String>(9)?),
                status: row.get(5)?,
                created_at: row.get::<_, i64>(6)? as u64,
                updated_at: row.get::<_, i64>(7)? as u64,
            })
        },
    )
    .optional()
    .map_err(Into::into)
}

pub fn load_members(store: &Store, team_id: &str) -> Result<Vec<TeamMemberRecord>> {
    let conn = store.0.lock().unwrap();
    read_members(&conn, team_id)
}

fn parse_member_color_index(role: &str, raw: Option<i64>) -> Option<u8> {
    if leadership::is_leadership_seat(role) {
        return None;
    }
    raw.filter(|&idx| (0..crate::storage::MEMBER_COLOR_COUNT as i64).contains(&idx))
        .map(|idx| idx as u8)
}

fn read_members(conn: &Connection, team_id: &str) -> Result<Vec<TeamMemberRecord>> {
    let mut stmt = conn.prepare(
        "SELECT team_id, session_id, display_name, role, use_worktree, sort_order, agent, args_json, profile, sleeping_at, role_prompt, vacation_since, vacation_until, color_index, context_window
         FROM team_members WHERE team_id = ?1 ORDER BY sort_order ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id], |row| {
            let args_raw: String = row.get(7)?;
            let args: Vec<String> = serde_json::from_str(&args_raw).unwrap_or_default();
            let role: String = row.get(3)?;
            let color_index = parse_member_color_index(&role, row.get(13)?);
            Ok(TeamMemberRecord {
                team_id: row.get(0)?,
                session_id: row.get(1)?,
                display_name: row.get(2)?,
                role,
                use_worktree: row.get::<_, i64>(4)? != 0,
                sort_order: row.get(5)?,
                agent: row.get(6)?,
                args,
                profile: row.get(8)?,
                context_window: row
                    .get::<_, Option<i64>>(14)?
                    .filter(|&v| v > 0)
                    .map(|v| v as u64),
                role_prompt: row.get(10)?,
                sleeping_at: row.get::<_, Option<i64>>(9)?.map(|v| v as u64),
                vacation_since: row.get::<_, Option<i64>>(11)?.map(|v| v as u64),
                vacation_until: row.get::<_, Option<i64>>(12)?.map(|v| v as u64),
                color_index,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

#[cfg(test)]
std::thread_local! {
    pub(super) static READ_TASKS_CALLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

pub fn load_tasks(store: &Store, team_id: &str) -> Result<Vec<TeamTask>> {
    let conn = store.0.lock().unwrap();
    read_tasks(&conn, team_id)
}

/// 讀任務一列的欄位；`$prompt` 給 `NULL` 時不讀派工全文（一項約兩三千字，清單用不到）。
macro_rules! task_columns {
    ($prompt:literal) => {
        concat!(
            "id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, ",
            $prompt,
            ", finished_at, requirement_id, batch_id, rework_of, notify_progress, rowid"
        )
    };
}
const TASK_COLUMNS: &str = task_columns!("prompt");
const TASK_COLUMNS_LIGHT: &str = task_columns!("NULL");

/// 任務一列（欄位照 `task_columns!`）；最近的審查結果另外補上。
fn task_of(row: &rusqlite::Row) -> rusqlite::Result<TeamTask> {
    Ok(TeamTask {
        delivered_at: row.get::<_, Option<i64>>(9)?.map(|at| at as u64),
        finished_at: row.get::<_, Option<i64>>(11)?.map(|at| at as u64),
        id: row.get(0)?,
        team_id: row.get(1)?,
        code: row.get(2)?,
        assignee_session_id: row.get(3)?,
        title: row.get(4)?,
        prompt: row.get(10)?,
        status: row.get(5)?,
        worktree_branch: row.get(6)?,
        requirement_id: row.get(12)?,
        batch_id: row.get(13)?,
        rework_of: row.get(14)?,
        notify_progress: row.get::<_, i64>(15)? != 0,
        latest_review_result: None,
        created_at: row.get::<_, i64>(7)? as u64,
        updated_at: row.get::<_, i64>(8)? as u64,
    })
}

/// 讀單一任務（含派工全文）；最近的審查結果不在這裡讀。
fn read_task_by_id(conn: &Connection, team_id: &str, task_id: &str) -> Result<Option<TeamTask>> {
    Ok(conn
        .query_row(
            &format!("SELECT {TASK_COLUMNS} FROM team_tasks WHERE team_id=?1 AND id=?2"),
            params![team_id, task_id],
            task_of,
        )
        .optional()?)
}

fn read_tasks(conn: &Connection, team_id: &str) -> Result<Vec<TeamTask>> {
    read_task_columns(conn, team_id, TASK_COLUMNS)
}

fn read_task_columns(conn: &Connection, team_id: &str, columns: &str) -> Result<Vec<TeamTask>> {
    #[cfg(test)]
    READ_TASKS_CALLS.with(|c| c.set(c.get() + 1));
    let mut latest_reviews = dashboard::latest_task_reviews(conn, team_id)?;
    let mut stmt = conn.prepare(&format!(
        "SELECT {columns} FROM team_tasks WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC"
    ))?;
    let mut rows = stmt
        .query_map(params![team_id], task_of)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for task in &mut rows {
        task.latest_review_result = latest_reviews.remove(&task.id);
    }
    Ok(rows)
}

/// 讀時間線的哪一段。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventWindow {
    /// 最新的一頁（打開團隊時）。
    Latest,
    /// 這個序號之後的一頁（增量讀取）。
    After(i64),
    /// 這個序號之前的一頁（往前翻）。
    Before(i64),
}

impl EventWindow {
    fn of(query: &DetailQuery) -> Self {
        match (query.after_seq, query.before_seq) {
            (Some(after), _) if after > 0 => Self::After(after),
            (_, Some(before)) if before > 0 => Self::Before(before),
            _ => Self::Latest,
        }
    }
}

/// 一頁時間線（由舊到新），與前後還有沒有。
#[derive(Debug)]
pub struct EventPage {
    pub events: Vec<TeamEvent>,
    pub has_older: bool,
    pub has_more: bool,
}

/// 讀一頁時間線（原本打開團隊時給最舊的 200 筆，事件多的團隊看不到最新動態）。
pub fn load_event_page(
    store: &Store,
    team_id: &str,
    window: EventWindow,
    limit: usize,
) -> Result<EventPage> {
    load_event_page_of(store, team_id, window, limit, None)
}

/// 同 [`load_event_page`]；給了 `kind` 時這一頁只含那一種事件（先照種類的索引挑序號，不逐筆掃描整條時間線）。
fn load_event_page_of(
    store: &Store,
    team_id: &str,
    window: EventWindow,
    limit: usize,
    kind: Option<&str>,
) -> Result<EventPage> {
    let (compare, order, bound) = match window {
        EventWindow::Latest => ("<", "DESC", i64::MAX),
        EventWindow::Before(before) => ("<", "DESC", before),
        EventWindow::After(after) => (">", "ASC", after),
    };
    let columns = "seq, team_id, kind, session_id, task_id, payload_json, created_at";
    let sql = match kind {
        None => format!(
            "SELECT {columns} FROM team_events
             WHERE team_id = ?1 AND seq {compare} ?2 AND ?4 IS NULL ORDER BY seq {order} LIMIT ?3"
        ),
        Some(_) => format!(
            "SELECT {columns} FROM team_events WHERE seq IN (
                 SELECT seq FROM team_events INDEXED BY idx_team_events_team_kind_at
                 WHERE team_id = ?1 AND kind = ?4 AND seq {compare} ?2 ORDER BY seq {order} LIMIT ?3
             ) ORDER BY seq {order}"
        ),
    };
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare(&sql)?;
    // 多讀一筆：讀得到就是這一頁之外還有。
    let mut rows = stmt
        .query_map(params![team_id, bound, (limit + 1) as i64, kind], |row| {
            let raw: String = row.get(5)?;
            let mut payload: Value = serde_json::from_str(&raw).unwrap_or_else(|_| json!({}));
            let kind: String = row.get(2)?;
            if kind == "member_update"
                && payload.get("summary").is_none()
                && payload["text"]
                    .as_str()
                    .is_some_and(|text| text.ends_with('…') && text.chars().count() == 421)
            {
                payload["clipped"] = json!(true);
            }
            Ok(TeamEvent {
                seq: row.get(0)?,
                team_id: row.get(1)?,
                kind,
                session_id: row.get(3)?,
                task_id: row.get(4)?,
                payload,
                created_at: row.get::<_, i64>(6)? as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let beyond = rows.len() > limit;
    rows.truncate(limit);
    Ok(match window {
        EventWindow::After(_) => EventPage {
            events: rows,
            has_older: false,
            has_more: beyond,
        },
        _ => {
            rows.reverse();
            EventPage {
                events: rows,
                has_older: beyond,
                has_more: false,
            }
        }
    })
}

/// 某個序號之後的事件（`after_seq` 是 0 時是最新的一頁），由舊到新。
pub fn load_events(store: &Store, team_id: &str, after_seq: i64) -> Result<Vec<TeamEvent>> {
    let window = if after_seq > 0 {
        EventWindow::After(after_seq)
    } else {
        EventWindow::Latest
    };
    Ok(load_event_page(store, team_id, window, EVENT_PAGE)?.events)
}

fn last_event_seq(store: &Store, team_id: &str) -> Result<i64> {
    let conn = store.0.lock().unwrap();
    let seq: Option<i64> = conn
        .query_row(
            "SELECT MAX(seq) FROM team_events WHERE team_id = ?1",
            params![team_id],
            |row| row.get(0),
        )
        .optional()?
        .flatten();
    Ok(seq.unwrap_or(0))
}

fn next_task_code(store: &Store, team_id: &str) -> Result<String> {
    let conn = store.0.lock().unwrap();
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM team_tasks WHERE team_id = ?1",
        params![team_id],
        |row| row.get(0),
    )?;
    Ok(format!("T{:02}", count + 1))
}

fn insert_task(store: &Store, task: &TeamTask) -> Result<()> {
    write_task(&store.0.lock().unwrap(), task, None)
}

fn write_task(conn: &rusqlite::Connection, task: &TeamTask, queue_id: Option<&str>) -> Result<()> {
    conn.execute(
        "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, prompt, finished_at, queue_id, requirement_id, batch_id, rework_of, notify_progress)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)",
        params![
            task.id,
            task.team_id,
            task.code,
            task.assignee_session_id,
            task.title,
            task.status,
            task.worktree_branch,
            task.created_at as i64,
            task.updated_at as i64,
            task.delivered_at.map(|at| at as i64),
            task.prompt,
            task.finished_at.map(|at| at as i64),
            queue_id,
            task.requirement_id,
            task.batch_id,
            task.rework_of,
            i64::from(task.notify_progress),
        ],
    )?;
    Ok(())
}

fn report_task_status(store: &Store, task_id: &str, status: &str) -> Result<()> {
    write_report_task_status(&store.0.lock().unwrap(), task_id, status)
}

fn write_task_waiting(
    conn: &rusqlite::Connection,
    task: &TeamTask,
    wait_reason: &str,
) -> Result<()> {
    conn.execute(
        "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, prompt, finished_at, queue_id, requirement_id, batch_id, rework_of, wait_reason, notify_progress)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, NULL, ?13, ?14, ?15, ?16, ?17)",
        params![
            task.id,
            task.team_id,
            task.code,
            task.assignee_session_id,
            task.title,
            task.status,
            task.worktree_branch,
            task.created_at as i64,
            task.updated_at as i64,
            task.delivered_at.map(|at| at as i64),
            task.prompt,
            task.finished_at.map(|at| at as i64),
            task.requirement_id,
            task.batch_id,
            task.rework_of,
            wait_reason,
            i64::from(task.notify_progress),
        ],
    )?;
    Ok(())
}

fn write_task_requeue_waiting(
    conn: &rusqlite::Connection,
    task: &TeamTask,
    wait_reason: &str,
) -> Result<()> {
    conn.execute(
        "UPDATE team_tasks SET assignee_session_id=?1,status='pending',updated_at=?2,
         finished_at=NULL,delivered_at=NULL,queue_id=NULL,wait_reason=?3 WHERE id=?4 AND team_id=?5",
        params![
            task.assignee_session_id,
            task.updated_at as i64,
            wait_reason,
            task.id,
            task.team_id
        ],
    )?;
    Ok(())
}

/// 查詢任務因等待資源而被暫緩的轉派／重試完整正文與派發類型；
/// 以 `pendingUpdatedAt == task.updated_at` 綁定同一次等待版本，任務送達、再次重試或轉派後舊事件自動失效。
fn pending_resume_prompt(
    store: &Store,
    team_id: &str,
    task: &TeamTask,
) -> Option<(String, String)> {
    let conn = store.0.lock().unwrap();
    conn.query_row(
        "SELECT json_extract(payload_json, '$.pendingPrompt'),
                COALESCE(json_extract(payload_json, '$.pendingKind'), 'resume')
         FROM team_events
         WHERE team_id = ?1 AND task_id = ?2
           AND kind = 'system'
           AND json_valid(payload_json)
           AND json_extract(payload_json, '$.pendingPrompt') IS NOT NULL
           AND json_extract(payload_json, '$.pendingUpdatedAt') = ?3
         ORDER BY seq DESC
         LIMIT 1",
        params![team_id, task.id, task.updated_at as i64],
        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
    )
    .optional()
    .ok()
    .flatten()
}

/// 同一段資源等待首次攔截時，在時間線記錄原因；`notify_leader` 為 true 時另排一則非緊急通知給統籌一次
/// （統籌自己經 `team assign` 派工時命令回覆已寫明原因，不重複通知）。
fn record_wake_delayed(
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    waiting: &admission::WaitingResources,
    task_code: Option<&str>,
    notify_leader: bool,
) -> Result<()> {
    if !waiting.first_wait {
        return Ok(());
    }
    append_event(
        store,
        &team.id,
        "system",
        Some(&member.session_id),
        None,
        json!({
            "text": format!(
                "成员「{}」暂缓唤醒（{}），资源恢复后将自动启动",
                member.display_name, waiting.detail
            ),
            "admissionAction": "delayed",
            "waitReason": waiting.wait_reason,
        }),
    )?;
    if !notify_leader {
        return Ok(());
    }
    let task_part = task_code
        .map(|code| format!("任务 {code} 已留在队列，"))
        .unwrap_or_default();
    queue_notice(
        store,
        team,
        member,
        Notice::wake_delayed(
            member,
            format!(
                "成员「{}」因资源不足暂缓唤醒（{}），{task_part}资源恢复后将自动启动。",
                member.display_name, waiting.detail
            ),
        ),
    );
    Ok(())
}

/// 查詢所有未歸檔團隊中因資源不足等待喚醒的成員（依最早任務建立時間排序，維持先來先放）。
fn waiting_resource_members(store: &Store) -> Vec<(String, String, Option<String>)> {
    let conn = store.0.lock().unwrap();
    let Ok(mut stmt) = conn.prepare(
        "SELECT t.team_id, t.assignee_session_id, MIN(t.wait_reason)
         FROM team_tasks t
         JOIN teams tm ON tm.id = t.team_id
         JOIN team_members m ON m.team_id = t.team_id AND m.session_id = t.assignee_session_id
         WHERE tm.status != 'archived'
           AND t.status = 'pending'
           AND t.queue_id IS NULL
           AND t.wait_reason IS NOT NULL
           AND t.assignee_session_id IS NOT NULL
           AND m.vacation_since IS NULL
           AND m.role NOT IN ('leader', 'acting_leader')
         GROUP BY t.team_id, t.assignee_session_id
         ORDER BY MIN(t.created_at) ASC, MIN(t.rowid) ASC",
    ) else {
        return Vec::new();
    };
    stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, Option<String>>(2)?,
        ))
    })
    .into_iter()
    .flatten()
    .flatten()
    .collect()
}

fn write_report_task_status(db: &Connection, task_id: &str, status: &str) -> Result<()> {
    let done_model = if status == "done" {
        db.query_row(
            "SELECT assignee_session_id, assigned_model FROM team_tasks WHERE id = ?1",
            params![task_id],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                ))
            },
        )
        .optional()?
        .and_then(|(sid, existing)| {
            if existing.as_deref().is_some_and(|m| !m.trim().is_empty()) {
                None
            } else {
                sid.and_then(|sid| member_status_model(&sid))
            }
        })
    } else {
        None
    };
    db.execute(
        "UPDATE team_tasks SET status = ?1, updated_at = ?2, wait_reason = NULL,
         finished_at = CASE WHEN ?1 = 'done' THEN CASE WHEN status = 'done' THEN finished_at ELSE ?2 END END,
         assigned_model = COALESCE(assigned_model, ?4)
         WHERE id = ?3",
        params![status, now() as i64, task_id, done_model],
    )?;
    Ok(())
}

/// 核對 `team report` 與 HTTP 匯報更新狀態時的前置條件：
/// 進度回報（`status == "running"` 且非統籌顯式退回）不得改動已完成或已取消的任務，
/// 統籌也不得將已驗收完成的任務改回進行中（須另派新任務）；未驗收的成員完成回報與受阻任務仍允許統籌退回。
fn check_report_status(
    store: &Store,
    task: &TeamTask,
    status: &str,
    reopen: bool,
    allow_cancel: bool,
) -> Result<()> {
    if status == "running" && !reopen {
        match task.status.as_str() {
            "done" => bail!(
                "任务 {} 已完成，不能再汇报进度；如需继续，请统筹续派",
                task.code
            ),
            "cancelled" => bail!(
                "任务 {} 已取消，不能再汇报进度；如需继续，请统筹续派",
                task.code
            ),
            _ => {}
        }
    } else if status == "running" && reopen {
        if task.status == "cancelled" {
            bail!("任务已取消，请先重试");
        }
        if task.status == "done" && notice::reviewed(store, task) {
            bail!(
                "任务 {} 已完成，不能改回进行中；如需继续，请派发新任务",
                task.code
            );
        }
    } else if (!allow_cancel || status != "cancelled") && task.status == "cancelled" {
        bail!("任务已取消，请先重试");
    }
    Ok(())
}

/// 解析訊息中的 `@成员名称`：優先匹配顯示名稱最長的成員，避免名稱前綴互相干擾。
pub fn parse_mention<'a>(
    text: &str,
    members: &'a [TeamMemberRecord],
) -> Option<&'a TeamMemberRecord> {
    let mut sorted: Vec<&TeamMemberRecord> = members.iter().collect();
    sorted.sort_by(|a, b| {
        b.display_name
            .chars()
            .count()
            .cmp(&a.display_name.chars().count())
    });
    for member in sorted {
        let needle = format!("@{}", member.display_name);
        if let Some(pos) = text.find(&needle) {
            let after = &text[pos + needle.len()..];
            let boundary = after.is_empty()
                || after.starts_with(char::is_whitespace)
                || after.starts_with('，')
                || after.starts_with('：')
                || after.starts_with(',')
                || after.starts_with(':');
            if boundary {
                return Some(member);
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------------------------------------------------
// 彙總即時狀態與服務操作

#[derive(Clone, Debug, PartialEq, Eq)]
struct StatusFile {
    path: std::path::PathBuf,
    len: u64,
    modified: Option<std::time::SystemTime>,
    identity: Option<(u64, u128)>,
}

impl StatusFile {
    fn same_file(&self, other: &Self) -> bool {
        self.path == other.path && self.identity == other.identity
    }
}

fn status_file(path: std::path::PathBuf) -> Option<StatusFile> {
    let meta = std::fs::metadata(&path).ok()?;
    let identity = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            Some((meta.dev(), u128::from(meta.ino())))
        }
        #[cfg(not(unix))]
        {
            std::fs::File::open(&path)
                .ok()
                .and_then(|file| crate::system::access::file_handle_id(&file))
        }
    };
    Some(StatusFile {
        path,
        len: meta.len(),
        modified: meta.modified().ok(),
        identity,
    })
}

#[derive(Clone, PartialEq, Eq)]
struct StatusSource {
    session: String,
    agent: String,
    conversation: Option<String>,
    project: String,
    directory: Option<String>,
    worktree: Option<std::path::PathBuf>,
    projects_revision: u64,
    live_path: Option<std::path::PathBuf>,
}

impl StatusSource {
    fn of(info: &SessionInfo, live: Option<&crate::harness::Live>, projects_revision: u64) -> Self {
        Self {
            session: info.id.clone(),
            agent: info.agent.clone(),
            conversation: live
                .and_then(|live| live.conversation.clone())
                .or_else(|| info.agent_session_id.clone()),
            project: info.project_id.clone(),
            directory: info.directory.clone(),
            worktree: info.worktree.as_ref().map(|worktree| worktree.dir()),
            projects_revision: if info.directory.is_none() && info.worktree.is_none() {
                projects_revision
            } else {
                0
            },
            live_path: live.and_then(|live| live.path.clone()),
        }
    }
}

#[derive(Clone, Default)]
struct MemberStatus {
    source: Option<StatusSource>,
    cwd: Option<String>,
    path: Option<std::path::PathBuf>,
    find_after: u64,
    record: Option<StatusFile>,
    cursor: u64,
    line_file: Option<StatusFile>,
    line: Option<Value>,
    recorded: Status,
    status: Option<Status>,
    // 全文可能很長；每秒複製快取時只複製指標，避免重複配置整份回覆。最後一項是回覆寫下的時間
    // （紀錄沒寫時是讀到的時間），用來分辨之後送進去的東西是不是開了新的一輪。
    latest_reply: Option<(String, Arc<str>, u64)>,
    reply_turn: replies::ReplyTurn,
    private_review_turn: bool,
    observed_review_receipt: Option<i64>,
    native_progress_at: Option<u64>,
    activity: replies::ActivityTracker,
    edits: Arc<replies::TurnEdits>,
    checked: HashMap<String, String>,
}

impl MemberStatus {
    fn locate(
        &mut self,
        source: StatusSource,
        at: u64,
        cwd: impl FnOnce() -> Result<Option<String>>,
        find: impl FnOnce(&str, Option<&str>) -> Option<std::path::PathBuf>,
    ) -> Result<()> {
        let changed = self.source.as_ref() != Some(&source);
        if !changed && (self.path.is_some() || at < self.find_after) {
            return Ok(());
        }
        let cwd = if changed { cwd()? } else { self.cwd.clone() };
        let path = source
            .live_path
            .clone()
            .or_else(|| find(source.conversation.as_deref()?, cwd.as_deref()));
        if self.source.as_ref().is_some_and(|old| {
            old.session != source.session
                || old.agent != source.agent
                || old.conversation != source.conversation
        }) || self.cwd != cwd
            || self.path != path
        {
            self.record = None;
            self.cursor = 0;
            self.recorded = Status::default();
            self.latest_reply = None;
            self.reply_turn = Default::default();
            self.native_progress_at = None;
            self.activity.current = None;
            self.edits = Default::default();
        }
        self.source = Some(source);
        self.cwd = cwd;
        self.path = path;
        // 尚未建立紀錄、或紀錄被移到封存目錄時仍須重找，但不讓每秒輪詢反覆掃描目錄。
        self.find_after = at.saturating_add(5_000);
        Ok(())
    }

    fn read_record(
        &mut self,
        record: Option<StatusFile>,
        at: u64,
        read: impl FnOnce(transcript::Window) -> std::io::Result<transcript::Page>,
    ) -> std::io::Result<Vec<replies::Reply>> {
        let mut replies = Vec::new();
        if self.record == record {
            if record.is_none() {
                self.path = None;
            }
            return Ok(replies);
        }
        let appended = self
            .record
            .as_ref()
            .zip(record.as_ref())
            .is_some_and(|(old, new)| old.same_file(new) && old.len < new.len);
        if record.is_some() {
            let window = if appended {
                transcript::Window::After(self.cursor)
            } else {
                transcript::Window::Tail
            };
            let page = read(window)?;
            if !appended || page.reset {
                self.recorded = Status::default();
                self.latest_reply = None;
                self.reply_turn = Default::default();
                self.native_progress_at = None;
                self.activity.current = None;
                self.edits = Default::default();
            }
            for event in page.events {
                self.native_progress_at = self.native_progress_at.max(
                    replies::progress_at(&event, (appended && !page.reset).then_some(at))
                        .map(|timestamp| timestamp.min(at)),
                );
                self.activity.observe(&event);
                Arc::make_mut(&mut self.edits).observe(&event);
                self.reply_turn.observe(&event);
                match event {
                    transcript::Event::Status(status) => self.recorded.overlay(status),
                    transcript::Event::Compact { .. } => {
                        self.recorded.context_tokens = None;
                        self.recorded.context_usage = None;
                    }
                    transcript::Event::Assistant {
                        uuid,
                        at: written,
                        text,
                        ..
                    } if !text.trim().is_empty() => {
                        let mut reply = replies::Reply::new(uuid, written, &text);
                        if appended && !page.reset && written.is_none() {
                            reply.observed_now();
                        }
                        let written = reply.at().unwrap_or(at);
                        self.latest_reply = Some((reply.key.clone(), text.into(), written));
                        replies.push(reply);
                    }
                    _ => {}
                }
            }
            // 游標停在完整行之後；半行等下次補齊，不能直接跳到檔案長度。
            self.cursor = page.cursor;
        } else {
            self.recorded = Status::default();
            self.latest_reply = None;
            self.reply_turn = Default::default();
            self.native_progress_at = None;
            self.activity.current = None;
            self.cursor = 0;
            self.path = None;
        }
        self.record = record;
        Ok(replies)
    }
}

/// 摘要也在非同步事件迴圈建立，只能讀已算好的值；檔案讀取一律留在每秒的背景輪詢。
static MEMBER_STATUS: LazyLock<Mutex<HashMap<String, MemberStatus>>> =
    LazyLock::new(Default::default);

fn member_cli_status(id: &str) -> Option<Status> {
    MEMBER_STATUS
        .lock()
        .unwrap()
        .get(id)
        .and_then(|entry| entry.status.clone())
}

pub(crate) fn model_from_args(args: &[String]) -> Option<String> {
    let mut iter = args.iter().map(String::as_str);
    let mut found = None;
    while let Some(arg) = iter.next() {
        if matches!(arg, "--model" | "-m") {
            if let Some(val) = iter
                .next()
                .map(str::trim)
                .filter(|v| !v.is_empty() && !v.starts_with('-'))
            {
                found = Some(val.to_string());
            }
        } else if let Some(val) = arg
            .strip_prefix("--model=")
            .or_else(|| arg.strip_prefix("-m="))
            .map(str::trim)
            .filter(|v| !v.is_empty())
        {
            found = Some(val.to_string());
        }
    }
    found
}

pub(crate) fn member_status_model(session_id: &str) -> Option<String> {
    member_cli_status(session_id)
        .and_then(|s| s.model_name.or(s.model))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

pub(crate) fn member_current_model(
    store: &Store,
    session_id: &str,
    member_args: &[String],
) -> Option<String> {
    if let Some(live) = member_status_model(session_id) {
        return Some(live);
    }
    if let Some(from_member) = model_from_args(member_args) {
        return Some(from_member);
    }
    store
        .session(session_id)
        .ok()
        .and_then(|info| model_from_args(&info.args))
}

/// 判斷過期 statusLine 與對話紀錄是否屬於同一模型：忽略結尾 `[1m]`，並把空白、括號與連字號
/// 正規化為同一形式（例如 `gemini-4-neon-high` 與 `Gemini 4 Neon (High)`）。
fn same_status_model(recorded: &str, current: &str) -> bool {
    fn normalize(raw: &str) -> String {
        let trimmed = raw.trim();
        let bare = trimmed
            .as_bytes()
            .last_chunk::<4>()
            .filter(|tail| tail.eq_ignore_ascii_case(b"[1m]"))
            .map_or(trimmed, |_| &trimmed[..trimmed.len() - 4]);
        let mut out = String::with_capacity(bare.len());
        let mut sep = false;
        for ch in bare.chars() {
            if ch.is_alphanumeric() || ch == '.' {
                if sep && !out.is_empty() {
                    out.push('-');
                }
                for low in ch.to_lowercase() {
                    out.push(low);
                }
                sep = false;
            } else if !out.is_empty() {
                sep = true;
            }
        }
        out
    }
    let a = normalize(recorded);
    let b = normalize(current);
    !a.is_empty() && a == b
}

fn review_prompt(event: &transcript::Event) -> Option<bool> {
    match event {
        transcript::Event::Queued { text, .. }
            if text.trim_start().starts_with(reviews::PRIVATE_HEAD) =>
        {
            Some(true)
        }
        transcript::Event::User { text, .. } => {
            Some(text.trim_start().starts_with(reviews::PRIVATE_HEAD))
        }
        transcript::Event::Command { .. } => Some(false),
        _ => None,
    }
}

fn review_receipt(event: &transcript::Event) -> Option<i64> {
    let text = match event {
        transcript::Event::User { text, .. } | transcript::Event::Queued { text, .. } => text,
        _ => return None,
    };
    text.trim_start()
        .lines()
        .next()?
        .strip_prefix(reviews::PRIVATE_HEAD)?
        .trim()
        .parse::<i64>()
        .ok()
        .filter(|v| *v < 0)
}

// 每頁最多 WINDOW 位元組，另設頁數上限以涵蓋不足一頁或游標無法前進的情況。
const REVIEW_LOOKBACK_PAGES: usize = (transcript::CATCH_UP / transcript::WINDOW) as usize;
fn prior_review_turn(
    start: u64,
    cache: &mut HashMap<u64, bool>,
    mut before: impl FnMut(u64) -> std::io::Result<transcript::Page>,
) -> std::io::Result<bool> {
    let mut cursor = start;
    let mut visited = Vec::new();
    for _ in 0..REVIEW_LOOKBACK_PAGES {
        if cursor == 0 {
            break;
        }
        let known = if let Some(known) = cache.get(&cursor) {
            Some(*known)
        } else {
            visited.push(cursor);
            let prev = before(cursor)?;
            if prev.start >= cursor {
                break;
            }
            cursor = prev.start;
            prev.events.iter().rev().find_map(review_prompt)
        };
        if let Some(private) = known {
            for end in visited {
                cache.insert(end, private);
            }
            return Ok(private);
        }
    }
    // 超出預算時視為一般長輪次；推測值不能當成相鄰舊頁已查證的邊界。
    Ok(false)
}

/// 在活動、回覆及任務結論投影前排除私人輪次；下一個一般輸入恢復正常投影。
fn filter_private_turn(events: &mut Vec<transcript::Event>, private: &mut bool) {
    events.retain(|event| {
        if let Some(next) = review_prompt(event) {
            *private = next;
        }
        !*private || matches!(event, transcript::Event::Status(_))
    });
}

fn refresh_member_status(sessions: &Manager, store: &Store, id: &str, at: u64) -> bool {
    let runtime = sessions.live.lock().unwrap().get(id).cloned();
    let info = match runtime.as_ref() {
        Some(rt) => rt.info.lock().unwrap().clone(),
        None => match store.session(id) {
            Ok(info) => info,
            Err(_) => return false,
        },
    };
    let Some(harness) = sessions.native.harness(&info.agent) else {
        return false;
    };
    let mut entry = MEMBER_STATUS
        .lock()
        .unwrap()
        .get(id)
        .cloned()
        .unwrap_or_default();
    let previous = entry.status.clone();
    let previous_reply = entry.latest_reply.clone();
    let line_file = sessions
        .statusline_dir()
        .and_then(|dir| status_file(dir.join(format!("{id}.json"))));
    if entry.line_file != line_file {
        entry.line = line_file.as_ref().and_then(|_| sessions.statusline(id));
        entry.line_file = line_file;
    }
    let live = runtime
        .as_ref()
        .filter(|_| info.status == "running")
        .and_then(|rt| rt.pid)
        .and_then(|pid| harness.live(pid, info.created_at))
        .or_else(|| {
            entry
                .line
                .as_ref()
                .filter(|_| info.status == "running")
                .and_then(|line| harness.statusline_live(line, info.created_at))
        });
    if entry
        .locate(
            StatusSource::of(&info, live.as_ref(), store.projects_revision()),
            at,
            || {
                let projects = if info.directory.is_none() && info.worktree.is_none() {
                    store.projects()?
                } else {
                    Vec::new()
                };
                Ok(crate::worktree::cli_dir(&info, &projects))
            },
            |conversation, cwd| {
                harness
                    .find(conversation, cwd)
                    .or_else(|| harness.expected(conversation, cwd))
            },
        )
        .is_err()
    {
        return false;
    }
    let record = entry.path.clone().and_then(status_file);
    let path = entry.path.clone();
    let cwd = entry.cwd.clone();
    let pickup = match (
        entry
            .source
            .as_ref()
            .and_then(|source| source.conversation.as_deref()),
        path.as_deref(),
    ) {
        (Some(conversation), Some(path)) => {
            let task = attempts::observe(store, id, conversation, path, at, || {
                harness.parser(cwd.clone())
            });
            let notice = outbox::observe(store, id, conversation, path, at, || {
                harness.parser(cwd.clone())
            });
            if crate::message_origin::session_has_pending(store, id, at) {
                if let Err(error) =
                    crate::message_origin::observe(store, id, conversation, path, at, || {
                        harness.parser(cwd.clone())
                    })
                {
                    crate::log_warn!("无法核对消息来源记录：{error:#}");
                }
            }
            [task, notice].into_iter().fold(false, |changed, result| {
                changed
                    | result.unwrap_or_else(|error| {
                        crate::log_warn!("无法核对团队消息接手记录：{error:#}");
                        false
                    })
            })
        }
        _ => false,
    };
    // 共用讀取器依 prime_bytes 補有界前文；持續增長只解析游標之後的新行。
    let mut earlier = Vec::new();
    let cursor = entry.cursor;
    let before_progress = entry.native_progress_at;
    let previous_private = entry.private_review_turn;
    let private_at_end = std::cell::Cell::new(previous_private);
    let previous_marker = entry.observed_review_receipt;
    let observed = std::cell::Cell::new(previous_marker);
    let acknowledged = std::cell::RefCell::new(HashSet::new());
    let batch = match entry.read_record(record, at, |window| {
        let receipts = reviews::turn_receipts(store, id).map_err(std::io::Error::other)?;
        let raw = |window| {
            let page = transcript::read_with(
                path.as_deref().expect("存在的紀錄有路徑"),
                window,
                &transcript::Limits::default(),
                replies::ProjectionParser::new(harness.parser(cwd.clone())),
            )?;
            // 回填也可能讀到末段，僅核對本次讀取前已存在、且編號吻合的收據。
            if receipts.iter().any(|&r| r < 0) {
                let matches = page.events.iter().filter_map(review_receipt).filter(|m| receipts.contains(m));
                acknowledged.borrow_mut().extend(matches);
            }
            Ok::<_, std::io::Error>(page)
        };
        let boundaries = std::cell::RefCell::new(HashMap::new());
        let read = |window| -> std::io::Result<transcript::Page> {
            let mut page = raw(window)?;
            let continuing = matches!(window, transcript::Window::After(_)) && !page.reset;
            let mut private = if !continuing && page.start > 0 && !receipts.is_empty() {
                prior_review_turn(page.start, &mut boundaries.borrow_mut(), |cursor| {
                    raw(transcript::Window::Before(cursor))
                })?
            } else {
                continuing && previous_private
            };
            let main_page = !matches!(window, transcript::Window::Before(_));
            if main_page {
                if let Some(marker) = page.events.iter().rev().find_map(review_receipt) {
                    observed.set(Some(marker));
                }
                // 舊通知沒有末段編號。看到私人輸入即可接手，較晚的一般輸入也能解除舊毫秒收據。
                for &legacy in receipts.iter().filter(|&&r| r > 1) {
                    let seen = page.events.iter().any(|event| {
                        review_prompt(event) == Some(true) || matches!(event,
                            transcript::Event::User { at: Some(at), .. } | transcript::Event::Command { at: Some(at), .. }
                                if *at > legacy as u64)
                    });
                    if private || seen {
                        acknowledged.borrow_mut().insert(legacy);
                    }
                }
            }
            filter_private_turn(&mut page.events, &mut private);
            if main_page {
                private_at_end.set(private);
            }
            Ok(page)
        };
        let page = read(window)?;
        if page.start > 0 && (window == transcript::Window::Tail || page.reset) {
            let since = replies::earliest_needed(store, id).map_err(std::io::Error::other)?;
            let from = if matches!(window, transcript::Window::After(_)) && cursor <= page.size {
                cursor
            } else {
                0
            };
            earlier = replies::before_tail(&page, since, from, read)?;
        }
        Ok(page)
    }) {
        Ok(batch) => batch,
        Err(_) => return false,
    };
    entry.private_review_turn = private_at_end.get();
    entry.observed_review_receipt = observed.get();
    earlier.extend(batch);
    if entry.latest_reply.is_none() {
        // 檔尾這一頁沒有回覆：最新回覆在更早的頁，檔尾的事件都在它之後，`reply_turn` 照樣適用。
        if let Some(last) = earlier.last() {
            entry.latest_reply = Some((
                last.key.clone(),
                Arc::from(last.text.as_str()),
                last.at().unwrap_or(at),
            ));
        }
    }
    let written = match replies::project(store, id, &earlier) {
        Ok(written) => written,
        Err(error) => {
            crate::log_warn!("无法保存成员回复：{error:#}");
            return false;
        }
    };
    if let Some(progress) = entry
        .native_progress_at
        .filter(|current| Some(*current) != before_progress)
    {
        if let Err(error) = watchdog::record_native_activity(store, id, progress) {
            crate::log_warn!("无法保存团队成员活动时间：{error:#}");
            // 保留舊增量游標，下次仍可重新核對這一批活動。
            return false;
        }
    }
    let mut status = entry.recorded.clone();
    if let Some(line) = &entry.line {
        if let Some((written, current)) = line["at"]
            .as_u64()
            .filter(|written| *written > 0)
            .and_then(|written| {
                harness
                    .statusline_status(line)
                    .map(|current| (written, current))
            })
        {
            if at.saturating_sub(written) < 3_600_000 {
                status.overlay(current);
            } else if status.model.is_none()
                || status
                    .model
                    .as_deref()
                    .zip(current.model.as_deref())
                    .is_some_and(|(recorded, live)| same_status_model(recorded, live))
            {
                // 視窗大小是模型的屬性；過期的用量與其他狀態仍以紀錄為準。
                status.context_window = current.context_window.or(status.context_window);
            }
        }
    }
    status.context_window = info.context_window.or(status.context_window);
    entry.status = (status != Status::default()).then_some(status);
    let idle = info.status != "running"
        || runtime.as_ref().is_some_and(|rt| {
            rt.cli
                .lock()
                .unwrap()
                .is_some_and(|(state, _)| state == CliState::Idle)
        });
    let activity_changed = entry.activity.publish(at, idle);
    let reply_changed = match (&previous_reply, &entry.latest_reply) {
        (None, None) => false,
        (Some((k1, t1, a1)), Some((k2, t2, a2))) => {
            k1 != k2 || a1 != a2 || (!Arc::ptr_eq(t1, t2) && t1 != t2)
        }
        _ => true,
    };
    let changed =
        pickup || written || activity_changed || reply_changed || previous != entry.status;
    MEMBER_STATUS.lock().unwrap().insert(id.to_string(), entry);
    for marker in acknowledged.into_inner() {
        let result=store.0.lock().unwrap().execute(
            "UPDATE team_members SET private_review_turns=1 WHERE session_id=?1 AND private_review_turns=?2",
            params![id,marker],
        );
        if let Err(error) = result {
            crate::log_warn!("无法确认私人通知送达：{error}");
        }
    }
    changed
}

/// 摘要與詳情要讀哪些任務。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TaskScope {
    /// 全部，連派工全文（`team status`）。
    Full,
    /// 全部，不讀派工全文（還沒表示支援精簡的頁面）。
    All,
    /// 未結束的，加上每位成員最近送達的一項（[`turn_task`] 判斷成員手上是哪一項要用）；需求與批次只讀開放的。
    /// 推送與精簡的詳情用它：讀取量不隨已結束的任務增加。
    Open,
}

struct TaskSnapshot {
    revision: u64,
    verify_request_revision: u64,
    tasks: Vec<TeamTask>,
    counts: detail::TaskCounts,
    requirements: Vec<dashboard::TeamRequirement>,
    batches: Vec<dashboard::TeamBatch>,
    attention: HashMap<String, watchdog::Attention>,
    leadership: leadership::View,
    members: Vec<TeamMemberRecord>,
}

impl TaskSnapshot {
    fn load(store: &Store, team: &str, scope: TaskScope) -> Result<Self> {
        // 修訂號先讀；任務與事故同鎖讀取，詳情與摘要共用這份資料，避免掃描或轉派穿插。
        let revision = revision();
        let db = store.0.lock().unwrap();
        let members = read_members(&db, team)?;
        let open = scope == TaskScope::Open;
        Ok(Self {
            revision,
            verify_request_revision: db
                .query_row(
                    "SELECT verify_request_revision FROM teams WHERE id=?1",
                    [team],
                    |row| row.get(0),
                )
                .optional()?
                .unwrap_or(0),
            tasks: match scope {
                TaskScope::Full => read_tasks(&db, team)?,
                TaskScope::All => read_task_columns(&db, team, TASK_COLUMNS_LIGHT)?,
                TaskScope::Open => detail::read_open_tasks(&db, team, &members)?,
            },
            counts: detail::TaskCounts::read(&db, team)?,
            requirements: if open {
                dashboard::read_open_requirements(&db, team)?
            } else {
                dashboard::read_requirements(&db, team)?
            },
            batches: if open {
                dashboard::read_open_batches(&db, team)?
            } else {
                dashboard::read_batches(&db, team)?
            },
            attention: watchdog::active(&db, team)?,
            leadership: leadership::effective_leader(&db, team)?,
            members,
        })
    }
}

fn build_summary(state: &AppState, team: TeamRecord) -> Result<TeamSummary> {
    let snapshot = TaskSnapshot::load(&state.store, &team.id, TaskScope::Open)?;
    summary_from_tasks(state, team, &snapshot)
}

/// 計算成員的「當前狀態」（供團隊摘要 `summary_from_tasks` 與團隊面板 `dashboard_summary::live_member_inputs` 共用，
/// 確保日後調整狀態優先序或新增狀態時兩處結果維持一致）。
#[allow(clippy::too_many_arguments)]
pub(crate) fn member_live_state(
    cli_state: CliState,
    pending_approvals: usize,
    on_vacation: bool,
    quota_exhausted: bool,
    pending: bool,
    assigned_task_status: Option<&str>,
    session_status: &str,
    sleeping: bool,
) -> &'static str {
    if pending_approvals > 0 || matches!(cli_state, CliState::Waiting) {
        if quota_exhausted && !on_vacation {
            "quota_exhausted"
        } else {
            "waiting_approval"
        }
    } else if matches!(cli_state, CliState::Busy | CliState::Background) {
        "running"
    } else if on_vacation {
        "vacation"
    } else if quota_exhausted {
        "quota_exhausted"
    } else if pending {
        "standby"
    } else if assigned_task_status == Some("blocked") {
        "blocked"
    } else if session_status == "running" {
        if assigned_task_status == Some("done") {
            "done"
        } else {
            "idle"
        }
    } else if sleeping {
        "sleeping"
    } else if assigned_task_status == Some("done") {
        "done"
    } else {
        "ended"
    }
}

/// 依目前有效統籌換算成員對外顯示的角色（團隊摘要與團隊面板共用）。
pub(crate) fn member_effective_role(role: &str, is_effective_leader: bool) -> String {
    if is_effective_leader {
        "leader".into()
    } else if leadership::is_leadership_seat(role) {
        "member".into()
    } else {
        role.to_string()
    }
}

/// 計算團隊摘要去重後的待處理事項數（`stats.pendingItems`）：
/// - 每一個未處理的批准或提問各計 1（排除額度用完且無審批卡的終端等待）；
/// - 狀態為 `blocked` 的任務與有未解除看守異常（不含 `AwaitingInstruction`）的任務按任務 ID 去重各計 1；
///   若看守異常指向已計入的批准或提問（同一 `approvalId`，或原因是等待批准／等待回答且屬同一任務或同一成員），只計該筆批准；
/// - 統籌無法接收待送通知時計 1（最多 1）。
fn count_pending_items<'a>(
    pending_approval_count: usize,
    open_approval_ids: &HashSet<String>,
    approval_waiting_sessions: &HashSet<String>,
    approval_waiting_tasks: &HashSet<String>,
    tasks: &'a [TeamTask],
    attention: &HashMap<String, watchdog::Attention>,
    leader_unavailable: bool,
) -> (usize, HashSet<&'a str>) {
    let tasks_by_id: HashMap<&str, &TeamTask> =
        tasks.iter().map(|task| (task.id.as_str(), task)).collect();
    let mut actionable_tasks: HashSet<&'a str> = tasks
        .iter()
        .filter(|task| task.status == "blocked")
        .map(|task| task.id.as_str())
        .collect();

    for att in attention.values() {
        if att.kind == watchdog::Kind::AwaitingInstruction {
            continue;
        }
        let Some(&task) = tasks_by_id.get(att.task_id.as_str()) else {
            continue;
        };
        if matches!(task.status.as_str(), "done" | "cancelled") {
            continue;
        }
        let same_approval_id = att
            .approval_id
            .as_deref()
            .is_some_and(|id| open_approval_ids.contains(id));
        let att_member = att
            .session_id
            .as_deref()
            .or(task.assignee_session_id.as_deref());
        let same_waiting_target = matches!(
            att.kind,
            watchdog::Kind::AwaitingApproval | watchdog::Kind::AwaitingAnswer
        ) && (approval_waiting_tasks.contains(att.task_id.as_str())
            || att_member.is_some_and(|sid| approval_waiting_sessions.contains(sid)));
        if same_approval_id || same_waiting_target {
            continue;
        }
        actionable_tasks.insert(task.id.as_str());
    }

    let total = pending_approval_count + actionable_tasks.len() + usize::from(leader_unavailable);
    (total, actionable_tasks)
}

fn summary_from_tasks(
    state: &AppState,
    team: TeamRecord,
    snapshot: &TaskSnapshot,
) -> Result<TeamSummary> {
    let members = &snapshot.members;
    let tasks = &snapshot.tasks;
    let last_seq = last_event_seq(&state.store, &team.id)?;
    let live_map = state.sessions.live.lock().unwrap().clone();

    let exhausted = state.quota.exhausted(now());
    let mut reviews = reviews::member_summaries(&state.store, &team.id)?;
    let parked_counts = parked_pending_counts(&state.store, &team.id);

    let mut member_views = Vec::with_capacity(members.len());
    let mut running_members = 0usize;
    let mut waiting_approvals = 0usize;
    let mut pending_approval_count = 0usize;
    let mut open_approval_ids: HashSet<String> = HashSet::new();
    let mut approval_waiting_sessions: HashSet<String> = HashSet::new();
    let mut approval_waiting_tasks: HashSet<String> = HashSet::new();

    for member in members.iter().cloned() {
        let effective = snapshot.leadership.is_effective(&member.session_id);
        let deputy = member.role == "acting_leader";
        let archived_seat = deputy && !snapshot.leadership.is_current_deputy(&member.session_id);
        let seat = match member.role.as_str() {
            "leader" => Some("primary"),
            "acting_leader" if !archived_seat => Some("deputy"),
            _ => None,
        };
        let count_member = !deputy;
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
        let (agent, status, branch, session_context_window) = match (runtime, stored) {
            (Some(rt), _) => {
                let info = rt.info.lock().unwrap();
                (
                    info.agent.clone(),
                    info.status.clone(),
                    info.worktree.as_ref().map(|w| w.branch.clone()),
                    info.context_window,
                )
            }
            (None, Some(info)) => (
                info.agent,
                info.status,
                info.worktree.map(|w| w.branch),
                info.context_window,
            ),
            (None, None) if pending => (
                member.agent.clone(),
                "standby".to_string(),
                None,
                member
                    .context_window
                    .or_else(|| crate::sessions::window_arg(&member.agent, &member.args)),
            ),
            (None, None) => (
                member.agent.clone(),
                "ended".to_string(),
                None,
                member
                    .context_window
                    .or_else(|| crate::sessions::window_arg(&member.agent, &member.args)),
            ),
        };
        let (cli_state, open_approvals_for_member, live_queue) = match runtime {
            Some(rt) => {
                let cli = rt
                    .cli
                    .lock()
                    .unwrap()
                    .map(|(s, _)| s)
                    .unwrap_or(CliState::Unknown);
                let (open_ids, queue_len) = member_open_approvals_and_queue(rt);
                (cli, open_ids, queue_len)
            }
            None => (CliState::Unknown, Vec::new(), 0),
        };
        let pending_approvals = open_approvals_for_member.len();
        let queue_length = live_queue + parked_counts.get(&member.session_id).copied().unwrap_or(0);
        let assigned_task = turn_task(&state.store, tasks, &member.session_id);

        let quota = quota::MemberQuota::of(&exhausted, &agent);
        if count_member || effective {
            if !open_approvals_for_member.is_empty() {
                pending_approval_count += open_approvals_for_member.len();
                open_approval_ids.extend(open_approvals_for_member);
                approval_waiting_sessions.insert(member.session_id.clone());
                if let Some(task) =
                    assigned_task.filter(|t| !matches!(t.status.as_str(), "done" | "cancelled"))
                {
                    approval_waiting_tasks.insert(task.id.clone());
                }
            } else if matches!(cli_state, CliState::Waiting) && quota.is_none() {
                pending_approval_count += 1;
                approval_waiting_sessions.insert(member.session_id.clone());
                if let Some(task) =
                    assigned_task.filter(|t| !matches!(t.status.as_str(), "done" | "cancelled"))
                {
                    approval_waiting_tasks.insert(task.id.clone());
                }
            }
        }
        if pending_approvals > 0 || matches!(cli_state, CliState::Waiting) {
            if count_member || effective {
                waiting_approvals += pending_approvals.max(1);
            }
        } else if matches!(cli_state, CliState::Busy | CliState::Background) {
            // 休假中的成員即使正在收尾最後一輪，也不算進活躍人數。
            if !on_vacation && count_member {
                running_members += 1;
            }
        }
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

        let (activity, latest_reply) = {
            let cache = MEMBER_STATUS.lock().unwrap();
            let entry = cache.get(&member.session_id);
            (
                entry.and_then(|e| e.activity.visible.clone()),
                entry.and_then(MemberLatestReply::from_status),
            )
        };
        member_views.push(TeamMemberView {
            attention: watchdog::member_attention(&snapshot.attention, tasks, &member.session_id),
            reviews: reviews.remove(&member.session_id).unwrap_or_default(),
            quota,
            activity,
            latest_reply,
            vacation,
            cli_status: member_cli_status(&member.session_id),
            args: member.args,
            profile: member.profile,
            context_window: session_context_window,
            role_prompt: member.role_prompt,
            session_id: member.session_id,
            display_name: member.display_name,
            color_index: (!leadership::is_leadership_seat(&member.role) && !effective)
                .then_some(member.color_index)
                .flatten(),
            role: member_effective_role(&member.role, effective),
            leadership_seat: seat,
            leadership_seat_archived: archived_seat,
            is_effective_leader: effective,
            use_worktree: member.use_worktree,
            sort_order: member.sort_order,
            agent,
            status,
            live_state,
            pending_approvals,
            queue_length,
            branch,
            task_id: assigned_task.map(|t| t.id.clone()),
            task_code: assigned_task.map(|t| t.code.clone()),
            task_title: assigned_task.map(|t| t.title.clone()),
        });
    }

    let blocked_tasks = tasks.iter().filter(|t| t.status == "blocked").count();
    let unmerged_branches = unmerged_of(&team.id);
    let (verify_running, verify_queued) = verify::counts(&state.store, &team.id)?;
    let stored_rules = rules::load(&state.store, &team.id)?;
    let effective_rules = effective_rules(&state.store, &team, &stored_rules.rules);

    let reviewable_leaders = reviews::leader_seats(
        &state.store.0.lock().unwrap(),
        &team.id,
        &snapshot.leadership,
    )?;
    let watchdog = watchdog::summary(state, &team, &snapshot.leadership, members);
    let (pending_items, actionable_tasks) = count_pending_items(
        pending_approval_count,
        &open_approval_ids,
        &approval_waiting_sessions,
        &approval_waiting_tasks,
        tasks,
        &snapshot.attention,
        watchdog.is_leader_unavailable(),
    );
    let diagram_pending = flow::diagram_pending_summary(state, &team).unwrap_or_default();
    let flow_pending_count = diagram_pending.flow_pending_count;
    let uncounted_flow_approvals = diagram_pending
        .open_requirement_approvals
        .iter()
        .filter(|(ap_id, sid, tid)| {
            !open_approval_ids.contains(ap_id.as_str())
                && !sid
                    .as_deref()
                    .is_some_and(|s| approval_waiting_sessions.contains(s))
                && !actionable_tasks.contains(tid.as_str())
        })
        .count();
    let attention_count =
        pending_items + diagram_pending.open_requirement_waits + uncounted_flow_approvals;
    Ok(TeamSummary {
        leadership: leadership::View {
            reviewable_leaders,
            ..snapshot.leadership.clone()
        },
        watchdog,
        watchdog_profile: team.watchdog_profile,
        id: team.id,
        name: team.name,
        project_id: team.project_id,
        auto_worktree: team.auto_worktree,
        idle_sleep_minutes: team.idle_sleep_minutes,
        notify_leader: team.notify_leader,
        require_plan_approval: team.require_plan_approval,
        rework_limit: team.rework_limit,
        status: team.status,
        created_at: team.created_at,
        updated_at: team.updated_at,
        members: member_views,
        requirements: dashboard::summary_requirements(&snapshot.requirements),
        batches: dashboard::summary_batches(&snapshot.batches),
        stats: TeamStats {
            pending_items,
            flow_pending_count,
            attention_count,
            attention_tasks: snapshot
                .attention
                .values()
                .filter(|a| a.kind != watchdog::Kind::AwaitingInstruction)
                .count(),
            verify_running,
            verify_queued,
            total_tasks: snapshot.counts.total(),
            done_tasks: snapshot.counts.done,
            running_members,
            waiting_approvals,
            blocked_tasks,
            unmerged_branches,
        },
        last_seq,
        revision: snapshot.revision,
        verify_request_revision: snapshot.verify_request_revision,
        rules: stored_rules.explicit.then(|| stored_rules.rules.clone()),
        effective_rules,
        rules_version: stored_rules.version,
    })
}

/// 存著的規則換成生效的：`@default` 換成專案實際的預設分支。
fn effective_rules(
    store: &Store,
    team: &TeamRecord,
    stored: &rules::TeamRules,
) -> rules::TeamRules {
    stored.effective(rules_default_branch(store, team, stored).as_deref())
}

/// `git.protect` 有 `@default` 時才找專案的預設分支（跑 git，結果快取一分鐘）。
fn rules_default_branch(
    store: &Store,
    team: &TeamRecord,
    rules: &rules::TeamRules,
) -> Option<String> {
    if !rules
        .git
        .protect
        .iter()
        .any(|name| name == rules::DEFAULT_BRANCH)
    {
        return None;
    }
    let project = find_project(store, &team.project_id).ok()?;
    rules::default_branch(std::path::Path::new(&project.path))
}

/// 供 `events.rs` 與 `GET /api/v1/teams` 使用：列出全部未歸檔團隊摘要。`slim` 是頁面表示看得懂精簡的摘要（成員不帶
/// 角色說明全文與評語，見 `detail::slim_summary`）；沒表示的照舊給完整內容。
pub fn summaries(state: &AppState, slim: bool) -> Result<Vec<Value>> {
    let records = load_teams(&state.store, false)?;
    let mut out = Vec::with_capacity(records.len());
    for record in records {
        let summary = build_summary(state, record)?;
        out.push(if slim {
            detail::slim_summary(&summary)?
        } else {
            serde_json::to_value(&summary)?
        });
    }
    Ok(out)
}

fn find_project(store: &Store, project_id: &str) -> Result<Project> {
    store
        .projects()?
        .into_iter()
        .find(|p| p.id == project_id)
        .context("所属项目不存在")
}

/// 成員喚醒結果：原本即在執行、改指已在執行的接替會話、首次按需啟動、或從休眠／已結束狀態恢復。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WakeKind {
    AlreadyRunning,
    Adopted,
    Launched,
    Resumed,
}

/// 這個會話的 CLI 此刻真的在跑：在 `live` 裡、狀態是執行中、沒有正在被結束或重新連接。結束的會話會
/// 一直留在 `live` 裡直到後端重啟，只看在不在 `live` 會把已結束的當成還在跑。
fn running_runtime(sessions: &Manager, session_id: &str) -> Option<Arc<Runtime>> {
    if is_pending_session(session_id) {
        return None;
    }
    let runtime = sessions.live.lock().unwrap().get(session_id).cloned()?;
    let running = runtime.info.lock().unwrap().status == "running"
        && !runtime.ending.load(Ordering::Relaxed)
        && !runtime.reconnect.lock().unwrap().running;
    running.then_some(runtime)
}

/// 剛被結束（自動休眠）或正在重新連接的會話還在收尾：等它真的結束、接替的會話建好（最多 20 秒），
/// 之後才看要不要恢復，不另開一個重複的。
fn wait_settled(sessions: &Manager, session_id: &str) {
    let Some(runtime) = sessions.live.lock().unwrap().get(session_id).cloned() else {
        return;
    };
    let start = now();
    loop {
        let ending = runtime.ending.load(Ordering::Relaxed)
            && runtime.info.lock().unwrap().status == "running";
        let reconnecting = runtime.reconnect.lock().unwrap().running;
        if !(ending || reconnecting) || now().saturating_sub(start) >= 20_000 {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// 沿著 `replaces` 找最新接替這個會話的會話：在成員自己的會話頁按「恢复」、改模型或改配置、重新連接
/// 都會開新的會話取代舊的。沒有接替的傳回 `None`。
fn latest_replacement(store: &Store, session_id: &str) -> Option<SessionInfo> {
    let mut current = session_id.to_string();
    let mut latest: Option<SessionInfo> = None;
    let mut seen = HashSet::new();
    while seen.insert(current.clone()) {
        let next: Option<String> = {
            let conn = store.0.lock().unwrap();
            conn.query_row(
                "SELECT data FROM sessions WHERE json_extract(data, '$.replaces') = ?1
                 ORDER BY json_extract(data, '$.createdAt') DESC, rowid DESC LIMIT 1",
                params![current],
                |row| row.get(0),
            )
            .optional()
            .ok()
            .flatten()
        };
        let Some(info) = next.and_then(|raw| serde_json::from_str::<SessionInfo>(&raw).ok()) else {
            break;
        };
        current = info.id.clone();
        latest = Some(info);
    }
    latest
}

/// 有這個會話的團隊（含已歸檔的）。
fn teams_of_session(store: &Store, session_id: &str) -> Vec<String> {
    let conn = store.0.lock().unwrap();
    let Ok(mut stmt) = conn.prepare("SELECT team_id FROM team_members WHERE session_id = ?1")
    else {
        return Vec::new();
    };
    stmt.query_map(params![session_id], |row| row.get::<_, String>(0))
        .map(|rows| rows.filter_map(|row| row.ok()).collect())
        .unwrap_or_default()
}

/// 團隊成員的會話要帶的環境變數：Leader 照它用 `tap-code-server team …` 協調子命令。
fn team_env(team_id: &str, role: &str) -> Vec<(String, String)> {
    vec![
        ("TAP_CODE_TEAM_ID".to_string(), team_id.to_string()),
        ("TAP_CODE_TEAM_ROLE".to_string(), role.to_string()),
    ]
}

/// 會話持久化的所屬團隊與成員名稱。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionTeam {
    pub team_id: String,
    pub team_name: String,
    pub member_name: String,
}

/// 接替 `previous` 的會話要帶的團隊環境變數（`previous` 不是未歸檔團隊的成員時是空的）。由
/// `sessions.rs` 的 `create_in_env` 在恢復、重新連接、改模型或配置開新的會話時呼叫。
pub fn replacement_env(store: &Store, previous: &str) -> Vec<(String, String)> {
    match find_active_team_of_session(store, previous) {
        Ok(Some((team, member))) => team_env(&team.id, &member.role),
        _ => Vec::new(),
    }
}

/// 接替 `previous` 的會話出生時應帶上的團隊歸屬；僅當 `previous` 為未歸檔團隊的現任成員時回傳，
/// 已被接替過的舊祖先、已移出成員與已歸檔團隊一律回傳 `None`，避免將旁支一般會話誤標為團隊會話。
pub fn replacement_team(store: &Store, previous: &str) -> Option<SessionTeam> {
    match find_active_team_of_session(store, previous) {
        Ok(Some((team, member))) => Some(SessionTeam {
            team_id: team.id,
            team_name: team.name,
            member_name: member.display_name,
        }),
        _ => None,
    }
}

/// 計算目前資料庫中需要寫入、更新或清除團隊歸屬欄位的會話差異清單。
///
/// 歸屬範圍：僅限未歸檔團隊的現任成員、統籌席位（含凍結中交接候任），以及沿 `replaces`
/// 單向往回的祖先與現任種子單向往後的接替者；直接查詢全部有效 JSON 會話列，不受 `Store::sessions()` 1000 筆上限限制。
fn session_team_updates(store: &Store) -> Result<Vec<(String, Option<SessionTeam>)>> {
    store.5.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    struct SessionTeamRow {
        id: String,
        replaces: Option<String>,
        team_id: Option<String>,
        team_name: Option<String>,
        member_name: Option<String>,
        malformed_team_fields: bool,
    }

    let mut active_teams: HashMap<String, String> = HashMap::new();
    let mut seeds: HashMap<String, SessionTeam> = HashMap::new();
    let mut sessions: Vec<SessionTeamRow> = Vec::new();
    {
        let conn = store.0.lock().unwrap();
        let needs_scan: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM teams)
                 OR EXISTS(SELECT 1 FROM sessions WHERE json_valid(data) = 1
                           AND (json_type(data, '$.teamId') IS NOT NULL
                                OR json_type(data, '$.teamName') IS NOT NULL
                                OR json_type(data, '$.memberName') IS NOT NULL))",
            [],
            |row| row.get(0),
        )?;
        if !needs_scan {
            return Ok(Vec::new());
        }

        let mut team_stmt =
            conn.prepare("SELECT id, name FROM teams WHERE status != 'archived'")?;
        for row in team_stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })? {
            let (id, name) = row?;
            active_teams.insert(id, name);
        }

        if !active_teams.is_empty() {
            let register =
                |target: &mut HashMap<String, SessionTeam>, sid: &str, info: SessionTeam| {
                    if sid.is_empty() || is_pending_session(sid) {
                        return;
                    }
                    match target.get(sid) {
                        Some(existing) if !existing.member_name.is_empty() => {}
                        _ => {
                            target.insert(sid.to_string(), info);
                        }
                    }
                };

            let mut member_stmt = conn.prepare(
                "SELECT m.team_id, m.session_id, m.display_name, m.role
                 FROM team_members m
                 JOIN teams t ON t.id = m.team_id
                 WHERE t.status != 'archived'
                 ORDER BY m.sort_order ASC, m.rowid ASC",
            )?;
            let mut leader_name_by_team: HashMap<String, String> = HashMap::new();
            for row in member_stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            })? {
                let (team_id, session_id, display_name, role) = row?;
                let Some(team_name) = active_teams.get(&team_id) else {
                    continue;
                };
                if role == "leader" && !leader_name_by_team.contains_key(&team_id) {
                    leader_name_by_team.insert(team_id.clone(), display_name.clone());
                }
                register(
                    &mut seeds,
                    &session_id,
                    SessionTeam {
                        team_id: team_id.clone(),
                        team_name: team_name.clone(),
                        member_name: display_name,
                    },
                );
            }

            let mut term_stmt = conn.prepare(
                "SELECT x.team_id, x.primary_session_id, x.deputy_session_id, x.effective_holder_id
                 FROM team_leader_terms x
                 JOIN teams t ON t.id = x.team_id
                 WHERE x.ended_at IS NULL AND t.status != 'archived'",
            )?;
            for row in term_stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                ))
            })? {
                let (team_id, primary, deputy, effective) = row?;
                let Some(team_name) = active_teams.get(&team_id) else {
                    continue;
                };
                let primary_label = leader_name_by_team
                    .get(&team_id)
                    .cloned()
                    .unwrap_or_else(|| "统筹".to_string());
                register(
                    &mut seeds,
                    &primary,
                    SessionTeam {
                        team_id: team_id.clone(),
                        team_name: team_name.clone(),
                        member_name: primary_label.clone(),
                    },
                );
                if let Some(dep) = deputy.as_deref() {
                    register(
                        &mut seeds,
                        dep,
                        SessionTeam {
                            team_id: team_id.clone(),
                            team_name: team_name.clone(),
                            member_name: "临时统筹".to_string(),
                        },
                    );
                }
                if let Some(eff) = effective.as_deref() {
                    let eff_label = if deputy.as_deref() == Some(eff) {
                        "临时统筹".to_string()
                    } else {
                        primary_label
                    };
                    register(
                        &mut seeds,
                        eff,
                        SessionTeam {
                            team_id: team_id.clone(),
                            team_name: team_name.clone(),
                            member_name: eff_label,
                        },
                    );
                }
            }

            let mut work_stmt = conn.prepare(
                "SELECT x.team_id, x.direction, w.target_session_id
                 FROM team_leader_leave_work w
                 JOIN team_leader_transfers x ON x.id = w.operation_id
                 JOIN teams t ON t.id = x.team_id
                 WHERE x.state = 'frozen' AND w.target_owned = 1
                   AND w.target_session_id IS NOT NULL AND t.status != 'archived'",
            )?;
            for row in work_stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })? {
                let (team_id, direction, target_sid) = row?;
                let Some(team_name) = active_teams.get(&team_id) else {
                    continue;
                };
                let label = if direction == "outbound" {
                    "临时统筹".to_string()
                } else {
                    leader_name_by_team
                        .get(&team_id)
                        .cloned()
                        .unwrap_or_else(|| "统筹".to_string())
                };
                register(
                    &mut seeds,
                    &target_sid,
                    SessionTeam {
                        team_id,
                        team_name: team_name.clone(),
                        member_name: label,
                    },
                );
            }
        }

        let mut sess_stmt = conn.prepare(
            "SELECT id,
                    CASE WHEN json_type(data, '$.replaces') = 'text' THEN json_extract(data, '$.replaces') END,
                    CASE WHEN json_type(data, '$.teamId') = 'text' THEN json_extract(data, '$.teamId') END,
                    CASE WHEN json_type(data, '$.teamName') = 'text' THEN json_extract(data, '$.teamName') END,
                    CASE WHEN json_type(data, '$.memberName') = 'text' THEN json_extract(data, '$.memberName') END,
                    (
                        (json_type(data, '$.teamId') IS NOT NULL AND json_type(data, '$.teamId') != 'text')
                        OR (json_type(data, '$.teamName') IS NOT NULL AND json_type(data, '$.teamName') != 'text')
                        OR (json_type(data, '$.memberName') IS NOT NULL AND json_type(data, '$.memberName') != 'text')
                    ) AS bad_team,
                    (json_type(data, '$.replaces') IS NOT NULL AND json_type(data, '$.replaces') != 'text') AS bad_replaces
             FROM sessions
             WHERE json_valid(data) = 1",
        )?;
        for row in sess_stmt.query_map([], |row| {
            Ok((
                SessionTeamRow {
                    id: row.get(0)?,
                    replaces: row.get(1)?,
                    team_id: row.get(2)?,
                    team_name: row.get(3)?,
                    member_name: row.get(4)?,
                    malformed_team_fields: row.get(5)?,
                },
                row.get::<_, bool>(6)?,
            ))
        })? {
            let (parsed, bad_replaces) = row?;
            if parsed.malformed_team_fields || bad_replaces {
                crate::log_warn!(
                    "会话 {} 的团队或接替字段类型异常，已按默认值处理",
                    parsed.id
                );
            }
            sessions.push(parsed);
        }
    }

    if sessions.is_empty() {
        return Ok(Vec::new());
    }

    let by_id: HashMap<&str, &SessionTeamRow> =
        sessions.iter().map(|s| (s.id.as_str(), s)).collect();
    let mut children: HashMap<&str, Vec<&str>> = HashMap::new();
    for session in &sessions {
        if let Some(replaces) = session
            .replaces
            .as_deref()
            .filter(|id| !id.is_empty() && !is_pending_session(id))
        {
            children
                .entry(replaces)
                .or_default()
                .push(session.id.as_str());
        }
    }

    let mut desired: HashMap<String, SessionTeam> = seeds.clone();
    let mut put = |sid: &str, info: &SessionTeam| {
        if sid.is_empty() || is_pending_session(sid) {
            return;
        }
        match desired.get(sid) {
            Some(existing) if !existing.member_name.is_empty() => {}
            _ => {
                desired.insert(sid.to_string(), info.clone());
            }
        }
    };

    // 方向一：從每個現任種子沿 `replaces` 單向往回走祖先，不從祖先往下擴散到其他旁支。
    for (seed_id, info) in &seeds {
        let mut visited = HashSet::from([seed_id.as_str()]);
        let mut current = by_id.get(seed_id.as_str()).copied();
        while let Some(node) = current {
            let Some(parent_id) = node
                .replaces
                .as_deref()
                .filter(|id| !id.is_empty() && !is_pending_session(id))
            else {
                break;
            };
            if !visited.insert(parent_id) {
                break;
            }
            put(parent_id, info);
            current = by_id.get(parent_id).copied();
        }
    }

    // 方向二：從每個現任種子沿 `replaces` 單向往後走接替者（僅限種子或其後代，不含祖先的旁支）。
    for (seed_id, info) in &seeds {
        let mut visited = HashSet::from([seed_id.as_str()]);
        let mut queue = std::collections::VecDeque::from([seed_id.as_str()]);
        while let Some(current_id) = queue.pop_front() {
            let Some(next_list) = children.get(current_id) else {
                continue;
            };
            for &child_id in next_list {
                if !visited.insert(child_id) {
                    continue;
                }
                put(child_id, info);
                queue.push_back(child_id);
            }
        }
    }

    let mut updates = Vec::new();
    for session in &sessions {
        let target = desired.get(&session.id).cloned();
        let current_match = !session.malformed_team_fields
            && match (
                &target,
                &session.team_id,
                &session.team_name,
                &session.member_name,
            ) {
                (Some(t), Some(cid), Some(cname), Some(cmember)) => {
                    t.team_id == *cid && t.team_name == *cname && t.member_name == *cmember
                }
                (None, None, None, None) => true,
                _ => false,
            };
        if !current_match {
            updates.push((session.id.clone(), target));
        }
    }
    Ok(updates)
}

/// 啟動開啟資料庫時將舊資料中的未歸檔團隊會話回填 `teamId`、`teamName`、`memberName`，並清理已歸檔或已移出殘留。
pub fn migrate_session_teams(store: &Store) -> Result<()> {
    let updates = session_team_updates(store)?;
    if updates.is_empty() {
        return Ok(());
    }
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    for (id, team) in updates {
        match team {
            Some(t) => {
                tx.execute(
                    "UPDATE sessions SET data = json_set(data, '$.teamId', ?2, '$.teamName', ?3, '$.memberName', ?4)
                     WHERE id = ?1 AND json_valid(data) = 1",
                    params![id, t.team_id, t.team_name, t.member_name],
                )?;
            }
            None => {
                tx.execute(
                    "UPDATE sessions SET data = json_remove(data, '$.teamId', '$.teamName', '$.memberName')
                     WHERE id = ?1 AND json_valid(data) = 1",
                    params![id],
                )?;
            }
        }
    }
    tx.commit()?;
    store.bump_sessions_catalog();
    Ok(())
}

/// 團隊或成員狀態變更後，同步受影響會話的執行期記憶體快照與 SQLite 團隊歸屬欄位。
pub fn sync_session_teams(sessions: &Manager, store: &Store) -> Result<()> {
    let updates = session_team_updates(store)?;
    sessions.apply_session_team_updates(&updates)
}

/// 容錯同步會話所屬團隊欄位：失敗時僅記錄警告日誌，不阻斷團隊或會話主流程。
pub fn try_sync_session_teams(sessions: &Manager, store: &Store) {
    if let Err(error) = sync_session_teams(sessions, store) {
        crate::log_warn!("同步会话所属团队字段失败：{error:#}");
    }
}

/// 接替 `previous` 的會話 `next` 已建立：團隊成員、任務與時間線改指新的會話，之後的訊息、審批投影與
/// 單輪摘要送到新的會話（原本一直指著已結束的舊會話）。由 `sessions.rs` 的
/// `create_in_env` 呼叫；呼叫的一方不能拿著任何團隊的 `write`。
pub fn adopt_replacement(store: &Store, previous: &str, next: &str) {
    let teams = teams_of_session(store, previous);
    if teams.is_empty() {
        return;
    }
    for team_id in &teams {
        let locks = team_locks(team_id);
        let _write = hold(&locks.write);
        if let Err(error) = replace_member_session(store, team_id, previous, next) {
            crate::log_warn!("团队成员未能改指新的会话：{error:#}");
        }
    }
    clear_turn_tracker(previous);
    bump_revision();
}

/// 確保目標成員對應的原生 CLI 會話處於執行中：
/// - 已運行：直接沿用原會話 ID（若殘留休眠標記則一併清除）；
/// - 已被接替（恢復、重新連接、改模型或配置）：改指最新的接替會話，它在跑就沿用；
/// - 待啟動（`pending:`）：首次按需建立原生會話並以「团队名-角色名」命名，原子替換資料庫參照；
/// - 休眠或已結束：透過 `restore_with_env` 接續原對話上下文與 worktree 恢復執行並替換參照。
///
/// 呼叫的一方要拿著團隊的 `slow`、不能拿著 `write`：啟動 CLI 要幾秒（建 worktree、問 `--version`），
/// 接替的會話建好時 `adopt_replacement` 也要拿 `write`。
fn ensure_member_running(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    member: &mut TeamMemberRecord,
) -> Result<(String, WakeKind)> {
    ensure_member_running_with(sessions, store, team, member, false)
}

/// `force`：使用者在頁面上選了「仍然启动」，喚醒前檢查不擋（見 `admission::admit`）。
fn ensure_member_running_with(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    member: &mut TeamMemberRecord,
    force: bool,
) -> Result<(String, WakeKind)> {
    anyhow::ensure!(
        !store.leader_input_frozen(&member.session_id)?,
        "统筹交接期间不能唤醒此会话"
    );
    let locks = team_locks(&team.id);
    let mut kind = WakeKind::AlreadyRunning;
    if !is_pending_session(&member.session_id) {
        wait_settled(sessions, &member.session_id);
        if let Some(next) = latest_replacement(store, &member.session_id) {
            let _write = hold(&locks.write);
            replace_member_session(store, &team.id, &member.session_id, &next.id)?;
            clear_turn_tracker(&member.session_id);
            member.agent = next.agent;
            member.args = next.args;
            member.profile = next.profile;
            member.session_id = next.id;
            member.sleeping_at = None;
            kind = WakeKind::Adopted;
        }
        if running_runtime(sessions, &member.session_id).is_some() {
            if member.sleeping_at.is_some() {
                let _write = hold(&locks.write);
                set_member_sleeping(store, &team.id, &member.session_id, None)?;
                member.sleeping_at = None;
                kind = WakeKind::Adopted;
            }
            if kind != WakeKind::AlreadyRunning {
                bump_revision();
            }
            admission::clear_member(store, &team.id, &member.session_id);
            return Ok((member.session_id.clone(), kind));
        }
    }
    let old_sid = member.session_id.clone();
    // 先確認所選 CLI 存在且可用，再做喚醒前檢查：避免把不存在的 CLI 收進等待資源佇列。
    let agent_info = sessions.agent(&member.agent).with_context(|| {
        format!(
            "成员「{}」所选的 CLI（{}）不存在",
            member.display_name, member.agent
        )
    })?;
    if !agent_info.available {
        bail!(
            "成员「{}」所选的 {} 尚未安装或不可用，请改选本机可用的 CLI",
            member.display_name,
            agent_info.name
        );
    }

    // 真的要啟動或恢復之前：本機記憶體、slice 餘量或同時喚醒人數不符時不喚醒。
    let admit = admission::admit(sessions, store, team, member, force)?;

    // 放行後已計入 launching（供跨團隊 maxAwakeMembers 計數）；任何提早返回路徑皆透過 Drop 清除避免殘留。
    struct LaunchGuard<'a> {
        store: &'a Store,
        team_id: &'a str,
        initial_sid: String,
    }
    impl Drop for LaunchGuard<'_> {
        fn drop(&mut self) {
            admission::finish_launching(self.store, self.team_id, &self.initial_sid);
        }
    }
    let _launch_guard = LaunchGuard {
        store,
        team_id: &team.id,
        initial_sid: old_sid.clone(),
    };

    let session_label = member_session_name(&team.name, &member.display_name);

    // 分支 A：已有原生會話但已休眠／結束，優先恢復原對話與 worktree。
    if !is_pending_session(&old_sid) && store.session(&old_sid).is_ok() {
        let was_sleeping = member.sleeping_at.is_some();
        let info = sessions
            .restore_with_env(&old_sid, team_env(&team.id, &member.role))
            .with_context(|| format!("恢复成员「{}」的会话失败", member.display_name))?;
        if store.session_name(&info.id).is_none() {
            let _ = sessions.rename(&info.id, Some(&session_label));
        }
        let _write = hold(&locks.write);
        // 接替的會話建好時已改指過（`adopt_replacement`）；舊資料或沒對上的再改一次。
        replace_member_session(store, &team.id, &old_sid, &info.id)?;
        clear_turn_tracker(&old_sid);
        member.session_id = info.id.clone();
        member.sleeping_at = None;
        let reason = if was_sleeping {
            "休眠会话"
        } else {
            "已结束会话"
        };
        let _ = append_event(
            store,
            &team.id,
            "system",
            Some(&info.id),
            None,
            json!({
                "text": format!("已自动恢复成员「{}」的{reason}", member.display_name),
            }),
        );
        append_admission_event(store, &team.id, &info.id, &member.display_name, &admit);
        admission::clear_member(store, &team.id, &info.id);
        bump_revision();
        return Ok((info.id, WakeKind::Resumed));
    }

    // 分支 B：首次按需啟動（或舊會話已被外部刪除），建立新的原生會話並命名。
    let project = find_project(store, &team.project_id)?;
    let use_wt = member.use_worktree
        && team.auto_worktree
        && project_supports_worktree(std::path::Path::new(&project.path));
    let launch = Launch {
        project_id: team.project_id.clone(),
        agent: member.agent.clone(),
        args: member.args.clone(),
        title: Some(session_label.clone()),
        cols: None,
        rows: None,
        initial_prompt: None,
        replaces: None,
        // 成員的會話被刪掉後重新啟動時，舊的 worktree 與分支還在：改用下一個名稱，不接回舊的（裡面可能是別的對話
        // 做到一半的改動，新的對話不知道），舊的留給使用者自己看、自己刪。
        worktree: use_wt.then(|| crate::worktree::Request {
            name: crate::worktree::free_name(
                std::path::Path::new(&project.path),
                &worktree_name(
                    &team.id,
                    &member.display_name,
                    member.sort_order.max(0) as usize,
                ),
            ),
            base: None,
        }),
        fork_of: None,
        parent: None,
        compare: None,
        profile: member.profile.clone(),
        origin: None,
        review_of: None,
        automation: None,
        aside: false,
        ..Default::default()
    };
    let info = sessions
        .create_team_session_with_window(
            launch,
            team_env(&team.id, &member.role),
            SessionTeam {
                team_id: team.id.clone(),
                team_name: team.name.clone(),
                member_name: member.display_name.clone(),
            },
            member.context_window,
        )
        .with_context(|| format!("启动成员「{}」的会话失败", member.display_name))?;
    let _ = sessions.rename(&info.id, Some(&session_label));
    let _write = hold(&locks.write);
    replace_member_session(store, &team.id, &old_sid, &info.id)?;
    // 新的對話不記得之前的團隊說明：統籌下次收到團隊的訊息時重新送。
    set_briefed(store, &team.id, &info.id, None)?;
    clear_turn_tracker(&old_sid);
    member.session_id = info.id.clone();
    member.sleeping_at = None;
    let branch_note = info
        .worktree
        .as_ref()
        .map(|w| format!("，分支 {}", w.branch))
        .unwrap_or_default();
    let _ = append_event(
        store,
        &team.id,
        "system",
        Some(&info.id),
        None,
        json!({
            "text": format!("已启动成员「{}」（{}{branch_note}）", member.display_name, agent_info.name),
        }),
    );
    append_admission_event(store, &team.id, &info.id, &member.display_name, &admit);
    admission::clear_member(store, &team.id, &info.id);
    mark_unmerged_stale(&team.id);
    bump_revision();
    Ok((info.id, WakeKind::Launched))
}

/// 放行等待中的成員或使用者強制喚醒後，在時間線補記一行原因。
fn append_admission_event(
    store: &Store,
    team_id: &str,
    session_id: &str,
    member_name: &str,
    outcome: &admission::AdmitOutcome,
) {
    match outcome {
        admission::AdmitOutcome::Allowed => {}
        admission::AdmitOutcome::AllowedAfterWait => {
            let _ = append_event(
                store,
                team_id,
                "system",
                Some(session_id),
                None,
                json!({
                    "text": format!("资源已恢复，已放行并唤醒成员「{member_name}」"),
                    "admissionAction": "released",
                }),
            );
        }
        admission::AdmitOutcome::Forced { bypassed } => {
            let text = match bypassed {
                Some(reason) => {
                    format!("已强制唤醒成员「{member_name}」（跳过资源检查：{reason}）")
                }
                None => format!("已强制唤醒成员「{member_name}」"),
            };
            let _ = append_event(
                store,
                team_id,
                "system",
                Some(session_id),
                None,
                json!({
                    "text": text,
                    "admissionAction": "forced",
                }),
            );
        }
    }
}

/// 把一段話排進成員會話的佇列（CLI 空下來時送出）。會話不在執行時直接回錯，不再推進已結束會話的
/// 佇列卻回成功。傳回送進去時 CLI 是不是正在忙（訊息要排隊等）。
#[cfg(test)]
fn deliver_to_session(sessions: &Manager, session_id: &str, text: &str) -> Result<bool> {
    deliver_parts(sessions, session_id, &[text.to_string()], None)
}

#[cfg(test)]
fn deliver_parts(
    sessions: &Manager,
    session_id: &str,
    texts: &[String],
    notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
) -> Result<bool> {
    deliver_parts_guarded(
        sessions,
        session_id,
        texts,
        crate::queue::QueueOrigin::User,
        notice,
        None,
        None,
    )
}

#[cfg(test)]
fn deliver_parts_guarded(
    sessions: &Manager,
    session_id: &str,
    texts: &[String],
    origin: crate::queue::QueueOrigin,
    notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
    leader_auth: Option<LeaderInputAuth<'_>>,
    route: Option<&leadership::Route>,
) -> Result<bool> {
    deliver_parts_guarded_with_origins(
        sessions,
        session_id,
        texts,
        origin,
        notice,
        None,
        leader_auth,
        route,
    )
}

#[allow(clippy::too_many_arguments)]
fn deliver_parts_guarded_with_origins(
    sessions: &Manager,
    session_id: &str,
    texts: &[String],
    origin: crate::queue::QueueOrigin,
    notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
    origins: Option<&[crate::message_origin::QueuedOrigin]>,
    leader_auth: Option<LeaderInputAuth<'_>>,
    route: Option<&leadership::Route>,
) -> Result<bool> {
    let runtime = running_runtime(sessions, session_id)
        .context("成员会话未在运行，消息未送达，请先唤醒成员后重试")?;
    let was_busy = runtime.enqueue_team_parts_routed_with_origins(
        texts,
        now(),
        origin,
        notice,
        origins,
        leader_auth,
        route,
    )?;
    sessions.changed.notify_waiters();
    Ok(was_busy)
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct WakeQuery {
    /// 使用者在喚醒前檢查不通過的對話框裡選了「仍然启动」。
    #[serde(default)]
    force: bool,
}

async fn wake_member(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
    Query(wake): Query<WakeQuery>,
) -> std::result::Result<Json<Value>, axum::response::Response> {
    let state_first = Arc::clone(&state);
    let id_first = id.clone();
    let outcome = tokio::task::spawn_blocking(move || -> Result<Option<(String, bool)>> {
        let locks = team_locks(&id_first);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(&state_first.store, &id_first)? else {
            return Ok(None);
        };
        let mut members = load_members(&state_first.store, &id_first)?;
        let Some(member) = members.iter_mut().find(|m| m.session_id == session_id) else {
            bail!("成员不在团队中");
        };
        let (real_id, _) = ensure_member_running_with(
            &state_first.sessions,
            &state_first.store,
            &team,
            member,
            wake.force,
        )?;
        let has_parked = !member.on_vacation()
            && !parked_pending_tasks(&state_first.store, &id_first, &real_id)?.is_empty();
        Ok(Some((real_id, has_parked)))
    })
    .await
    .map_err(|error| {
        ApiError(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("团队操作意外中止：{error}"),
        )
        .into_response()
    })?;

    let (real_id, has_parked) = match outcome {
        Ok(Some(v)) => v,
        Ok(None) => {
            return Err(ApiError(StatusCode::NOT_FOUND, "团队不存在".into()).into_response())
        }
        Err(error) => {
            if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                return Err((
                    StatusCode::CONFLICT,
                    Json(json!({
                        "code": "waiting_resources",
                        "error": waiting.wait_reason,
                        "detail": waiting.detail,
                    })),
                )
                    .into_response());
            }
            return Err(api_error(error).into_response());
        }
    };

    // 手動（或強制）喚醒成功後，若有因等待資源而擱置的任務，立即送入佇列並清掉 wait_reason。
    let id_for_summary = id.clone();
    let real_for_summary = real_id.clone();
    let payload = blocking(move || -> Result<Option<Value>> {
        if has_parked {
            if let Err(error) = resume_parked_tasks(
                &state.sessions,
                &state.store,
                &id_for_summary,
                &real_for_summary,
            ) {
                crate::log_warn!("唤醒成员后未能送达排队任务：{error:#}");
            }
        }
        let Some(team) = load_team(&state.store, &id_for_summary)? else {
            return Ok(None);
        };
        let summary = build_summary(&state, team)?;
        Ok(Some(json!({
            "sessionId": real_for_summary,
            "summary": summary,
        })))
    })
    .await
    .map_err(IntoResponse::into_response)?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()).into_response())?;
    Ok(Json(payload))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MemberVacationRequest {
    #[serde(default)]
    until: Option<u64>,
}

/// 休假中的成員此刻是否閒置、可以直接休眠（不需要等 `idle_sleep_minutes`）。
fn can_vacation_sleep(rt: &Runtime, now_ms: u64) -> bool {
    let cli = rt.cli.lock().unwrap().map(|(s, _)| s);
    let shells = rt.cli_extra.lock().unwrap().detail.shells;
    let tasks = !rt.step.lock().unwrap().tasks.is_empty();
    let queue = rt.queue.lock().unwrap();
    cli == Some(CliState::Idle)
        && !shells
        && !tasks
        && rt.approvals.lock().unwrap().is_empty()
        && !queue.waiting()
        && queue.at_rest(now_ms)
        && rt.sending.load(Ordering::Relaxed) == 0
        && !rt.typing.load(Ordering::Relaxed)
}

/// 休假開始時（已持有 `slow` 與 `write`）若成員閒置則立即休眠；正在工作則不打斷。
fn sleep_vacation_member(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    member: &mut TeamMemberRecord,
    now_ms: u64,
) -> bool {
    if member.sleeping_at.is_some()
        || leadership::is_leadership_seat(&member.role)
        || !member.on_vacation()
    {
        return false;
    }
    let Some(rt) = running_runtime(sessions, &member.session_id) else {
        return false;
    };
    if !can_vacation_sleep(&rt, now_ms) || watchdog::unfinished(store, team_id, &member.session_id)
    {
        return false;
    }
    if sessions.terminate(&member.session_id).is_err() {
        return false;
    }
    let _ = set_member_sleeping(store, team_id, &member.session_id, Some(now_ms));
    member.sleeping_at = Some(now_ms);
    clear_turn_tracker(&member.session_id);
    true
}

/// 銷假的核心持久化與通知步驟（呼叫時已持有團隊的 `slow` 與 `write`）。傳回待恢復送達的擱置任務。
fn end_member_vacation_locked(
    store: &Store,
    team: &TeamRecord,
    member: &mut TeamMemberRecord,
    reason: &'static str,
    now_ms: u64,
) -> Result<Vec<TeamTask>> {
    let since = member.vacation_since;
    let until = member.vacation_until;
    set_member_vacation_db(store, &team.id, &member.session_id, None, None)?;
    member.vacation_since = None;
    member.vacation_until = None;
    let parked = parked_pending_tasks(store, &team.id, &member.session_id)?;
    let reason_label = if reason == "manual" {
        "手动销假"
    } else {
        "到期回归"
    };
    append_event(
        store,
        &team.id,
        "system",
        Some(&member.session_id),
        None,
        json!({
            "text": format!("「{}」已销假（{reason_label}）", member.display_name),
            "vacationAction": "end",
            "reason": reason,
            "memberName": member.display_name,
            "since": since,
            "until": until,
            "endedAt": now_ms,
        }),
    )?;
    let mut notice = format!(
        "成员「{}」已销假（{reason_label}），已恢复可分派状态。",
        member.display_name
    );
    if !parked.is_empty() {
        notice.push_str(&format!(
            "原队列中剩余的任务将自动恢复送达：{}。",
            paused_tasks_text(&parked)
        ));
    }
    queue_notice(
        store,
        team,
        member,
        Notice::vacation(member, NoticeKind::VacationEnded, notice),
    );
    Ok(parked)
}

/// 銷假後或資源恢復後，將該成員佇列中仍未轉派走的擱置任務喚醒並送達。不可在持有 `slow` 或 `write` 時呼叫。
fn resume_parked_tasks(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
) -> Result<usize> {
    struct FinishLaunch<'a> {
        store: &'a Store,
        team_id: &'a str,
        initial_session_id: &'a str,
        latest_session_id: Option<String>,
    }
    impl Drop for FinishLaunch<'_> {
        fn drop(&mut self) {
            admission::finish_launching(self.store, self.team_id, self.initial_session_id);
            if let Some(latest) = &self.latest_session_id {
                if latest != self.initial_session_id {
                    admission::finish_launching(self.store, self.team_id, latest);
                }
            }
        }
    }
    let mut finish = FinishLaunch {
        store,
        team_id,
        initial_session_id: session_id,
        latest_session_id: None,
    };
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let Some(team) = load_team(store, team_id)?.filter(|t| t.status != "archived") else {
        admission::clear_member(store, team_id, session_id);
        return Ok(0);
    };
    let mut members = load_members(store, team_id)?;
    let Some(member) = members.iter_mut().find(|m| m.session_id == session_id) else {
        admission::clear_member(store, team_id, session_id);
        return Ok(0);
    };
    if member.on_vacation() {
        admission::clear_member(store, team_id, &member.session_id);
        return Ok(0);
    }
    let parked = parked_pending_tasks(store, team_id, &member.session_id)?;
    if parked.is_empty() {
        admission::clear_member(store, team_id, &member.session_id);
        return Ok(0);
    }
    let wake_result = ensure_member_running(sessions, store, &team, member);
    // 若喚醒途中採用了替代會話，member.session_id 已改為新 ID，須一併在結束時清掉啟動中標記。
    finish.latest_session_id = Some(member.session_id.clone());
    let (real_session_id, _) = match wake_result {
        Ok(result) => result,
        Err(error) => {
            if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                let _write = hold(&locks.write);
                {
                    let conn = store.0.lock().unwrap();
                    let _ = conn.execute(
                        "UPDATE team_tasks SET wait_reason = ?1
                         WHERE team_id = ?2 AND assignee_session_id = ?3 AND status = 'pending' AND queue_id IS NULL",
                        params![waiting.wait_reason, team_id, member.session_id],
                    );
                }
                let _ = record_wake_delayed(
                    store,
                    &team,
                    member,
                    waiting,
                    parked.first().map(|t| t.code.as_str()),
                    true,
                );
                bump_revision();
                return Ok(0);
            }
            // 非資源原因導致的啟動失敗：改寫任務的實際錯誤原因並進入指數退避，避免一直顯示「等待资源」與高頻重試。
            let raw_reason = describe(&error);
            let mut short_reason: String = raw_reason.chars().take(180).collect();
            if raw_reason.chars().count() > 180 {
                short_reason.push('…');
            }
            let (first_or_changed, delay_ms) = admission::record_launch_failure(
                store,
                team_id,
                &member.session_id,
                &short_reason,
                now(),
            );
            let retry_mins = (delay_ms / 60_000).max(1);
            let fail_wait = format!(
                "{}{short_reason}（将于 {retry_mins} 分钟后重试）",
                admission::LAUNCH_FAILED_PREFIX
            );
            {
                let _write = hold(&locks.write);
                {
                    let conn = store.0.lock().unwrap();
                    let _ = conn.execute(
                        "UPDATE team_tasks SET wait_reason = ?1
                         WHERE team_id = ?2 AND assignee_session_id = ?3 AND status = 'pending' AND queue_id IS NULL",
                        params![fail_wait, team_id, member.session_id],
                    );
                }
                if first_or_changed {
                    let _ = append_event(
                        store,
                        &team.id,
                        "system",
                        Some(&member.session_id),
                        None,
                        json!({
                            "text": format!(
                                "成员「{}」唤醒失败（{short_reason}），将于 {retry_mins} 分钟后自动重试",
                                member.display_name
                            ),
                            "admissionAction": "launch_failed",
                            "waitReason": fail_wait,
                        }),
                    );
                    queue_notice(
                        store,
                        &team,
                        member,
                        Notice::wake_delayed(
                            member,
                            format!(
                                "成员「{}」唤醒失败（{short_reason}），任务暂留在队列，将于 {retry_mins} 分钟后自动重试。",
                                member.display_name
                            ),
                        ),
                    );
                }
                bump_revision();
            }
            return Err(error);
        }
    };
    let _write = hold(&locks.write);
    // 喚醒期間任務可能已被轉派或取消，或成員再次被設為休假：拿到 write 後以最新狀態為準。
    let latest_member = load_members(store, team_id)?
        .into_iter()
        .find(|m| m.session_id == real_session_id);
    if latest_member.is_none_or(|m| m.on_vacation()) {
        return Ok(0);
    }
    let session_branch = store
        .session(&real_session_id)
        .ok()
        .and_then(|s| s.worktree)
        .map(|w| w.branch);
    let pending = parked_pending_tasks(store, team_id, &real_session_id)?;
    let mut resumed = 0usize;
    for mut task in pending {
        if task.worktree_branch.is_none() {
            task.worktree_branch = session_branch.clone();
        }
        let (prompt, kind) = pending_resume_prompt(store, team_id, &task).unwrap_or_else(|| {
            (
                task_text(&task.code, &task.title, task.prompt.as_deref()),
                "resume".to_string(),
            )
        });
        let briefing = task_briefing_meta(sessions, store, &team, &real_session_id)?;
        enqueue_task_attempt(
            sessions,
            &task,
            briefing.as_ref(),
            &prompt,
            &kind,
            |conn, queue| write_task_requeue(conn, &task, queue),
        )?;
        resumed += 1;
    }
    if resumed > 0 {
        bump_revision();
    }
    Ok(resumed)
}

fn set_member_vacation_at(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
    until: Option<u64>,
    now_ms: u64,
) -> Result<Option<TeamRecord>> {
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let _write = hold(&locks.write);
    let Some(team) = load_team(store, team_id)? else {
        return Ok(None);
    };
    if team.status == "archived" {
        bail!("团队已归档，无法设置休假");
    }
    let mut members = load_members(store, team_id)?;
    let Some(member) = members.iter_mut().find(|m| m.session_id == session_id) else {
        bail!("成员不在团队中");
    };
    if leadership::is_leadership_seat(&member.role) {
        bail!("统筹不能休假");
    }
    if let Some(until) = until {
        if until <= now_ms {
            bail!("回归时间必须晚于当前时间");
        }
    }
    let already = member.on_vacation();
    let since = member.vacation_since.unwrap_or(now_ms);
    let changed = !already || member.vacation_until != until;
    set_member_vacation_db(store, team_id, session_id, Some(since), until)?;
    member.vacation_since = Some(since);
    member.vacation_until = until;

    let paused = park_member_pending_tasks(store, sessions, team_id, session_id)?;
    admission::clear_member(store, team_id, session_id);
    let _ = sleep_vacation_member(sessions, store, team_id, member, now_ms);

    if changed {
        let event_text = match (already, until) {
            (false, Some(until)) => format!(
                "「{}」开始休假，至 {} 回归",
                member.display_name,
                format_utc_iso(until)
            ),
            (false, None) => format!("「{}」开始休假，需手动销假", member.display_name),
            (true, Some(until)) => format!(
                "「{}」更新休假回归时间，至 {} 回归",
                member.display_name,
                format_utc_iso(until)
            ),
            (true, None) => format!("「{}」更新休假设置，需手动销假", member.display_name),
        };
        let paused_json: Vec<Value> = paused
            .iter()
            .map(|task| json!({ "id": task.id, "code": task.code, "title": task.title }))
            .collect();
        let mut payload = json!({
            "text": event_text,
            "vacationAction": if already { "update" } else { "start" },
            "memberName": member.display_name,
            "since": since,
            "until": until,
        });
        if !paused_json.is_empty() {
            payload["pausedTasks"] = Value::Array(paused_json);
        }
        append_event(store, team_id, "system", Some(session_id), None, payload)?;

        let mut notice = format!(
            "成员「{}」{}。",
            member.display_name,
            vacation_status_text(until)
        );
        if !paused.is_empty() {
            notice.push_str(&format!(
                "以下已排队任务已搁置，可转派其他成员：{}。",
                paused_tasks_text(&paused)
            ));
        }
        queue_notice(
            store,
            &team,
            member,
            Notice::vacation(member, NoticeKind::VacationStarted, notice),
        );
        bump_revision();
    }
    Ok(Some(team))
}

fn clear_member_vacation_at(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
    now_ms: u64,
) -> Result<Option<TeamRecord>> {
    let (team, should_resume) = {
        let locks = team_locks(team_id);
        let _slow = hold(&locks.slow);
        let _write = hold(&locks.write);
        let Some(team) = load_team(store, team_id)? else {
            return Ok(None);
        };
        if team.status == "archived" {
            bail!("团队已归档，无法销假");
        }
        let mut members = load_members(store, team_id)?;
        let Some(member) = members.iter_mut().find(|m| m.session_id == session_id) else {
            bail!("成员不在团队中");
        };
        if !member.on_vacation() {
            return Ok(Some(team));
        }
        anyhow::ensure!(
            !leadership::is_leadership_seat(&member.role),
            "统筹不能通过成员休假接口销假"
        );
        let parked = end_member_vacation_locked(store, &team, member, "manual", now_ms)?;
        bump_revision();
        (team, !parked.is_empty())
    };
    if should_resume {
        if let Err(error) = resume_parked_tasks(sessions, store, team_id, session_id) {
            crate::log_warn!("成员销假后未能恢复送达排队任务：{error:#}");
        }
    }
    Ok(Some(team))
}

async fn set_member_vacation(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
    Json(req): Json<MemberVacationRequest>,
) -> ApiResult<Json<TeamSummary>> {
    let summary = blocking(move || -> Result<Option<TeamSummary>> {
        let Some(team) = set_member_vacation_at(
            &state.sessions,
            &state.store,
            &id,
            &session_id,
            req.until,
            now(),
        )?
        else {
            return Ok(None);
        };
        Ok(Some(build_summary(&state, team)?))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(summary))
}

async fn clear_member_vacation(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
) -> ApiResult<Json<TeamSummary>> {
    let summary = blocking(move || -> Result<Option<TeamSummary>> {
        let Some(team) =
            clear_member_vacation_at(&state.sessions, &state.store, &id, &session_id, now())?
        else {
            return Ok(None);
        };
        Ok(Some(build_summary(&state, team)?))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(summary))
}

// ---------------------------------------------------------------------------------------------------------------------
// HTTP Handlers

async fn list_teams(
    State(state): State<Arc<AppState>>,
    Query(query): Query<detail::ListQuery>,
) -> ApiResult<Json<Value>> {
    let list = blocking(move || summaries(&state, query.slim())).await?;
    Ok(Json(json!({ "teams": list })))
}

async fn team_detail(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(query): Query<DetailQuery>,
) -> ApiResult<Json<detail::Reply>> {
    let reply = blocking(move || match load_team(&state.store, &id)? {
        Some(record) => detail::reply(&state, record, &query).map(Some),
        None => Ok(None),
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(reply))
}

/// 團隊詳情：摘要、全部任務與最新一頁時間線（建立、升級團隊時回給頁面）。
fn latest_detail(state: &AppState, record: TeamRecord) -> Result<TeamDetail> {
    build_detail(state, record, EventWindow::Latest)
}

/// 完整的詳情：給還沒表示支援精簡的頁面，含全部任務、需求與批次。任務不帶派工全文：沒有
/// 頁面讀它，要看單一任務的完整內容走 `GET /teams/{id}/tasks/{task_id}`。
fn build_detail(state: &AppState, record: TeamRecord, window: EventWindow) -> Result<TeamDetail> {
    let team = record.clone();
    let snapshot = TaskSnapshot::load(&state.store, &team.id, TaskScope::All)?;
    let mut summary = summary_from_tasks(state, record, &snapshot)?;
    summary.requirements = snapshot.requirements.clone();
    summary.batches = snapshot.batches.clone();
    let tasks = detail::task_views(
        state,
        &team,
        &summary.effective_rules.heartbeat,
        &snapshot.attention,
        &snapshot.tasks,
    )?;
    let page = load_event_page(&state.store, &team.id, window, EVENT_PAGE)?;
    Ok(TeamDetail {
        summary,
        tasks,
        events: page.events,
        has_older: page.has_older,
        has_more: page.has_more,
    })
}

/// 任務的 JSON 加上 `waitReason`（喚醒前檢查不通過、任務留在佇列的原因；沒有時是 `null`）。不放進
/// `TeamTask`：那個結構建構的地方很多，等待原因只有頁面要看。
fn with_wait_reasons(store: &Store, team_id: &str, mut tasks: Vec<Value>) -> Result<Vec<Value>> {
    let reasons: Vec<Option<String>> = {
        let conn = store.0.lock().unwrap();
        let mut stmt = conn
            .prepare_cached("SELECT wait_reason FROM team_tasks WHERE team_id = ?1 AND id = ?2")?;
        tasks
            .iter()
            .map(|task| {
                let id = task["id"].as_str().unwrap_or_default();
                stmt.query_row([team_id, id], |row| row.get(0)).optional()
            })
            .map(|found| found.map(Option::flatten))
            .collect::<rusqlite::Result<_>>()?
    };
    for (task, reason) in tasks.iter_mut().zip(reasons) {
        if let Some(object) = task.as_object_mut() {
            object.insert("waitReason".into(), json!(reason));
        }
    }
    Ok(tasks)
}

/// 依團隊名稱與成員角色產生側欄顯示的會話名稱（`{团队名}-{角色名}`）。
/// 成員會話的預設標題「团队名-成员名」，截到會話名稱的上限 100 字（團隊名與成員名各可到 60 字，合起來超過時
/// `Manager::rename` 會拒絕，改名、團隊改名時標題就默默沒換）。
pub fn member_session_name(team_name: &str, member_name: &str) -> String {
    format!("{team_name}-{member_name}")
        .chars()
        .take(Manager::NAME_MAX)
        .collect()
}

/// 統籌休假時臨時統籌席位的名稱（`leader_leave` 插入代理席位時一律用它）：新增成員與改名不能用，免得跟代理席位撞名。
const RESERVED_MEMBER_NAME: &str = "临时统筹";

fn reject_reserved_name(name: &str) -> Result<()> {
    if name_key(name) == name_key(RESERVED_MEMBER_NAME) {
        bail!("「{RESERVED_MEMBER_NAME}」是统筹休假时使用的名称，请使用其他名称");
    }
    Ok(())
}

/// 檢查專案目錄是否具備建立 git worktree 的條件（有效倉庫、已有提交且主工作目錄在本地分支上）。
fn project_supports_worktree(project_path: &std::path::Path) -> bool {
    let bases = crate::worktree::bases(project_path);
    bases.repo && bases.commits && bases.branch.is_some()
}

/// 建好團隊時寫在時間線上的那一句：幾名成員、改用共用目錄（想要 worktree 但項目建不了）、什麼時候啟動、
/// 空閒多久休眠，各一段用「；」接起來（原本括號套括號）。
fn created_text(name: &str, members: usize, shared: bool, idle_sleep_minutes: u32) -> String {
    let mut parts = vec![format!("已创建团队「{name}」，共 {members} 名成员")];
    if shared {
        parts.push("当前项目不是 Git 仓库或没有提交，成员共用项目目录".to_string());
    }
    parts.push("成员在收到消息或任务时启动".to_string());
    if idle_sleep_minutes > 0 {
        parts.push(format!(
            "统筹以外的成员空闲 {idle_sleep_minutes} 分钟后自动休眠"
        ));
    }
    parts.join("；")
}

async fn create_team(
    State(state): State<Arc<AppState>>,
    Json(req): Json<CreateTeamRequest>,
) -> std::result::Result<impl IntoResponse, watchdog::Error> {
    let profile = watchdog::parse_profile(req.watchdog_profile.clone())?.unwrap_or_default();
    let detail = blocking(move || -> Result<TeamDetail> {
        // 新的團隊還沒有人知道它的 ID，不必拿鎖。
        let name = validate_name(&req.name, "团队名称")?;
        if req.members.len() < 2 {
            bail!("团队至少需要 2 名成员");
        }
        if req.members.len() > MAX_MEMBERS {
            bail!("团队最多支持 {MAX_MEMBERS} 名成员");
        }
        let project = find_project(&state.store, &req.project_id)?;
        let project_path = std::path::Path::new(&project.path);

        // 先預檢全部成員名稱與 CLI 可用性，建立階段只寫入待喚醒成員配置，不立即啟動 CLI。
        let mut prepared: Vec<(String, String, &CreateMemberSpec)> =
            Vec::with_capacity(req.members.len());
        let mut names = HashSet::new();
        for (idx, spec) in req.members.iter().enumerate() {
            if idx != 0 || spec.role.as_deref().map(str::trim) == Some("acting_leader") {
                leadership::validate_member_role(spec.role.as_deref())?;
            }
            validate_role_prompt(spec.role_prompt.as_deref())?;
            crate::sessions::check_window(spec.context_window)?;
            let member_name = validate_name(&spec.display_name, "成员名称")?;
            // 名稱重複時 `@成员` 與協調命令的 `--to` 認不出是誰。
            if !names.insert(name_key(&member_name)) {
                bail!("成员名称「{member_name}」重复，请为每名成员使用不同的名称");
            }
            let agent = state.sessions.agent(&spec.agent).with_context(|| {
                format!("成员「{member_name}」所选的 CLI（{}）不存在", spec.agent)
            })?;
            if !agent.available {
                bail!(
                    "成员「{member_name}」所选的 {} 尚未安装或不可用，请改选本机可用的 CLI",
                    agent.name
                );
            }
            let role = if idx == 0 {
                "leader".to_string()
            } else {
                spec.role
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("member")
                    .to_string()
            };
            prepared.push((member_name, role, spec));
        }

        // 若勾選自動 worktree 但該專案不滿足 git worktree 條件，安全降級為共享專案目錄協作。
        let wants_worktree = req.auto_worktree;
        let effective_worktree = wants_worktree && project_supports_worktree(project_path);
        let idle_sleep_minutes =
            clamp_idle_sleep(req.idle_sleep_minutes.unwrap_or(DEFAULT_IDLE_SLEEP_MINUTES));
        let rework_limit = req
            .rework_limit
            .map(validate_rework_limit)
            .transpose()?
            .unwrap_or(DEFAULT_REWORK_LIMIT);

        let team_id = Uuid::new_v4().to_string();
        let at = now();
        let record = TeamRecord {
            id: team_id.clone(),
            name: name.clone(),
            project_id: req.project_id.clone(),
            auto_worktree: effective_worktree,
            idle_sleep_minutes,
            notify_leader: req.notify_leader,
            require_plan_approval: req.require_plan_approval,
            rework_limit,
            watchdog_profile: profile,
            status: "active".to_string(),
            created_at: at,
            updated_at: at,
        };

        insert_team(&state.store, &record)?;
        if let Some(initial) = rules::TeamRules::initial_for_new_team() {
            rules::write_initial(&state.store.0.lock().unwrap(), &record.id, &initial)?;
        }
        let member_count = prepared.len();
        for (idx, (member_name, role, spec)) in prepared.into_iter().enumerate() {
            let use_wt = idx > 0 && spec.use_worktree && effective_worktree;
            insert_member(
                &state.store,
                &TeamMemberRecord {
                    team_id: team_id.clone(),
                    session_id: new_pending_session_id(),
                    display_name: member_name,
                    role,
                    use_worktree: use_wt,
                    sort_order: idx as i64,
                    agent: spec.agent.clone(),
                    args: spec.args.clone(),
                    profile: spec.profile.clone(),
                    context_window: spec
                        .context_window
                        .or_else(|| crate::sessions::window_arg(&spec.agent, &spec.args)),
                    role_prompt: validate_role_prompt(spec.role_prompt.as_deref())?,
                    sleeping_at: None,
                    vacation_since: None,
                    vacation_until: None,
                    color_index: None,
                },
            )?;
        }
        append_event(
            &state.store,
            &team_id,
            "system",
            None,
            None,
            json!({
                "text": created_text(
                    &name,
                    member_count,
                    wants_worktree && !effective_worktree,
                    idle_sleep_minutes,
                )
            }),
        )?;
        try_sync_session_teams(&state.sessions, &state.store);
        bump_revision();
        latest_detail(&state, record)
    })
    .await?;
    Ok((StatusCode::CREATED, Json(detail)))
}

async fn from_session(
    State(state): State<Arc<AppState>>,
    Path(session_id): Path<String>,
    Json(req): Json<FromSessionRequest>,
) -> ApiResult<impl IntoResponse> {
    let detail = blocking(move || -> Result<TeamDetail> {
        // 同一個會話同時按兩次升級：一次一個，後一次照前一次的結果檢查。
        let _upgrade = hold(&UPGRADE);
        let leader = state.store.session(&session_id).context("原会话不存在")?;
        // 已在進行中的團隊裡：不再升級（原本可以升級兩次，同一個會話同時屬於兩個團隊，
        // 審批只投影到一個、摘要投影兩次、休眠計時各自結束它）。
        if let Some((team, _)) = find_active_team_of_session(&state.store, &leader.id)? {
            bail!("此会话已属于团队「{}」，无法再次升级", team.name);
        }
        // 派出子會話之後原會話可能恢復過（ID 變了）：子會話記的是當時的 ID，沿著 `replaces` 往回找。
        let mut lineage = HashSet::from([leader.id.clone()]);
        let mut previous = leader.replaces.clone();
        while let Some(id) = previous.filter(|id| lineage.insert(id.clone())) {
            previous = state.store.session(&id).ok().and_then(|info| info.replaces);
        }
        let mut children: Vec<SessionInfo> = state
            .store
            .sessions()?
            .into_iter()
            .filter(|s| {
                !s.aside
                    && s.id != leader.id
                    && s.origin
                        .as_deref()
                        .is_some_and(|origin| lineage.contains(origin))
            })
            .collect();
        children.sort_by_key(|child| child.created_at);
        if children.is_empty() {
            bail!("此会话尚未派出子会话，无法升级为团队协作");
        }
        // 已在別的團隊裡的子會話不加入（一個會話只屬於一個進行中的團隊）。
        let mut elsewhere = 0usize;
        children.retain(|child| {
            let taken = find_active_team_of_session(&state.store, &child.id)
                .ok()
                .flatten()
                .is_some();
            elsewhere += usize::from(taken);
            !taken
        });
        if children.is_empty() {
            bail!("此会话派出的子会话都已属于其他团队，无法升级为团队协作");
        }
        // 沒填名稱時用原會話的標題，太長時截短（原本照原樣檢查，標題超過 60 字時回「请输入 1–60 字的团队名称」）。
        let team_name = match req.name.as_deref().filter(|s| !s.trim().is_empty()) {
            Some(name) => validate_name(name, "团队名称")?,
            None => match flat_title(&leader.title, NAME_MAX_CHARS) {
                title if title.is_empty() => "团队协作".to_string(),
                title => title,
            },
        };
        let team_id = Uuid::new_v4().to_string();
        let at = now();
        let record = TeamRecord {
            id: team_id.clone(),
            name: team_name.clone(),
            project_id: leader.project_id.clone(),
            auto_worktree: true,
            idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".to_string(),
            created_at: at,
            updated_at: at,
        };
        insert_team(&state.store, &record)?;
        if let Some(initial) = rules::TeamRules::initial_for_new_team() {
            rules::write_initial(&state.store.0.lock().unwrap(), &record.id, &initial)?;
        }
        insert_member(
            &state.store,
            &TeamMemberRecord {
                team_id: team_id.clone(),
                session_id: leader.id.clone(),
                display_name: "统筹".to_string(),
                role: "leader".to_string(),
                use_worktree: leader.worktree.is_some(),
                sort_order: 0,
                agent: leader.agent.clone(),
                args: leader.args.clone(),
                profile: leader.profile.clone(),
                context_window: leader.context_window,
                role_prompt: None,
                sleeping_at: None,
                vacation_since: None,
                vacation_until: None,
                color_index: None,
            },
        )?;
        let mut assignments = Vec::new();
        let mut names = HashSet::from([name_key("统筹")]);
        for (idx, child) in children.iter().enumerate() {
            // 子會話的標題可能相同：重複時接上序號，`@成员` 與協調命令才認得出是誰。
            let title = flat_title(&child.title, 24);
            let member_name = if title.is_empty() {
                unique_name(&format!("成员 {}", idx + 1), &mut names)
            } else {
                unique_name(&title, &mut names)
            };
            insert_member(
                &state.store,
                &TeamMemberRecord {
                    team_id: team_id.clone(),
                    session_id: child.id.clone(),
                    display_name: member_name.clone(),
                    role: "member".to_string(),
                    use_worktree: child.worktree.is_some(),
                    sort_order: (idx + 1) as i64,
                    agent: child.agent.clone(),
                    args: child.args.clone(),
                    profile: child.profile.clone(),
                    context_window: child.context_window,
                    role_prompt: None,
                    sleeping_at: None,
                    vacation_since: None,
                    vacation_until: None,
                    color_index: None,
                },
            )?;
            let code = next_task_code(&state.store, &team_id)?;
            let task = TeamTask {
                delivered_at: None,
                finished_at: None,
                id: Uuid::new_v4().to_string(),
                team_id: team_id.clone(),
                code: code.clone(),
                assignee_session_id: Some(child.id.clone()),
                title: child.title.clone(),
                prompt: None,
                status: if child.status == "running" {
                    "running".to_string()
                } else {
                    "done".to_string()
                },
                worktree_branch: child.worktree.as_ref().map(|w| w.branch.clone()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: at,
                updated_at: at,
            };
            insert_task(&state.store, &task)?;
            assignments.push(json!({
                "taskId": task.id,
                "code": code,
                "sessionId": child.id,
                "title": child.title,
            }));
        }
        let mut text = format!(
            "已将「{}」升级为团队协作，共 {} 个子会话",
            leader.title,
            children.len()
        );
        if elsewhere > 0 {
            text.push_str(&format!(
                "；另有 {elsewhere} 个子会话已属于其他团队，未加入"
            ));
        }
        append_event(
            &state.store,
            &team_id,
            "system",
            None,
            None,
            json!({ "text": text }),
        )?;
        append_event(
            &state.store,
            &team_id,
            "leader_plan",
            Some(&leader.id),
            None,
            json!({
                "text": format!("原会话派出的 {} 个子会话已加入团队：", children.len()),
                "assignments": assignments,
            }),
        )?;
        try_sync_session_teams(&state.sessions, &state.store);
        bump_revision();
        latest_detail(&state, record)
    })
    .await?;
    Ok((StatusCode::CREATED, Json(detail)))
}

async fn update_team(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<UpdateTeamRequest>,
) -> std::result::Result<Json<UpdateTeamReply>, watchdog::Error> {
    let profile = watchdog::parse_profile(req.watchdog_profile.clone())?;
    // 規則須先確認為 JSON 物件，詳細欄位在讀取已存設定後於 JSON 層遞迴合併並驗證（錯誤回 400）。
    if let Some(raw) = &req.rules {
        if !raw.is_object() {
            return Err(ApiError(StatusCode::BAD_REQUEST, "团队规则格式有误".into()).into());
        }
    }
    let raw_rules = req.rules.clone();
    let summary = blocking(move || -> Result<Option<UpdateTeamReply>> {
        // 歸檔時可能結束會話、清理 worktree（跑 git）：拿 `slow`，只在寫資料時拿 `write`。
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let Some(mut record) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        // 在寫入任何團隊改動之前先合併並驗證新規則，避免格式或數值錯誤造成部分寫入。
        let prepared_rules = if let Some(raw_rules) = raw_rules {
            let conn = state.store.0.lock().unwrap();
            let stored = rules::read(&conn, &id)?;
            let merged = rules::merge_and_parse(raw_rules, &stored.rules)?;
            Some((stored, merged))
        } else {
            None
        };
        let old_name = record.name.clone();
        if let Some(raw_name) = req.name.as_deref() {
            record.name = validate_name(raw_name, "团队名称")?;
        }
        if let Some(auto_wt) = req.auto_worktree {
            record.auto_worktree = auto_wt;
        }
        if let Some(sleep_mins) = req.idle_sleep_minutes {
            record.idle_sleep_minutes = clamp_idle_sleep(sleep_mins);
        }
        if let Some(notify) = req.notify_leader {
            record.notify_leader = notify;
        }
        if let Some(req_plan) = req.require_plan_approval {
            record.require_plan_approval = req_plan;
        }
        if let Some(raw_limit) = req.rework_limit {
            record.rework_limit = validate_rework_limit(raw_limit)?;
        }
        if let Some(archived) = req.archived {
            record.status = if archived {
                "archived".to_string()
            } else {
                "active".to_string()
            };
        }
        if let Some(profile) = profile { record.watchdog_profile = profile; }
        record.updated_at = now();
        {
            let _write = hold(&locks.write);
            let discard = !record.notify_leader || record.status == "archived";
            let update = |tx: &rusqlite::Connection| -> Result<()> {
            tx.execute(
                "UPDATE teams SET name = ?1, auto_worktree = ?2, idle_sleep_minutes = ?3, status = ?4, updated_at = ?5, notify_leader = ?6, watchdog_profile = ?8, require_plan_approval = ?9, rework_limit = ?10 WHERE id = ?7",
                params![
                    record.name,
                    if record.auto_worktree { 1 } else { 0 },
                    record.idle_sleep_minutes,
                    record.status,
                    record.updated_at as i64,
                    i64::from(record.notify_leader),
                    record.id,
                    record.watchdog_profile.as_str(),
                    i64::from(record.require_plan_approval),
                    record.rework_limit as i64,
                ],
            )?;
            if discard {
                tx.execute("DELETE FROM team_leader_notice_buffer WHERE team_id=?1",[&id])?;
                verify::clear_leader_notices(tx, &id, None)?;
            }
                Ok(())
            };
            if req.archived == Some(true) {
                leadership::handover::archive(&state.sessions,&state.store,&id,update)?;
            } else {
                let mut conn=state.store.0.lock().unwrap();
                let tx=conn.transaction()?;
                update(&tx)?;
                tx.commit()?;
            }
            // 關閉或歸檔時一併清除待送。
            if discard {
                notice::clear_notice_memory(&id);
                heartbeat::clear_team_cache(&id);
            }
        }
        if let Some((stored, merged)) = prepared_rules {
            let _write = hold(&locks.write);
            let saved = {
                let conn = state.store.0.lock().unwrap();
                let groups = merged.changed_groups(&stored.rules);
                if stored.explicit && groups.is_empty() {
                    None
                } else {
                    rules::write(&conn, &id, &merged)?;
                    Some(if groups.is_empty() {
                        "已启用团队规则".to_string()
                    } else {
                        format!("已更新团队规则：{}", groups.join("、"))
                    })
                }
            };
            if let Some(text) = saved {
                append_event(&state.store, &id, "system", None, None, json!({ "text": text }))?;
            }
        }
        if record.name != old_name || req.archived.is_some() {
            try_sync_session_teams(&state.sessions, &state.store);
        }
        // 團隊改名時，同步更新已啟動且仍使用預設「旧团队名-角色名」命名的成員會話。
        if record.name != old_name {
            if let Ok(members) = load_members(&state.store, &id) {
                for member in members {
                    if is_pending_session(&member.session_id) {
                        continue;
                    }
                    let expected_old = member_session_name(&old_name, &member.display_name);
                    let current = state.store.session_name(&member.session_id);
                    if current.is_none() || current.as_deref() == Some(expected_old.as_str()) {
                        let next_label = member_session_name(&record.name, &member.display_name);
                        let _ = state.sessions.rename(&member.session_id, Some(&next_label));
                    }
                }
            }
        }
        let archive = if req.archived == Some(true) {
            let members = load_members(&state.store, &id)?;
            let report = archive_members(
                &state.sessions,
                &state.store,
                &record,
                &members,
                req.terminate_sessions,
                req.cleanup_merged_worktrees,
            );
            if let Some(text) = report.text() {
                let _write = hold(&locks.write);
                let _ = append_event(
                    &state.store,
                    &id,
                    "system",
                    None,
                    None,
                    json!({ "text": text }),
                );
            }
            Some(report)
        } else {
            None
        };
        bump_revision();
        Ok(Some(UpdateTeamReply {
            summary: build_summary(&state, record)?,
            archive,
        }))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(summary))
}

async fn add_member(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(spec): Json<CreateMemberSpec>,
) -> ApiResult<impl IntoResponse> {
    let summary = blocking(move || -> Result<Option<TeamSummary>> {
        let locks = team_locks(&id);
        let _write = hold(&locks.write);
        let Some(record) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let existing = load_members(&state.store, &id)?;
        leadership::validate_member_role(spec.role.as_deref())?;
        crate::sessions::check_window(spec.context_window)?;
        if existing
            .iter()
            .filter(|m| m.role != "acting_leader")
            .count()
            >= MAX_MEMBERS
        {
            bail!("团队最多支持 {MAX_MEMBERS} 名成员");
        }
        let member_name = validate_name(&spec.display_name, "成员名称")?;
        reject_reserved_name(&member_name)?;
        if existing
            .iter()
            .any(|member| name_key(&member.display_name) == name_key(&member_name))
        {
            bail!("团队中已有名为「{member_name}」的成员，请使用其他名称");
        }
        let agent = state
            .sessions
            .agent(&spec.agent)
            .with_context(|| format!("成员「{member_name}」所选的 CLI（{}）不存在", spec.agent))?;
        if !agent.available {
            bail!(
                "成员「{member_name}」所选的 {} 尚未安装或不可用，请改选本机可用的 CLI",
                agent.name
            );
        }
        let project = find_project(&state.store, &record.project_id)?;
        let use_wt = spec.use_worktree
            && record.auto_worktree
            && project_supports_worktree(std::path::Path::new(&project.path));
        let role = spec
            .role
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("member")
            .to_string();
        let pending_id = new_pending_session_id();
        insert_member(
            &state.store,
            &TeamMemberRecord {
                team_id: record.id.clone(),
                session_id: pending_id.clone(),
                display_name: member_name.clone(),
                role,
                use_worktree: use_wt,
                // 接在最後一位之後（不用人數：移除過成員時會跟留下的人重複，worktree 名稱照它取）。
                sort_order: existing
                    .iter()
                    .map(|member| member.sort_order + 1)
                    .max()
                    .unwrap_or(0),
                context_window: spec
                    .context_window
                    .or_else(|| crate::sessions::window_arg(&spec.agent, &spec.args)),
                agent: spec.agent,
                args: spec.args,
                profile: spec.profile,
                role_prompt: validate_role_prompt(spec.role_prompt.as_deref())?,
                sleeping_at: None,
                vacation_since: None,
                vacation_until: None,
                color_index: None,
            },
        )?;
        append_event(
            &state.store,
            &record.id,
            "system",
            Some(&pending_id),
            None,
            json!({ "text": format!("成员「{member_name}」已加入团队，收到消息或任务时启动") }),
        )?;
        mark_unmerged_stale(&record.id);
        bump_revision();
        Ok(Some(build_summary(&state, record)?))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok((StatusCode::CREATED, Json(summary)))
}

const ROLE_PROMPT_MAX_CHARS: usize = 4000;

fn validate_role_prompt(text: Option<&str>) -> Result<Option<String>> {
    if text.is_some_and(|text| text.chars().count() > ROLE_PROMPT_MAX_CHARS) {
        bail!("角色说明最多 4000 字");
    }
    Ok(text
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateMemberRequest {
    /// 角色說明（空字串為清除）；沒帶時不改（只改名稱時）。
    #[serde(default)]
    role_prompt: Option<String>,
    role: Option<String>,
    /// 成員名稱；沒帶時不改。規則見 [`rename_member`]。
    #[serde(default)]
    display_name: Option<String>,
}

/// 改成員名稱（成員詳情）。呼叫時持有團隊的 slow、write。回傳有沒有改。
/// - 規則同新增成員：去頭尾空白、1–60 字（`NAME_MAX_CHARS`，建立時能用的名稱改名時也能用）、不能換行，同團隊內不分大小寫
///   不能跟其他成員重名（含已封存的統籌席位）；只改大小寫時算自己，不算重名。
/// - 原統籌可以改名：統籌身分照角色與席位（`role`、`leadership`）認，不照名稱。臨時統籌（`acting_leader`）的名稱由休假
///   交接指定（「临时统筹」），交接紀錄與任期都照這個席位寫，不能改。
/// - 改名後摘要、@ 成員、`team assign --to` 都照新名稱（照名稱比對的地方都讀資料庫）；已寫進時間線的舊訊息照原文，
///   另寫一則「已更名」。已啟動、仍用預設「团队名-成员名」命名的會話跟著改標題。
fn rename_member(
    state: &AppState,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    raw: &str,
) -> Result<bool> {
    if member.role == "acting_leader" {
        bail!("临时统筹的名称由交接指定，不能修改");
    }
    let name = validate_name(raw, "成员名称")?;
    if name == member.display_name {
        return Ok(false);
    }
    reject_reserved_name(&name)?;
    let members = load_members(&state.store, &team.id)?;
    if members.iter().any(|other| {
        other.session_id != member.session_id && name_key(&other.display_name) == name_key(&name)
    }) {
        bail!("团队中已有名为「{name}」的成员，请使用其他名称");
    }
    state.store.0.lock().unwrap().execute(
        "UPDATE team_members SET display_name = ?1 WHERE team_id = ?2 AND session_id = ?3",
        params![name, team.id, member.session_id],
    )?;
    if !is_pending_session(&member.session_id) {
        let expected_old = member_session_name(&team.name, &member.display_name);
        let current = state.store.session_name(&member.session_id);
        if current.is_none() || current.as_deref() == Some(expected_old.as_str()) {
            let next_label = member_session_name(&team.name, &name);
            let _ = state.sessions.rename(&member.session_id, Some(&next_label));
        }
    }
    append_event(
        &state.store,
        &team.id,
        "system",
        Some(&member.session_id),
        None,
        json!({ "text": format!("成员「{}」已更名为「{name}」", member.display_name) }),
    )?;
    // 告訴當值統籌新名稱（它照名稱分派）：不急，跟著下一則訊息送，不另開一輪；統籌自己改名時不送。被改名的成員不另外
    // 告知：成員回報、驗證都照會話認，不照名稱，為一個名稱打斷或排進它的工作不值得。
    // 統籌席位（原統籌、代理）改名不通知：統籌不分派給自己，休假期間也不該把原統籌的改名送給臨時統籌。
    if !leadership::is_leadership_seat(&member.role) {
        let mut renamed = member.clone();
        renamed.display_name = name.clone();
        queue_notice(
            &state.store,
            team,
            &renamed,
            Notice::renamed(&renamed, &member.display_name),
        );
    }
    try_sync_session_teams(&state.sessions, &state.store);
    Ok(true)
}

/// 頁面與協調命令共用更新規則。呼叫時持有團隊的 slow、write。
fn save_role_prompt(
    store: &Store,
    member: &TeamMemberRecord,
    text: &str,
    route: Option<&leadership::Route>,
) -> Result<bool> {
    let prompt = validate_role_prompt(Some(text))?;
    if member.role_prompt == prompt {
        return Ok(false);
    }
    let mut conn = store.0.lock().unwrap();
    let transaction = conn.transaction()?;
    if let Some(route) = route {
        route.require(&transaction)?;
    }
    transaction.execute(
        "UPDATE team_members SET role_prompt = ?1, role_prompt_version = role_prompt_version + 1 WHERE team_id = ?2 AND session_id = ?3",
        params![prompt, member.team_id, member.session_id],
    )?;
    notice::clear_role_buffer(&transaction, &member.team_id, &member.session_id)?;
    insert_event(
        &transaction,
        &member.team_id,
        "system",
        Some(&member.session_id),
        None,
        json!({ "text": format!("已更新成员「{}」的角色说明", member.display_name) }),
    )?;
    transaction.commit()?;
    drop(conn);
    notice::forget_role_notice(&member.team_id, &member.session_id);
    Ok(true)
}

/// 與派發共用 slow，確保本次附送的內容與記下的版本一致；更新本身不另開成員的一輪。
async fn update_member(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
    Json(req): Json<UpdateMemberRequest>,
) -> ApiResult<Json<TeamSummary>> {
    let summary = blocking(move || -> Result<Option<TeamSummary>> {
        leadership::validate_member_role(req.role.as_deref())?;
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let _write = hold(&locks.write);
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let Some(member) = load_members(&state.store, &id)?
            .into_iter()
            .find(|member| member.session_id == session_id)
        else {
            return Ok(None);
        };
        // 兩欄都帶時先把角色說明校驗完再改名：不會改了名稱才因角色說明太長而失敗（名稱的校驗在 rename_member 寫入前）。
        if let Some(prompt) = req.role_prompt.as_deref() {
            validate_role_prompt(Some(prompt))?;
        }
        let member = match req.display_name.as_deref() {
            Some(raw) if rename_member(&state, &team, &member, raw)? => {
                bump_revision();
                // 角色說明的通知照新名稱寫。
                load_members(&state.store, &id)?
                    .into_iter()
                    .find(|m| m.session_id == member.session_id)
                    .unwrap_or(member)
            }
            _ => member,
        };
        if let Some(prompt) = req.role_prompt.as_deref() {
            if save_role_prompt(&state.store, &member, prompt, None)? {
                queue_notice(
                    &state.store,
                    &team,
                    &member,
                    Notice::role_updated(&member, prompt.trim()),
                );
                bump_revision();
            }
        }
        Ok(Some(build_summary(&state, team)?))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "成员不在团队中".into()))?;
    Ok(Json(summary))
}

async fn remove_member(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
) -> ApiResult<Json<TeamSummary>> {
    let summary = blocking(move || -> Result<Option<TeamSummary>> {
        let locks = team_locks(&id);
        let _write = hold(&locks.write);
        let Some(record) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let members = load_members(&state.store, &id)?;
        let Some(target) = members.iter().find(|m| m.session_id == session_id) else {
            bail!("成员不在团队中");
        };
        if leadership::is_leadership_seat(&target.role) {
            bail!("统筹不能移出团队");
        }
        {
            let mut conn = state.store.0.lock().unwrap();
            let tx = conn.transaction()?;
            tx.execute(
                "DELETE FROM team_members WHERE team_id = ?1 AND session_id = ?2",
                params![id, session_id],
            )?;
            tx.execute(
                "DELETE FROM team_review_requests WHERE team_id = ?1 AND member_session_id = ?2",
                params![id, session_id],
            )?;
            tx.execute("DELETE FROM team_leader_review_requests WHERE team_id=?1 AND (reviewer_session_id=?2 OR target_session_id=?2)",params![id,session_id])?;
            tx.commit()?;
        }
        append_event(
            &state.store,
            &id,
            "system",
            Some(&session_id),
            None,
            json!({ "text": format!("成员「{}」已移出团队", target.display_name) }),
        )?;
        clear_turn_tracker(&session_id);
        try_sync_session_teams(&state.sessions, &state.store);
        mark_unmerged_stale(&id);
        bump_revision();
        Ok(Some(build_summary(&state, record)?))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(summary))
}

/// 啟動或建構說明前的快速初查：若統籌目前已在執行中且呼叫者不具備輸入權，立即回錯；最終入列仍由 `enqueue_team_parts` 持鎖原子確認。
fn verify_leader_input_permission(
    sessions: &Manager,
    store: &Store,
    leader: &TeamMemberRecord,
    credential_id: &str,
    page: Option<&str>,
    owner_key: Option<&str>,
) -> Result<()> {
    if is_pending_session(&leader.session_id) {
        return Ok(());
    }
    wait_settled(sessions, &leader.session_id);
    let current_id = latest_replacement(store, &leader.session_id)
        .map(|next| next.id)
        .unwrap_or_else(|| leader.session_id.clone());
    if let Some(runtime) = running_runtime(sessions, &current_id) {
        runtime
            .verify_team_leader_input(LeaderInputAuth {
                credential_id,
                page,
                owner_key,
                freshly_woken: false,
            })
            .map_err(anyhow::Error::new)?;
    }
    Ok(())
}

async fn send_message(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    Json(req): Json<SendMessageRequest>,
) -> ApiResult<Json<Value>> {
    let result = blocking(move || -> Result<Option<Value>> {
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let text = req.text.trim();
        if text.is_empty() || text.chars().count() > MESSAGE_MAX_CHARS {
            bail!("请输入 1–{MESSAGE_MAX_CHARS} 字的消息");
        }
        let mut members = load_members(&state.store, &id)?;
        let duty = leadership::load(&state.store, &id)?;
        if members.is_empty() {
            bail!("团队中没有成员");
        }
        let mentioned = req.target_session_id.is_none().then(|| parse_mention(text, &members).map(|member|member.session_id.clone())).flatten();
        let personal = req.target_session_id.is_some() || mentioned.is_some();
        if duty.is_frozen() && !personal {
            let _write = hold(&locks.write);
            let transfer = leadership::handover::frozen(&state.store.0.lock().unwrap(),&id)?.context("交接状态已变化")?;
            let runtime = running_runtime(&state.sessions,&transfer.source).context("统筹会话未在运行")?;
            let auth = LeaderInputAuth { credential_id: &credential.id, page: req.page.as_deref(), owner_key:req.owner_key.as_deref(), freshly_woken: false };
            let event = runtime.with_team_input(auth,|| -> Result<_> {
                let mut db = state.store.0.lock().unwrap();
                let tx = db.transaction()?;
                leadership::handover::enqueue_with_origins(
                    &tx,
                    &transfer,
                    &[text.to_owned()],
                    now(),
                    crate::queue::QueueOrigin::User,
                    None,
                    Some(&[crate::message_origin::QueuedOrigin::user()]),
                    |_, _| Ok(()),
                )?;
                let event=insert_event(&tx,&id,"user_msg",Some(&transfer.source),None,json!({"text":text,"handoverTermId":transfer.term_id,"targetSessionId":null}))?;
                tx.commit()?;
                Ok(event)
            })??;
            bump_revision();
            return Ok(Some(json!({"event":event,"targetSessionId":null,"targetName":"统筹","queued":true})));
        }
        let target_idx = if let Some(explicit) = req.target_session_id.as_deref() {
            members
                .iter()
                .position(|m| m.session_id == explicit)
                .context("成员不在团队中")?
        } else if let Some(sid) = mentioned {
            members
                .iter()
                .position(|m| m.session_id == sid)
                .context("成员不在团队中")?
        } else {
            members.iter().position(|m| duty.is_effective(&m.session_id)).context("团队没有当值统筹")?
        };

        // 目標為統籌時先做快速初查，並在最終收件會話入列時持著輸入權鎖原子確認；一般成員不在這次範圍。
        let target = &members[target_idx];
        let selected_route = duty.route(&id).filter(|route| route.session_id == target.session_id).map(|mut route| { route.personal=personal; route });
        if leadership::is_leadership_seat(&target.role) {
            if team.status == "archived" && duty.leader_vacation.is_some() {
                return Err(leadership::RouteUnavailable::Archived.into());
            }
            if selected_route.is_none() {
                let denial = if target.role == "leader" && duty.primary_on_leave() {
                    leadership::RouteUnavailable::OnLeave
                } else {
                    leadership::RouteUnavailable::OffDuty
                };
                return Err(denial.into());
            }
            verify_leader_input_permission(
                &state.sessions,
                &state.store,
                target,
                &credential.id,
                req.page.as_deref(),
                req.owner_key.as_deref(),
            )?;
        }
        // 首个需求下发或成员处于休眠态时，先按需启动／自动恢复再投递消息。
        let target = &mut members[target_idx];
        let (real_session_id, wake_kind) =
            ensure_member_running(&state.sessions, &state.store, &team, target)?;
        let target_name = target.display_name.clone();
        // 統籌第一次收到團隊的訊息：前面接上團隊說明（成員與協調命令，見 `leader_briefing`）。
        let briefing = briefing_for_meta(
            &state.sessions,
            &state.store,
            &team,
            &members,
            &members[target_idx],
        );
        let leader_auth = selected_route.is_some().then_some(LeaderInputAuth {
            credential_id: &credential.id,
            page: req.page.as_deref(),
            owner_key: req.owner_key.as_deref(),
            freshly_woken: matches!(wake_kind, WakeKind::Launched | WakeKind::Resumed),
        });
        let _write = hold(&locks.write);
        let route = selected_route.map(|route| route.after_wake(&state.store.0.lock().unwrap(), &real_session_id)).transpose()?;
        let queued = deliver_team_user_message_routed(
            &state.sessions,
            &state.store,
            &team,
            &members[target_idx],
            briefing.as_ref(),
            text,
            leader_auth,
            route.as_ref(),
        )?;
        let event = append_event(
            &state.store,
            &id,
            "user_msg",
            Some(&real_session_id),
            None,
            json!({
                "text": text,
                "targetSessionId": real_session_id,
                "targetName": target_name,
            }),
        )?;
        if queued {
            append_event(
                &state.store,
                &id,
                "system",
                Some(&real_session_id),
                None,
                json!({
                    "text": format!("成员「{target_name}」正在工作，消息已加入队列，这一轮结束后送出")
                }),
            )?;
        }
        bump_revision();
        Ok(Some(json!({
            "event": event,
            "targetSessionId": real_session_id,
            "targetName": target_name,
            "queued": queued,
        })))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(result))
}

fn task_briefing_meta(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    session: &str,
) -> Result<Option<Briefing>> {
    let members = load_members(store, &team.id)?;
    let member = members
        .iter()
        .find(|member| member.session_id == session)
        .context("成员不在团队中")?;
    Ok(briefing_for_meta(sessions, store, team, &members, member))
}

/// 把正文的佇列 ID 與本次派發同時保存；建議、角色說明等分段不建立 attempt。
fn enqueue_task_attempt(
    sessions: &Manager,
    task: &TeamTask,
    briefing: Option<&Briefing>,
    text: &str,
    kind: &str,
    write: impl FnOnce(&rusqlite::Connection, &str) -> Result<()>,
) -> Result<()> {
    let session = task
        .assignee_session_id
        .as_deref()
        .context("任务未指定成员")?;
    let runtime = running_runtime(sessions, session).context("成员会话未在运行")?;
    let conversation = runtime.info.lock().unwrap().agent_session_id.clone();
    let (parts, origins) = briefed_parts_with_origin(
        briefing,
        text,
        crate::message_origin::QueuedOrigin::dispatch(kind),
    );
    let at = now();
    runtime
        .queue
        .lock()
        .unwrap()
        .push_group_with_origins(
            &parts,
            at,
            crate::queue::TeamKind::Task,
            None,
            Some(&origins),
            false,
            |conn, items| {
                let item = items.last().context("缺少任务正文")?;
                write(conn, &item.id)?;
                attempts::enqueue(conn, task, item, kind, conversation.as_deref(), text)?;
                write_briefed(conn, &task.team_id, session, Some(at))?;
                Ok(())
            },
        )
        .map_err(|error| anyhow::anyhow!("任务未能派发给成员：{}", describe(&error)))?;
    runtime.touch();
    sessions.changed.notify_waiters();
    Ok(())
}

fn write_task_requeue(conn: &rusqlite::Connection, task: &TeamTask, queue: &str) -> Result<()> {
    conn.execute(
        "UPDATE team_tasks SET assignee_session_id=?1,status='pending',updated_at=?2,
         finished_at=NULL,delivered_at=NULL,queue_id=?3,wait_reason=NULL,
         worktree_branch=COALESCE(worktree_branch, ?6) WHERE id=?4 AND team_id=?5",
        params![
            task.assignee_session_id,
            task.updated_at,
            queue,
            task.id,
            task.team_id,
            task.worktree_branch
        ],
    )?;
    Ok(())
}

fn remove_queued_task(store: &Store, sessions: &Manager, task_id: &str) -> Result<()> {
    remove_task_item(sessions, task_queue(store, task_id)?)
}

type TaskQueue = Option<(Option<String>, Option<String>)>;

fn task_queue(store: &Store, task_id: &str) -> Result<TaskQueue> {
    let queued = store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT assignee_session_id, queue_id FROM team_tasks WHERE id = ?1",
            params![task_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    Ok(queued)
}

fn remove_task_item(sessions: &Manager, queued: TaskQueue) -> Result<()> {
    if let Some((Some(session), Some(item))) = queued {
        let runtime = sessions.live.lock().unwrap().get(&session).cloned();
        if let Some(runtime) = runtime {
            // 已在傳送的不能撤回；待送或失敗的舊派發不能在重試、轉派後再送一次。
            let mut queue = runtime.queue.lock().unwrap();
            if queue
                .items()
                .iter()
                .any(|entry| entry.id == item && entry.state != crate::queue::Delivery::Sending)
            {
                queue.remove(&item)?;
                runtime.touch();
            }
        }
    }
    Ok(())
}

/// 已成功寫進 CLI，才把任務改為進行中。不得拿著佇列鎖呼叫。
#[cfg(test)]
pub(crate) fn task_delivered(store: &Store, session: &str, queue_id: &str) -> Result<()> {
    task_write_delivered(store, session, queue_id, None, now())
}

pub(crate) fn task_write_delivered(
    store: &Store,
    session: &str,
    queue_id: &str,
    attempt: Option<&str>,
    at: u64,
) -> Result<()> {
    // 同一會話可屬於不同團隊，按正文 queueId 找到正確的 write 鎖。
    let team: Option<String> = store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT team_id FROM team_tasks WHERE queue_id=?1 AND assignee_session_id=?2
             UNION ALL SELECT r.team_id FROM team_watchdog_reminders r JOIN team_task_attempts a ON a.id=r.attempt_id
             WHERE r.queue_id=?1 AND a.session_id=?2 LIMIT 1",
            params![queue_id, session],
            |row| row.get(0),
        )
        .optional()?;
    let locks = team.as_deref().map(team_locks);
    let _write = locks.as_ref().map(|locks| hold(&locks.write));
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    if let Some(attempt) = attempt {
        attempts::finish(&tx, attempt, at, None)?;
    }
    // 跟掃描共用團隊寫鎖；提醒離開 runtime 佇列前，先把觀察起點移到真正寫入 CLI 的時刻。
    if let Some(team) = &team {
        tx.execute("UPDATE team_watchdog_work SET progress_at=MAX(COALESCE(progress_at,0),?3)
            WHERE team_id=?1 AND attempt_id=(SELECT attempt_id FROM team_watchdog_reminders WHERE team_id=?1 AND queue_id=?2)",params![team,queue_id,at])?;
    }
    let changed = tx.execute(
        "UPDATE team_tasks SET status = 'running', updated_at = ?1, wait_reason = NULL,
         delivered_at = MAX(?1, COALESCE((SELECT MAX(delivered_at) FROM team_tasks), 0) + 1)
         WHERE queue_id = ?2 AND assignee_session_id = ?3 AND (status = 'pending' OR (status='running' AND EXISTS(SELECT 1 FROM team_task_attempts a WHERE a.queue_id=?2 AND a.kind='resume'))) AND team_id=?4",
        params![at, queue_id, session, team],
    )?;
    tx.commit()?;
    if changed > 0 || attempt.is_some() {
        bump_revision();
    }
    Ok(())
}

pub fn recover_task_attempts(store: &Store) -> Result<()> {
    attempts::recover(store)?;
    outbox::recover(store)?;
    crate::message_origin::recover(store)
}

#[cfg(test)]
fn notice_delivered(
    store: &Store,
    session: &str,
    queue_id: &str,
    at: u64,
    notice: &crate::queue::TeamNoticeDelivery,
) -> Result<()> {
    notice_delivered_routed(store, session, queue_id, at, notice, None)
}

pub(crate) fn notice_delivered_routed(
    store: &Store,
    session: &str,
    queue_id: &str,
    at: u64,
    notice: &crate::queue::TeamNoticeDelivery,
    route: Option<&leadership::Route>,
) -> Result<()> {
    let locks = team_locks(&notice.team_id);
    let _write = hold(&locks.write);
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    if !tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM teams WHERE id = ?1)",
        [&notice.team_id],
        |row| row.get::<_, bool>(0),
    )? {
        return Ok(());
    }
    if let Some(route) = route {
        anyhow::ensure!(
            route.team_id == notice.team_id,
            "统筹已变更，不能登记旧通知"
        );
        route.require_delivery(&tx, session)?;
    } else {
        anyhow::ensure!(
            leadership::may_deliver_without_route(&tx, session, notice)?,
            "统筹已变更，不能登记旧通知"
        );
    }
    // 私人項目離開佇列到下一次原生紀錄輪詢之間也禁止轉向。收據不進團隊動態。
    if notice.payload["privateReview"] == true {
        let marker = notice.payload["reviewReceipt"].as_i64().filter(|v| *v < 0);
        let seen = marker.is_some()
            && MEMBER_STATUS
                .lock()
                .unwrap()
                .get(session)
                .and_then(|s| s.observed_review_receipt)
                == marker;
        let pending = if seen { 1 } else { marker.unwrap_or(at as i64) };
        tx.execute(
            "UPDATE team_members SET private_review_turns=?3 WHERE team_id=?1 AND session_id=?2",
            params![notice.team_id, session, pending],
        )?;
        tx.commit()?;
        return Ok(());
    }
    let mut payload = notice.payload.clone();
    payload["queueId"] = json!(queue_id);
    payload["deliveredAt"] = json!(at);
    reviews::reconcile_delivery_payload(&tx, &notice.team_id, &mut payload)?;
    insert_event(&tx, &notice.team_id, "system", Some(session), None, payload)?;
    if notice.payload["watchdog"] == true {
        outbox::written(&tx, queue_id, at)?;
    }
    watchdog::record_notice_rounds(&tx, &notice.team_id, queue_id, &notice.payload, at)?;
    verify::acknowledge_notices(&tx, &notice.team_id, &notice.payload)?;
    tx.commit()?;
    drop(conn);
    notice::record_delivery(store, &notice.team_id, &notice.payload);
    bump_revision();
    Ok(())
}

fn assign_http_error(error: anyhow::Error) -> axum::response::Response {
    if let Some(flow_err) = error.downcast_ref::<flow_records::DispatchFlowError>() {
        return (
            flow_err.status,
            Json(json!({
                "error": flow_err.message,
                "code": flow_err.code,
            })),
        )
            .into_response();
    }
    api_error(error).into_response()
}

async fn blocking_assign<T: Send + 'static>(
    work: impl FnOnce() -> Result<T> + Send + 'static,
) -> std::result::Result<T, axum::response::Response> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| {
            ApiError(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("团队操作意外中止：{error}"),
            )
            .into_response()
        })?
        .map_err(assign_http_error)
}

async fn assign_task(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<AssignTaskRequest>,
) -> std::result::Result<(StatusCode, Json<TeamTask>), axum::response::Response> {
    let continuation = req.task.is_some();
    if continuation || req.now {
        let value = blocking_assign(move || {
            let Some(team) = load_team(&state.store, &id)? else {
                return Ok(None);
            };
            let request = json!({
                "task":req.task, "title":(!req.title.is_empty()).then_some(req.title),
                "to":(!req.assignee_session_id.is_empty()).then_some(req.assignee_session_id),
                "prompt":req.prompt, "now":req.now, "requirement":req.requirement_id,
                "batch":req.batch_id, "reworkOf":req.rework_of,
                "stage":req.stage, "stageName":req.stage_name, "step":req.step,
                "reviewOf":req.review_of, "next":req.next, "after":req.after,
            });
            let reply = assign_instruction(&state, &team, None, &request)?;
            Ok(Some(serde_json::from_value::<TeamTask>(
                reply["task"].clone(),
            )?))
        })
        .await?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()).into_response())?;
        return Ok((
            if continuation {
                StatusCode::OK
            } else {
                StatusCode::CREATED
            },
            Json(value),
        ));
    }
    let task = blocking_assign(move || -> Result<Option<TeamTask>> {
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let title = validate_name(&req.title, "任务标题")?;
        let requirements = req
            .prompt
            .as_deref()
            .map(str::trim)
            .filter(|text| !text.is_empty());
        let (classification, plan) = {
            let conn = state.store.0.lock().unwrap();
            let mut classification = dashboard::resolve_assign_classification(
                &conn,
                &id,
                req.requirement_id.as_deref(),
                req.batch_id.as_deref(),
                req.rework_of.as_deref(),
            )?;
            let hints = flow_records::PlanHints {
                stage: req.stage.clone(),
                stage_name: req.stage_name.clone(),
                step: req.step.clone(),
                review_of: req.review_of.clone(),
                next: req.next.clone(),
                after: req.after.clone(),
                batch_id: classification.batch_id.clone(),
            };
            let plan = flow_records::resolve_task_plan(
                &conn,
                &id,
                &hints,
                &mut classification.requirement_id,
                classification.rework_of.as_deref(),
                None,
                flow_records::Caller::Page,
            )?;
            (classification, plan)
        };
        let mut members = load_members(&state.store, &id)?;
        let index = members
            .iter()
            .position(|m| m.session_id == req.assignee_session_id)
            .context("成员不在团队中")?;
        ensure_not_on_vacation(&members[index])?;
        if classification.rework_of.is_some() {
            let _write = hold(&locks.write);
            let committed = {
                let mut conn = state.store.0.lock().unwrap();
                flow_records::commit_missed_rework_gate_if_needed(
                    &mut conn,
                    &team,
                    classification.rework_of.as_deref(),
                    None,
                    None,
                )?
            };
            if committed {
                bump_revision();
            }
        }
        {
            let conn = state.store.0.lock().unwrap();
            flow_records::check_dispatch_gates(
                &conn,
                &team,
                &plan,
                classification.requirement_id.as_deref(),
                classification.batch_id.as_deref(),
                classification.rework_of.as_deref(),
                None,
                &members[index].session_id,
                &members,
                flow_records::Caller::Page,
            )?;
        }
        let wake_result =
            ensure_member_running(&state.sessions, &state.store, &team, &mut members[index]);
        let (real_session_id, waiting_resources) = match wake_result {
            Ok((sid, _)) => (sid, None),
            Err(error) => {
                if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                    (members[index].session_id.clone(), Some(waiting.clone()))
                } else {
                    return Err(error);
                }
            }
        };
        let assignee_name = members[index].display_name.clone();
        // 頁面上把任務分給統籌、它還沒收到團隊說明時也接在前面。
        let briefing = if waiting_resources.is_none() {
            briefing_for_meta(
                &state.sessions,
                &state.store,
                &team,
                &members,
                &members[index],
            )
        } else {
            None
        };
        let _write = hold(&locks.write);
        let team = load_team(&state.store, &id)?.context("团队不存在")?;
        let latest_members = load_members(&state.store, &id)?;
        let (classification, mut plan, committed_missed_gate) = {
            let mut conn = state.store.0.lock().unwrap();
            let mut classification = dashboard::resolve_assign_classification(
                &conn,
                &id,
                req.requirement_id.as_deref(),
                req.batch_id.as_deref(),
                req.rework_of.as_deref(),
            )?;
            let hints = flow_records::PlanHints {
                stage: req.stage.clone(),
                stage_name: req.stage_name.clone(),
                step: req.step.clone(),
                review_of: req.review_of.clone(),
                next: req.next.clone(),
                after: req.after.clone(),
                batch_id: classification.batch_id.clone(),
            };
            let plan = flow_records::resolve_task_plan(
                &conn,
                &id,
                &hints,
                &mut classification.requirement_id,
                classification.rework_of.as_deref(),
                None,
                flow_records::Caller::Page,
            )?;
            let committed = flow_records::commit_missed_rework_gate_if_needed(
                &mut conn,
                &team,
                classification.rework_of.as_deref(),
                None,
                None,
            )?;
            let check_res = flow_records::check_dispatch_gates(
                &conn,
                &team,
                &plan,
                classification.requirement_id.as_deref(),
                classification.batch_id.as_deref(),
                classification.rework_of.as_deref(),
                None,
                &real_session_id,
                &latest_members,
                flow_records::Caller::Page,
            );
            drop(conn);
            if committed {
                bump_revision();
            }
            check_res?;
            (classification, plan, committed)
        };
        let _ = committed_missed_gate;
        plan.assigned_model =
            member_current_model(&state.store, &real_session_id, &members[index].args);
        let code = next_task_code(&state.store, &id)?;
        let prompt = task_text(&code, &title, requirements);
        let at = now();
        let branch = state
            .store
            .session(&real_session_id)
            .ok()
            .and_then(|s| s.worktree.map(|w| w.branch));
        let task = TeamTask {
            delivered_at: None,
            finished_at: None,
            id: Uuid::new_v4().to_string(),
            team_id: id.clone(),
            code: code.clone(),
            assignee_session_id: Some(real_session_id.clone()),
            title: title.clone(),
            prompt: requirements.map(str::to_string),
            status: "pending".to_string(),
            worktree_branch: branch,
            requirement_id: classification.requirement_id,
            batch_id: classification.batch_id,
            rework_of: classification.rework_of,
            notify_progress: false,
            latest_review_result: None,
            created_at: at,
            updated_at: at,
        };
        let mut resumed=Vec::new();
        if let Some(waiting) = waiting_resources {
            {
                let mut conn = state.store.0.lock().unwrap();
                let tx = conn.transaction()?;
                write_task_waiting(&tx, &task, &waiting.wait_reason)?;
                flow_records::apply_task_plan(&tx, &id, &task.id, &code, &plan, at)?;
                resumed=resume_blocked(&tx,&task)?;
                insert_event(
                    &tx,
                    &id,
                    "member_update",
                    Some(&real_session_id),
                    Some(&task.id),
                    json!({
                        "taskCode": code, "taskTitle": title,
                        "waitReason": waiting.wait_reason,
                        "text": format!("已将任务 {code} 分派给「{assignee_name}」：{title}（等待资源，暂缓唤醒）"),
                    }),
                )?;
                tx.commit()?;
            }
            clear_resumed_notices(&id,&resumed);
            record_wake_delayed(
                &state.store,
                &team,
                &members[index],
                &waiting,
                Some(&code),
                true,
            )?;
            notice::reset_task_notices(&id, &task.id);
            bump_revision();
            return Ok(Some(task));
        }
        enqueue_task_attempt(
            &state.sessions,
            &task,
            briefing.as_ref(),
            &prompt,
            "assign",
            |conn, queue| {
                write_task(conn, &task, Some(queue))?;
                flow_records::apply_task_plan(conn, &id, &task.id, &code, &plan, at)?;
                resumed=resume_blocked(conn,&task)?;
                insert_event(
                    conn,
                    &id,
                    "member_update",
                    Some(&real_session_id),
                    Some(&task.id),
                    json!({
                        "taskCode": code, "taskTitle": title,
                        "text": format!("已将任务 {code} 分派给「{assignee_name}」：{title}"),
                    }),
                )?;
                Ok(())
            },
        )?;
        clear_resumed_notices(&id,&resumed);
        notice::reset_task_notices(&id, &task.id);
        bump_revision();
        Ok(Some(task))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()).into_response())?;
    Ok((StatusCode::CREATED, Json(task)))
}

/// 這個狀態的任務能不能重試、停止、轉派：不能時傳回說明（原本已完成的任務
/// 也能停止成「已暂停」、重新執行）。
fn check_task_action(status: &str, action: TaskAction) -> Result<()> {
    let allowed = match action {
        TaskAction::Retry => matches!(status, "blocked" | "pending" | "cancelled"),
        TaskAction::Cancel => matches!(
            status,
            "blocked" | "pending" | "running" | "waiting_approval"
        ),
        TaskAction::Stop => matches!(status, "running" | "waiting_approval" | "pending"),
        TaskAction::Reassign => !matches!(status, "done" | "cancelled"),
    };
    if allowed {
        return Ok(());
    }
    let verb = match action {
        TaskAction::Retry => "重试",
        TaskAction::Stop => "停止",
        TaskAction::Cancel => "取消",
        TaskAction::Reassign => "转派",
    };
    match status {
        "done" => bail!("任务已完成，无法{verb}"),
        "cancelled" => bail!("任务已取消，无法{verb}"),
        "blocked" => bail!("任务已暂停，无法{verb}"),
        "running" | "waiting_approval" => bail!("任务正在执行，无法{verb}"),
        _ => bail!("任务当前的状态无法{verb}"),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TaskAction {
    Cancel,
    Retry,
    Stop,
    Reassign,
}

async fn retry_task(
    State(state): State<Arc<AppState>>,
    Path((id, task_id)): Path<(String, String)>,
) -> ApiResult<Json<TeamTask>> {
    let task = blocking(move || -> Result<Option<TeamTask>> {
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let tasks = load_tasks(&state.store, &id)?;
        let Some(task) = tasks.into_iter().find(|t| t.id == task_id) else {
            return Ok(None);
        };
        check_task_action(&task.status, TaskAction::Retry)?;
        let Some(assignee) = task.assignee_session_id.clone() else {
            bail!("任务尚未指定成员");
        };
        let mut members = load_members(&state.store, &id)?;
        let member = members
            .iter_mut()
            .find(|m| m.session_id == assignee)
            .context("负责此任务的成员已不在团队中，请转派给其他成员")?;
        ensure_not_on_vacation(member)?;
        let (session_id, waiting_resources) =
            match ensure_member_running(&state.sessions, &state.store, &team, member) {
                Ok((sid, _)) => (sid, None),
                Err(error) => {
                    if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                        (member.session_id.clone(), Some(waiting.clone()))
                    } else {
                        return Err(error);
                    }
                }
            };
        let member_snapshot = member.clone();
        // 拿寫鎖前先從負責人工作目錄讀取交接檔前 60 行（限定工作樹內、不跟隨符號連結）。
        let handoff_block = heartbeat::handoff_attachment_for_task(
            &state.sessions,
            &state.store,
            &team,
            &task,
            Some(&assignee),
        );
        let _write = hold(&locks.write);
        // 喚醒期間任務可能被別處改過（另一台裝置重試、停止、轉派）：拿到 `write` 之後照最新的再確認。
        let mut task = load_tasks(&state.store, &id)?
            .into_iter()
            .find(|t| t.id == task_id)
            .context("任务不存在")?;
        check_task_action(&task.status, TaskAction::Retry)?;
        let mut prompt = resumed_task_text(&task, false, "");
        if let Some(handoff) = handoff_block.as_deref() {
            prompt.push_str("\n\n");
            prompt.push_str(handoff);
        }
        let was_cancelled = task.status == "cancelled";
        let old_assignee = task.assignee_session_id.clone();
        let previous_queue = task_queue(&state.store, &task.id)?;
        task.assignee_session_id = Some(session_id.clone());
        task.status = "pending".to_string();
        task.delivered_at = None;
        task.finished_at = None;
        task.updated_at = now();
        if let Some(waiting) = waiting_resources {
            let planned_briefing =
                task_briefing_meta(&state.sessions, &state.store, &team, &session_id)?;
            let (planned_parts, _) = briefed_parts_with_origin(
                planned_briefing.as_ref(),
                &prompt,
                crate::message_origin::QueuedOrigin::dispatch("retry"),
            );
            if planned_parts.len() > crate::queue::LIMIT {
                bail!(
                    "任务未能派发给成员：最多排队 {} 条消息",
                    crate::queue::LIMIT
                );
            }
            {
                let mut conn = state.store.0.lock().unwrap();
                let tx = conn.transaction()?;
                write_task_requeue_waiting(&tx, &task, &waiting.wait_reason)?;
                if was_cancelled {
                    notice::clear_task_buffer(&tx, &id, &task.id)?;
                }
                tx.commit()?;
            }
            if was_cancelled {
                notice::forget_task_notices(&id, &task.id);
            }
            remove_task_item(&state.sessions, previous_queue)?;
            heartbeat::withdraw_task_reminders(
                &state.sessions,
                &id,
                &task.id,
                old_assignee.as_deref(),
            );
            append_event(
                &state.store,
                &id,
                "system",
                Some(&session_id),
                Some(&task.id),
                json!({
                    "text": format!("已重试任务 {}：{}（等待资源，暂缓唤醒）", task.code, task.title),
                    "taskAction": "retry",
                    "waitReason": waiting.wait_reason,
                    "pendingPrompt": prompt,
                    "pendingKind": "retry",
                    "pendingUpdatedAt": task.updated_at,
                }),
            )?;
            record_wake_delayed(
                &state.store,
                &team,
                &member_snapshot,
                &waiting,
                Some(&task.code),
                true,
            )?;
            notice::reset_task_notices(&id, &task.id);
            bump_revision();
            return Ok(Some(task));
        }
        let briefing = task_briefing_meta(&state.sessions, &state.store, &team, &session_id)?;
        enqueue_task_attempt(&state.sessions, &task, briefing.as_ref(), &prompt, "retry", |conn, queue| {
            write_task_requeue(conn, &task, queue)?;
            if was_cancelled { notice::clear_task_buffer(conn, &id, &task.id)?; }
            Ok(())
        })?;
        if was_cancelled { notice::forget_task_notices(&id, &task.id); }
        remove_task_item(&state.sessions, previous_queue)?;
        heartbeat::withdraw_task_reminders(
            &state.sessions,
            &id,
            &task.id,
            old_assignee.as_deref(),
        );
        append_event(
            &state.store,
            &id,
            "system",
            Some(&session_id),
            Some(&task.id),
            json!({ "text": format!("已重试任务 {}：{}", task.code, task.title), "taskAction": "retry" }),
        )?;
        notice::reset_task_notices(&id, &task.id);
        bump_revision();
        Ok(Some(task))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "任务不存在".into()))?;
    Ok(Json(task))
}

async fn reassign_task(
    State(state): State<Arc<AppState>>,
    Path((id, task_id)): Path<(String, String)>,
    Json(req): Json<ReassignTaskRequest>,
) -> ApiResult<Json<TeamTask>> {
    let task = blocking(move || -> Result<Option<TeamTask>> {
        let locks = team_locks(&id);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let mut members = load_members(&state.store, &id)?;
        let next_member = members
            .iter_mut()
            .find(|m| m.session_id == req.assignee_session_id)
            .context("成员不在团队中")?;
        ensure_not_on_vacation(next_member)?;
        let tasks = load_tasks(&state.store, &id)?;
        let Some(task) = tasks.into_iter().find(|t| t.id == task_id) else {
            return Ok(None);
        };
        check_task_action(&task.status, TaskAction::Reassign)?;
        let (real_session_id, waiting_resources) =
            match ensure_member_running(&state.sessions, &state.store, &team, next_member) {
                Ok((sid, _)) => (sid, None),
                Err(error) => {
                    if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                        (next_member.session_id.clone(), Some(waiting.clone()))
                    } else {
                        return Err(error);
                    }
                }
            };
        let next_snapshot = next_member.clone();
        let next_name = next_member.display_name.clone();
        // 拿寫鎖前先從原負責人工作目錄讀取交接檔前 60 行（限定工作樹內、不跟隨符號連結）。
        let handoff_block = heartbeat::handoff_attachment_for_task(
            &state.sessions,
            &state.store,
            &team,
            &task,
            task.assignee_session_id.as_deref(),
        );
        let _write = hold(&locks.write);
        let mut task = load_tasks(&state.store, &id)?
            .into_iter()
            .find(|t| t.id == task_id)
            .context("任务不存在")?;
        check_task_action(&task.status, TaskAction::Reassign)?;
        let previous = task.assignee_session_id.as_ref().map(|session_id| {
            json!({
                "sessionId": session_id, "status": task.status,
                "deliveredAt": task.delivered_at, "finishedAt": task.finished_at,
            })
        });
        let extra = req
            .note
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|n| format!("\n补充说明：{n}"))
            .unwrap_or_default();
        let mut prompt = resumed_task_text(&task, true, &extra);
        if let Some(handoff) = handoff_block.as_deref() {
            prompt.push_str("\n\n");
            prompt.push_str(handoff);
        }
        let old_assignee = task.assignee_session_id.clone();
        let previous_queue = task_queue(&state.store, &task.id)?;
        let reassigned_model =
            member_current_model(&state.store, &real_session_id, &next_snapshot.args);
        task.assignee_session_id = Some(real_session_id.clone());
        task.status = "pending".to_string();
        task.delivered_at = None;
        task.finished_at = None;
        task.updated_at = now();
        if let Some(waiting) = waiting_resources {
            let planned_briefing =
                task_briefing_meta(&state.sessions, &state.store, &team, &real_session_id)?;
            let (planned_parts, _) = briefed_parts_with_origin(
                planned_briefing.as_ref(),
                &prompt,
                crate::message_origin::QueuedOrigin::dispatch("reassign"),
            );
            if planned_parts.len() > crate::queue::LIMIT {
                bail!(
                    "任务未能派发给成员：最多排队 {} 条消息",
                    crate::queue::LIMIT
                );
            }
            {
                let conn = state.store.0.lock().unwrap();
                write_task_requeue_waiting(&conn, &task, &waiting.wait_reason)?;
                if let Some(model) = reassigned_model.as_deref() {
                    conn.execute(
                        "UPDATE team_tasks SET assigned_model = ?1 WHERE team_id = ?2 AND id = ?3",
                        params![model, id, task.id],
                    )?;
                }
            }
            remove_task_item(&state.sessions, previous_queue)?;
            heartbeat::withdraw_task_reminders(
                &state.sessions,
                &id,
                &task.id,
                old_assignee.as_deref(),
            );
            append_event(
                &state.store,
                &id,
                "system",
                Some(&real_session_id),
                Some(&task.id),
                json!({
                    "text": format!("已将任务 {} 转派给「{next_name}」（等待资源，暂缓唤醒）", task.code),
                    "taskAction": "reassign",
                    "previousAssignment": previous,
                    "waitReason": waiting.wait_reason,
                    "pendingPrompt": prompt,
                    "pendingKind": "reassign",
                    "pendingUpdatedAt": task.updated_at,
                }),
            )?;
            record_wake_delayed(
                &state.store,
                &team,
                &next_snapshot,
                &waiting,
                Some(&task.code),
                true,
            )?;
            notice::reset_task_notices(&id, &task.id);
            bump_revision();
            return Ok(Some(task));
        }
        let briefing = task_briefing_meta(&state.sessions, &state.store, &team, &real_session_id)?;
        enqueue_task_attempt(
            &state.sessions,
            &task,
            briefing.as_ref(),
            &prompt,
            "reassign",
            |conn, queue| {
                write_task_requeue(conn, &task, queue)?;
                if let Some(model) = reassigned_model.as_deref() {
                    conn.execute(
                        "UPDATE team_tasks SET assigned_model = ?1 WHERE team_id = ?2 AND id = ?3",
                        params![model, id, task.id],
                    )?;
                }
                Ok(())
            },
        )?;
        remove_task_item(&state.sessions, previous_queue)?;
        heartbeat::withdraw_task_reminders(
            &state.sessions,
            &id,
            &task.id,
            old_assignee.as_deref(),
        );
        append_event(
            &state.store,
            &id,
            "system",
            Some(&real_session_id),
            Some(&task.id),
            json!({
                "text": format!("已将任务 {} 转派给「{next_name}」", task.code),
                "taskAction": "reassign", "previousAssignment": previous,
            }),
        )?;
        notice::reset_task_notices(&id, &task.id);
        bump_revision();
        Ok(Some(task))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "任务不存在".into()))?;
    Ok(Json(task))
}

/// 把任務標成已暫停並寫一筆恢復事件；只接受執行中、等你批准、待開始的任務。拿著團隊的 `write` 呼叫。
fn mark_task_stopped(store: &Store, team_id: &str, task_id: &str) -> Result<Option<TeamTask>> {
    let tasks = load_tasks(store, team_id)?;
    let Some(mut task) = tasks.into_iter().find(|t| t.id == task_id) else {
        return Ok(None);
    };
    check_task_action(&task.status, TaskAction::Stop)?;
    task.status = "blocked".to_string();
    task.updated_at = now();
    {
        let conn = store.0.lock().unwrap();
        conn.execute(
            "UPDATE team_tasks SET status = 'blocked', updated_at = ?1, wait_reason = NULL WHERE id = ?2",
            params![task.updated_at as i64, task.id],
        )?;
    }
    append_event(
        store,
        team_id,
        "recovery",
        task.assignee_session_id.as_deref(),
        Some(&task.id),
        json!({
            "taskCode": task.code,
            "taskTitle": task.title,
            "text": format!("已停止任务 {}，可重试或转派给其他成员", task.code),
        }),
    )?;
    Ok(Some(task))
}

fn cancel_team_task(
    state: &AppState,
    team: &str,
    task_id: &str,
    leader_report: Option<(&leadership::Route, &str)>,
) -> Result<Option<(TeamTask, TeamEvent)>> {
    let locks = team_locks(team);
    let _slow = hold(&locks.slow);
    let write = hold(&locks.write);
    if let Some((route, _)) = leader_report {
        route.require(&state.store.0.lock().unwrap())?;
    }
    let Some(mut task) = load_tasks(&state.store, team)?
        .into_iter()
        .find(|task| task.id == task_id)
    else {
        return Ok(None);
    };
    check_task_action(&task.status, TaskAction::Cancel)?;
    let interrupt = matches!(task.status.as_str(), "running" | "waiting_approval");
    remove_queued_task(&state.store, &state.sessions, &task.id)?;
    task.updated_at = now();
    task.status = "cancelled".into();
    task.finished_at = Some(task.updated_at);
    let mut text = format!("已取消任务 {}，不再处理", task.code);
    if let Some((_, summary)) = leader_report {
        text.push('：');
        text.push_str(summary);
    }
    let event = {
        let mut conn = state.store.0.lock().unwrap();
        let transaction = conn.transaction()?;
        if let Some((route, _)) = leader_report {
            route.require(&transaction)?;
        }
        transaction.execute(
            "UPDATE team_tasks SET status='cancelled', queue_id=NULL, wait_reason=NULL, updated_at=?1, finished_at=?1 WHERE id=?2",
            params![task.updated_at as i64, task.id],
        )?;
        notice::clear_task_buffer(&transaction, team, &task.id)?;
        let event = insert_event(
            &transaction,
            team,
            "task_cancelled",
            task.assignee_session_id.as_deref(),
            Some(&task.id),
            {
                let mut payload =
                    json!({"taskCode": task.code, "taskTitle": task.title, "text": text});
                if let Some((route, _)) = leader_report {
                    payload["actorSessionId"] = json!(route.session_id);
                }
                payload
            },
        )?;
        transaction.commit()?;
        event
    };
    notice::forget_task_notices(team, &task.id);
    heartbeat::withdraw_task_reminders(
        &state.sessions,
        team,
        &task.id,
        task.assignee_session_id.as_deref(),
    );
    if leader_report.is_none() {
        notice_member_task(&state.store, team, &task, NoticeKind::Cancelled);
    }
    drop(write);
    if interrupt {
        if let Some(runtime) = task
            .assignee_session_id
            .as_deref()
            .and_then(|id| running_runtime(&state.sessions, id))
        {
            if let Err(error) = state.sessions.interrupt_turn(&runtime) {
                crate::log_warn!("取消任务时未能中断成员的 CLI：{error:#}");
            }
        }
    }
    bump_revision();
    Ok(Some((task, event)))
}

async fn cancel_task(
    State(state): State<Arc<AppState>>,
    Path((id, task_id)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    let (task, _) = blocking(move || cancel_team_task(&state, &id, &task_id, None))
        .await?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "任务不存在".into()))?;
    Ok(Json(json!({"task":task})))
}

/// 停止正在執行中的任務：向負責成員的 CLI 送出中斷訊號並將任務標記為 blocked 進入就地恢復狀態。
async fn stop_task(
    State(state): State<Arc<AppState>>,
    Path((id, task_id)): Path<(String, String)>,
) -> ApiResult<Json<TeamTask>> {
    let task = blocking(move || -> Result<Option<TeamTask>> {
        let locks = team_locks(&id);
        let was_pending;
        let task = {
            let _write = hold(&locks.write);
            was_pending = load_tasks(&state.store, &id)?
                .iter()
                .any(|task| task.id == task_id && task.status == "pending");
            let Some(task) = mark_task_stopped(&state.store, &id, &task_id)? else {
                return Ok(None);
            };
            // 統籌知道任務停了（跟著下一則通知或你給統籌的訊息送，不另開它的一輪：你停的，你在處理）。
            notice_member_task(&state.store, &id, &task, NoticeKind::Stopped);
            task
        };
        remove_queued_task(&state.store, &state.sessions, &task.id)?;
        heartbeat::withdraw_task_reminders(
            &state.sessions,
            &id,
            &task.id,
            task.assignee_session_id.as_deref(),
        );
        // 照 CLI 外掛的中斷鍵、只在它正在做或等你時按（原本一律送 Ctrl+C，CLI 空著
        // 時連按兩次會讓它退出）。
        if let Some(sid) = task.assignee_session_id.as_deref().filter(|_| !was_pending) {
            if let Some(rt) = running_runtime(&state.sessions, sid) {
                if let Err(error) = state.sessions.interrupt_turn(&rt) {
                    crate::log_warn!("停止任务时未能中断成员的 CLI：{error:#}");
                }
            }
        }
        bump_revision();
        Ok(Some(task))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "任务不存在".into()))?;
    Ok(Json(task))
}

/// 停下成員這一輪：成員不在團隊時是 None；會話不在跑、CLI 沒在做也沒在等你時不按，傳回 false。不拿團隊的
/// 鎖：不改資料，按鍵要等正在貼上的訊息貼完。
fn interrupt_member(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
) -> Result<Option<bool>> {
    if !load_members(store, team_id)?
        .iter()
        .any(|member| member.session_id == session_id)
    {
        return Ok(None);
    }
    match running_runtime(sessions, session_id) {
        Some(runtime) => sessions.interrupt_turn(&runtime).map(Some),
        None => Ok(Some(false)),
    }
}

/// `POST /teams/{id}/members/{session_id}/interrupt`：團隊頁替你停下成員這一輪（拒絕之後停不下來的 CLI，
/// 對應會話頁的 `_stopTurn`）。回 `{"sent": 有沒有按}`。
async fn interrupt_member_turn(
    State(state): State<Arc<AppState>>,
    Path((id, session_id)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    let sent = blocking(move || -> Result<Option<Option<bool>>> {
        if load_team(&state.store, &id)?.is_none() {
            return Ok(None);
        }
        interrupt_member(&state.sessions, &state.store, &id, &session_id).map(Some)
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "成员不在团队中".into()))?;
    Ok(Json(json!({ "sent": sent })))
}

// ---------------------------------------------------------------------------------------------------------------------
// Phase 2：事件自動投影（審批到達／決定）、任務結論匯報與跨分支衝突預檢／合併

/// 查詢某個會話所屬的未歸檔團隊與其成員紀錄。
pub fn find_active_team_of_session(
    store: &Store,
    session_id: &str,
) -> Result<Option<(TeamRecord, TeamMemberRecord)>> {
    let conn = store.0.lock().unwrap();
    conn.query_row(
        "SELECT t.id, t.name, t.project_id, t.auto_worktree, t.idle_sleep_minutes, t.status, t.created_at, t.updated_at,
                m.team_id, m.session_id, m.display_name, m.role, m.use_worktree, m.sort_order, m.agent, m.args_json, m.profile, m.sleeping_at,
                t.notify_leader, m.role_prompt, m.vacation_since, m.vacation_until, t.watchdog_profile, m.color_index,
                t.require_plan_approval, t.rework_limit, m.context_window
         FROM team_members m
         JOIN teams t ON t.id = m.team_id
         WHERE m.session_id = ?1 AND t.status != 'archived'
         ORDER BY t.updated_at DESC
         LIMIT 1",
        params![session_id],
        |row| {
            let args_raw: String = row.get(15)?;
            let args: Vec<String> = serde_json::from_str(&args_raw).unwrap_or_default();
            let role: String = row.get(11)?;
            let color_index = parse_member_color_index(&role, row.get(23)?);
            Ok((
                TeamRecord {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    project_id: row.get(2)?,
                    auto_worktree: row.get::<_, i64>(3)? != 0,
                    idle_sleep_minutes: row.get(4)?,
                    notify_leader: row.get::<_, i64>(18)? != 0,
                    require_plan_approval: row.get::<_, i64>(24)? != 0,
                    rework_limit: (row.get::<_, i64>(25)?).clamp(
                        MIN_REWORK_LIMIT as i64,
                        MAX_REWORK_LIMIT as i64,
                    ) as u32,
                    watchdog_profile: watchdog::Profile::from_db(&row.get::<_, String>(22)?),
                    status: row.get(5)?,
                    created_at: row.get::<_, i64>(6)? as u64,
                    updated_at: row.get::<_, i64>(7)? as u64,
                },
                TeamMemberRecord {
                    team_id: row.get(8)?,
                    session_id: row.get(9)?,
                    display_name: row.get(10)?,
                    role,
                    use_worktree: row.get::<_, i64>(12)? != 0,
                    sort_order: row.get(13)?,
                    agent: row.get(14)?,
                    args,
                    profile: row.get(16)?,
                    context_window: row
                        .get::<_, Option<i64>>(26)?
                        .filter(|&v| v > 0)
                        .map(|v| v as u64),
                    role_prompt: row.get(19)?,
                    sleeping_at: row.get::<_, Option<i64>>(17)?.map(|v| v as u64),
                    vacation_since: row.get::<_, Option<i64>>(20)?.map(|v| v as u64),
                    vacation_until: row.get::<_, Option<i64>>(21)?.map(|v| v as u64),
                    color_index,
                },
            ))
        },
    )
    .optional()
    .map_err(Into::into)
}

fn record_approval_arrived(
    store: &Store,
    session_id: &str,
    approval: &crate::approvals::Approval,
) -> Result<Option<TeamEvent>> {
    let Some((team, _member)) = find_active_team_of_session(store, session_id)? else {
        return Ok(None);
    };
    let tasks = load_tasks(store, &team.id)?;
    let task = turn_task(store, &tasks, session_id);
    let event = append_event(
        store,
        &team.id,
        "approval",
        Some(session_id),
        task.map(|t| t.id.as_str()),
        approval_payload(approval, task),
    )?;
    Ok(Some(event))
}

/// 審批卡的內容：團隊頁照會話頁的審批卡畫與回應（另帶提問 `questions`、在終端裡替你
/// 選的 `drive`、詳情的寫法 `detailKind`；原本丟掉，提問按「允许」送出的是沒有答案的允許）。
fn approval_payload(approval: &crate::approvals::Approval, task: Option<&TeamTask>) -> Value {
    let text = match approval.questions.first() {
        Some(question) => format!("提出问题：{}", question.question),
        None => format!("请求批准 {}：{}", approval.tool, approval.summary),
    };
    let mut payload = json!({
        "approvalId": approval.id,
        "tool": approval.tool,
        "summary": approval.summary,
        "detail": approval.detail,
        "sessionRule": approval.session_rule,
        "questions": approval.questions,
        "drive": approval.drive,
        "taskCode": task.map(|t| t.code.clone()),
        "taskTitle": task.map(|t| t.title.clone()),
        "text": text,
        "resolved": false,
    });
    if let Some(kind) = approval.detail_kind {
        payload["detailKind"] = json!(kind);
    }
    if !approval.options.is_empty() {
        payload["options"] = json!(approval.options);
    }
    if let Some(fp) = approval.screen_fingerprint.as_deref() {
        payload["screenFingerprint"] = json!(fp);
    }
    if approval.supports_amend {
        payload["supportsAmend"] = json!(true);
    }
    if approval.skippable {
        payload["skippable"] = json!(true);
    }
    if let Some(reason) = approval.command_warning {
        payload["commandWarning"] = json!(reason);
    }
    if approval.truncated {
        payload["truncated"] = json!(true);
    }
    // 參數表（例如沙箱外執行的「执行环境」）與沙箱外執行的旗標：團隊頁的審批卡與會話頁畫同樣的警示。
    if !approval.fields.is_empty() {
        payload["fields"] = json!(approval.fields);
    }
    if approval.sandbox_bypass {
        payload["sandboxBypass"] = json!(true);
    }
    payload
}

/// 審批收場時寫在時間線上的那一句。
fn approval_outcome_label(outcome: &Outcome) -> &'static str {
    use crate::approvals::Decision;
    match outcome {
        Outcome::Decided {
            decision: Decision::Allow,
            ..
        } => "已允许",
        Outcome::Decided {
            decision: Decision::AllowSession,
            ..
        } => "已在本会话允许同类操作",
        Outcome::Decided {
            decision: Decision::Deny,
            ..
        } if outcome.message().is_some() => "已拒绝权限请求并附上说明，成员将按说明继续处理",
        Outcome::Decided {
            decision: Decision::Deny,
            ..
        } => "已拒绝权限请求，任务已暂停",
        Outcome::Decided {
            decision: Decision::Answer,
            ..
        } => "已回答提问",
        Outcome::Decided {
            decision: Decision::Terminal,
            ..
        }
        | Outcome::Terminal => "已改为在终端中处理权限请求",
        Outcome::Expired => "权限请求已失效",
        Outcome::Uncertain => "结果未确认，请在终端中查看",
    }
}

/// 審批收場：時間線上原本那張卡片標成已處理（打開團隊時直接看得到），另追加一筆帶 `approvalId`、
/// `decision` 的事件（增量讀取只拿新的事件，別台裝置靠它把卡片標成已處理）。照 `approvalId` 找卡片，
/// 不照成員現在的會話（收場時成員可能已改指接替的會話）。已經標過的不再寫；傳回這次有沒有寫。
fn record_approval_resolved(store: &Store, approval_id: &str, outcome: &Outcome) -> Result<bool> {
    let find = |conn: &rusqlite::Connection| -> rusqlite::Result<
        Option<(i64, String, Option<String>, Option<String>, String)>,
    > {
        conn.query_row(
            "SELECT seq, team_id, session_id, task_id, payload_json FROM team_events
             WHERE kind = 'approval' AND json_extract(payload_json, '$.approvalId') = ?1
             ORDER BY seq DESC LIMIT 1",
            params![approval_id],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            },
        )
        .optional()
    };
    let Some((_, team_id, ..)) = find(&store.0.lock().unwrap())? else {
        return Ok(false);
    };
    let locks = team_locks(&team_id);
    let _write = hold(&locks.write);
    let (session_id, task_id, paused, resolved_at) = {
        let conn = store.0.lock().unwrap();
        let Some((seq, _, session_id, task_id, raw)) = find(&conn)? else {
            return Ok(false);
        };
        let mut payload: Value = serde_json::from_str(&raw).unwrap_or_else(|_| json!({}));
        if payload["resolved"] == json!(true) {
            return Ok(false);
        }
        let resolved_at = now();
        payload["resolved"] = json!(true);
        payload["resolvedAt"] = json!(resolved_at);
        payload["decision"] = json!(outcome.decision());
        if let Some(message) = outcome.message() {
            payload["decisionMessage"] = json!(message);
        }
        conn.execute(
            "UPDATE team_events SET payload_json = ?1 WHERE seq = ?2",
            params![serde_json::to_string(&payload)?, seq],
        )?;
        // 拒絕（沒附說明）時 CLI 停下這一步：成員進行中的任務標成已暫停，方便群聊立即重試或轉派。
        // 附上說明的拒絕 CLI 不停下，帶著說明接著做，任務照舊執行中。
        let pauses = matches!(
            outcome,
            Outcome::Decided {
                decision: crate::approvals::Decision::Deny,
                ..
            }
        ) && outcome.message().is_none();
        let mut paused = Vec::new();
        if let (true, Some(session_id)) = (pauses, session_id.as_deref()) {
            paused = conn
                .prepare(
                    "SELECT id FROM team_tasks
                     WHERE team_id = ?1 AND assignee_session_id = ?2 AND status IN ('running', 'pending', 'waiting_approval')",
                )?
                .query_map(params![team_id, session_id], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            conn.execute(
                "UPDATE team_tasks SET status = 'blocked', updated_at = ?1, wait_reason = NULL
                 WHERE team_id = ?2 AND assignee_session_id = ?3 AND status IN ('running', 'pending', 'waiting_approval')",
                params![resolved_at as i64, team_id, session_id],
            )?;
        }
        (session_id, task_id, paused, resolved_at)
    };
    // 你拒絕了、任務暫停：統籌知道（跟著下一則通知或你給統籌的訊息送）。
    for task in load_tasks(store, &team_id)?
        .iter()
        .filter(|task| paused.contains(&task.id))
    {
        notice_member_task(store, &team_id, task, NoticeKind::Denied);
    }
    let mut payload = json!({
        "text": approval_outcome_label(outcome),
        "approvalId": approval_id,
        "decision": outcome.decision(),
        "resolvedAt": resolved_at,
    });
    if let Some(message) = outcome.message() {
        payload["decisionMessage"] = json!(message);
    }
    append_event(
        store,
        &team_id,
        "system",
        session_id.as_deref(),
        task_id.as_deref(),
        payload,
    )?;
    Ok(true)
}

/// 核對統籌頁對團隊成員終端畫面審批或啟動信任提示（`/trust`、`/trust-hooks`）操作時的輸入權，
/// 沿用當值統籌會話（`leadership::effective_leader`，休假期間為代理統籌）的 `LeaderInputAuth` 規則：
/// 必須攜帶統籌串流的頁面識別碼，且當值統籌會話須在執行中並由該頁持有輸入權，
/// 避免當值統籌未執行、交接凍結或無人連線時讓非當值裝置繞過成員會話既有的輸入權。
pub fn verify_member_approval_input(
    store: &Store,
    sessions: &Manager,
    member_session_id: &str,
    credential_id: &str,
    page: Option<&str>,
    owner_key: Option<&str>,
) -> Result<()> {
    if page.and_then(crate::stream::page_key).is_none() {
        anyhow::bail!("缺少统筹页输入权凭据");
    }
    let Some((team, _member)) = find_active_team_of_session(store, member_session_id)? else {
        anyhow::bail!("会话不属于活跃团队");
    };
    let duty = leadership::load(store, &team.id)?;
    let Some(leader_session_id) = duty.effective_leader_session_id else {
        anyhow::bail!("团队当前没有当值统筹会话");
    };
    if is_pending_session(&leader_session_id) {
        anyhow::bail!("当值统筹会话尚未启动");
    }
    wait_settled(sessions, &leader_session_id);
    let current_id = latest_replacement(store, &leader_session_id)
        .map(|next| next.id)
        .unwrap_or(leader_session_id);
    let Some(runtime) = running_runtime(sessions, &current_id) else {
        anyhow::bail!("当值统筹会话未在运行");
    };
    runtime
        .verify_team_leader_input(LeaderInputAuth {
            credential_id,
            page,
            owner_key,
            freshly_woken: false,
        })
        .map_err(anyhow::Error::new)
}

/// 投影成審批卡、還沒收場的請求（只在記憶體裡）：收場時先查這裡，不是團隊成員的請求不碰資料庫與鎖。
static PROJECTED: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(Default::default);

/// 當團隊成員會話收到審批請求時，自動投影一張審批卡片至團隊時間線。在背景執行緒呼叫（要查資料庫、
/// 拿團隊的鎖）；不是團隊成員的會話直接返回，不碰任何團隊的鎖。
pub fn on_approval_arrived(store: &Store, session_id: &str, approval: &crate::approvals::Approval) {
    let Ok(Some((team, _))) = find_active_team_of_session(store, session_id) else {
        return;
    };
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    match record_approval_arrived(store, session_id, approval) {
        Ok(Some(_)) => {
            PROJECTED
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .insert(approval.id.clone());
            bump_revision();
        }
        Ok(None) => {}
        Err(error) => crate::log_warn!("团队时间线未能记下权限请求：{error:#}"),
    }
}

/// 審批收場（網頁上決定、終端裡選、hook 斷線或逾時、會話結束）時把時間線上的卡片標成已處理並同步
/// 任務狀態。由 `approvals.rs` 的 `serve` 在等著的 hook 收尾時呼叫（背景執行緒）。
pub fn on_approval_resolved(store: &Store, approval_id: &str, outcome: &Outcome) {
    let projected = PROJECTED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .remove(approval_id);
    if !projected {
        return;
    }
    match record_approval_resolved(store, approval_id, outcome) {
        Ok(true) => bump_revision(),
        Ok(false) => {}
        Err(error) => crate::log_warn!("团队时间线未能记下权限请求的结果：{error:#}"),
    }
}

/// 這個後端啟動的時間：之前的請求都已失效（等著的 hook 已隨舊的後端斷開），卡片標成已失效。
static BOOTED_AT: LazyLock<u64> = LazyLock::new(now);
static BOOT_SWEPT: AtomicBool = AtomicBool::new(false);

/// 後端重新啟動後第一次輪詢：上一個後端留下、還沒收場的審批卡標成已失效，不會一直停在等你。
fn expire_approvals_from_before_boot(store: &Store) {
    if BOOT_SWEPT.swap(true, Ordering::SeqCst) {
        return;
    }
    let stale: Vec<String> = {
        let conn = store.0.lock().unwrap();
        let Ok(mut stmt) = conn.prepare(
            "SELECT json_extract(payload_json, '$.approvalId') FROM team_events
             WHERE kind = 'approval' AND created_at < ?1
               AND json_extract(payload_json, '$.resolved') IS NOT 1
               AND json_extract(payload_json, '$.approvalId') IS NOT NULL",
        ) else {
            return;
        };
        stmt.query_map(params![*BOOTED_AT as i64], |row| row.get::<_, String>(0))
            .map(|rows| rows.filter_map(|row| row.ok()).collect())
            .unwrap_or_default()
    };
    let mut expired = false;
    for id in stale {
        expired |= record_approval_resolved(store, &id, &Outcome::Expired).unwrap_or(false);
    }
    if expired {
        bump_revision();
    }
}

/// 計算跨成員分支的檔案重疊清單：凡被 2 個以上未合併分支共同觸及的檔案皆列入衝突預檢警示。
pub fn detect_file_overlaps(
    entries: &[(String, String, String, Vec<String>)],
) -> Vec<TeamFileConflict> {
    let mut by_file: std::collections::BTreeMap<String, Vec<ConflictParticipant>> =
        std::collections::BTreeMap::new();
    for (session_id, display_name, branch, files) in entries {
        for file in files {
            by_file
                .entry(file.clone())
                .or_default()
                .push(ConflictParticipant {
                    session_id: session_id.clone(),
                    display_name: display_name.clone(),
                    branch: branch.clone(),
                });
        }
    }
    by_file
        .into_iter()
        .filter(|(_, members)| members.len() > 1)
        .map(|(file, members)| TeamFileConflict { file, members })
        .collect()
}

/// 成員或協調命令匯報階段結論並同步任務狀態。
async fn report_update(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(id): Path<String>,
    Json(req): Json<ReportUpdateRequest>,
) -> ApiResult<Json<TeamEvent>> {
    let event = blocking(move || -> Result<Option<TeamEvent>> {
        let locks = team_locks(&id);
        let _write = hold(&locks.write);
        let Some(_team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let summary = notice_markdown::trim_blank_lines(&req.summary);
        if summary.is_empty() || summary.chars().count() > MESSAGE_MAX_CHARS {
            bail!("请输入 1–{MESSAGE_MAX_CHARS} 字的汇报内容");
        }
        let members = load_members(&state.store, &id)?;
        let Some(reporter) = members.iter().find(|m| m.session_id == req.session_id) else {
            bail!("此会话不是团队成员");
        };
        let tasks = load_tasks(&state.store, &id)?;
        let target_task = match req.task_id.as_deref() {
            Some(tid) => tasks.iter().find(|t| t.id == tid),
            None => turn_task(&state.store, &tasks, &req.session_id),
        };
        let duty = leadership::load(&state.store, &id)?;
        let route = duty.route(&id).filter(|route| route.session_id == req.session_id);
        let guarded_target = duty.leadership_epoch != 0 && target_task.is_some_and(|task| {
            task.assignee_session_id.as_deref() != Some(req.session_id.as_str())
                || (route.is_some() && req.task_id.is_some() && req.status.as_deref() == Some("running"))
        });
        let input = if guarded_target {
            anyhow::ensure!(route.is_some(), "只能汇报分派给此成员的任务");
            Some(running_runtime(&state.sessions, &req.session_id).context("统筹会话未在运行")?)
        } else { None };
        let reopen = target_task.filter(|_| {
            route.is_some() && req.task_id.is_some() && req.status.as_deref() == Some("running")
        });
        let is_progress_report =
            target_task.is_some() && req.status.as_deref() == Some("running") && reopen.is_none();
        if let (Some(task), Some(status)) = (target_task, req.status.as_deref()) {
            check_report_status(&state.store, task, status, reopen.is_some(), false)?;
        }
        let waiting_on = match req
            .waiting_on
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => {
                if req.status.as_deref() != Some("blocked") {
                    bail!("仅汇报任务受阻时才能指定等待对象");
                }
                Some(flow_records::parse_waiting_on(raw, flow_records::Caller::Page)?)
            }
            None => None,
        };
        let kind = match req.status.as_deref() {
            Some("blocked") => "task_blocked",
            Some("done") => "task_done",
            _ => "member_update",
        };
        let unfinished = watchdog::member_has_external_work(&state.sessions,&state.store,&id,&req.session_id);
        let save = || -> Result<(TeamEvent, Value)> {
        let mut db=state.store.0.lock().unwrap();
        let tx=db.transaction()?;
        if let Some(route) = &route { route.require(&tx)?; }
        if let (Some(task), Some(status)) = (target_task, req.status.as_deref()) {
            if matches!(status, "pending" | "running" | "waiting_approval" | "blocked" | "done") {
                write_report_task_status(&tx, &task.id, status)?;
            }
        }
        if let Some(task)=reopen {
            watchdog::reopen(&tx,task,now())?;
            notice::clear_task_done_buffer(&tx, &id, &task.id)?;
        }
        let classified = match target_task.filter(|_| req.task_id.is_some()) {
            Some(task)=>watchdog::reported(&tx,task,&req.session_id,req.status.as_deref(),summary,unfinished,now())?,
            None=>json!({"workKind":"progress"}),
        };
        let event = if is_progress_report {
            let task = target_task.unwrap();
            heartbeat::replace_task_progress_event(
                &tx,
                &id,
                &req.session_id,
                task,
                summary,
                &classified,
                req.task_id.is_some(),
            )?
        } else {
            let mut payload = json!({
                "text": summary,
                "summary": clip_turn_summary(summary, 299),
                "taskCode": target_task.map(|t| t.code.clone()),
                "taskTitle": target_task.map(|t| t.title.clone()),
                "status": req.status,
                "workKind":classified["workKind"], "workTaskId":target_task.filter(|_| req.task_id.is_some()).map(|task|&task.id),
                "attemptId":classified["attemptId"], "conclusionKey":classified["conclusionKey"],
            });
            if let Some(waiting_on) = waiting_on {
                payload["waitingOn"] = json!(waiting_on);
            }
            insert_event(
                &tx,
                &id,
                kind,
                Some(&req.session_id),
                target_task.map(|t| t.id.as_str()),
                payload,
            )?
        };
        tx.commit()?;
        Ok((event, classified))
        };
        let (event, classified) = if let Some(runtime) = input {
            runtime.with_team_input(LeaderInputAuth {
                credential_id: &credential.id, page: req.page.as_deref(), owner_key: req.owner_key.as_deref(), freshly_woken: false,
            }, save)??
        } else { save()? };
        if let Some(task)=reopen {
            notice::reset_task_notices(&id,&task.id);
            notice::forget_task_done_notices(&id,&task.id);
        }
        if let (Some(task), Some(status)) = (target_task, req.status.as_deref()) {
            if status != "running" {
                heartbeat::withdraw_task_reminders(
                    &state.sessions,
                    &id,
                    &task.id,
                    task.assignee_session_id.as_deref(),
                );
            }
        }
        if !is_progress_report {
            if let Some(task)=target_task.filter(|_| classified["workKind"]=="conclusion") {
                let notice = if req.status.as_deref() == Some("done") {
                    // 網頁手動回報完成不會有緊接著的 CLI 本輪結束回覆，不設 60 秒延後等待。
                    Notice::new(NoticeKind::Turn, reporter, Some(task))
                        .classified(&classified)
                        .reported_done(None)
                        .full_summary(summary)
                } else {
                    Notice::new(NoticeKind::Turn, reporter, Some(task))
                        .classified(&classified)
                        .summary(summary)
                };
                queue_notice(&state.store, &_team, reporter, notice);
            } else if req.task_id.is_none() && req.status.is_none() {
                queue_notice(
                    &state.store,
                    &_team,
                    reporter,
                    Notice::member_report(reporter, summary),
                );
            }
        }
        bump_revision();
        Ok(Some(event))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(event))
}

/// 掃描團隊所有 worktree 成員分支的改動檔案與衝突預檢結果。
async fn team_changes(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<TeamChangesReport>> {
    let report = blocking(move || -> Result<Option<TeamChangesReport>> {
        let Some(team) = load_team(&state.store, &id)? else {
            return Ok(None);
        };
        let report = changes_report(&state.sessions, &state.store, &team)?;
        // 順便更新摘要的「未合并分支数」：剛照 git 算過。
        let pending = report
            .branches
            .iter()
            .filter(|branch| branch.dirty_count > 0 || (!branch.merged && branch.ahead > 0))
            .count();
        set_unmerged(&id, pending);
        Ok(Some(report))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(report))
}

/// 會話此刻的資料：執行中的照記憶體裡的那一份（刪除 worktree 等改動先寫在這裡），其他的照資料庫。
fn current_info(sessions: &Manager, store: &Store, session_id: &str) -> Option<SessionInfo> {
    if is_pending_session(session_id) {
        return None;
    }
    let live = sessions.live.lock().unwrap().get(session_id).cloned();
    match live {
        Some(runtime) => Some(runtime.info.lock().unwrap().clone()),
        None => store.session(session_id).ok(),
    }
}

/// 成員此刻在工作或等你處理：CLI 正在做、停下來等子代理、等你回應，有等你決定的請求，或會話正在結束（程序
/// 可能還在寫檔）。合併前不替它提交。
fn member_working(sessions: &Manager, session_id: &str) -> bool {
    if is_pending_session(session_id) {
        return false;
    }
    let Some(runtime) = sessions.live.lock().unwrap().get(session_id).cloned() else {
        return false;
    };
    if runtime.info.lock().unwrap().status != "running" {
        return false;
    }
    let cli = runtime.cli.lock().unwrap().map(|(state, _)| state);
    runtime.ending.load(Ordering::Relaxed)
        || matches!(
            cli,
            Some(CliState::Busy | CliState::Background | CliState::Waiting)
        )
        || !runtime.approvals.lock().unwrap().is_empty()
}

/// 團隊各成員 worktree 分支的改動與衝突預檢。主工作目錄的狀態用不到，不跑（原本每個
/// 成員各跑一次主專案的 `git status`）。同一個 worktree（恢復過的會話與原會話共用）只列一次。
fn changes_report(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
) -> Result<TeamChangesReport> {
    let project = find_project(store, &team.project_id)?;
    let project_path = std::path::Path::new(&project.path);
    let members = load_members(store, &team.id)?;
    let mut branches = Vec::new();
    let mut overlap_input = Vec::new();
    let mut seen = HashSet::new();
    for member in members {
        let Some(info) = current_info(sessions, store, &member.session_id) else {
            continue;
        };
        let Some(wt) = info.worktree.filter(|w| w.live()) else {
            continue;
        };
        if !seen.insert(wt.path.clone()) {
            continue;
        }
        let status = crate::worktree::branch_status(project_path, &wt);
        let files = crate::worktree::touched_files(project_path, &wt);
        if !status.merged && !files.is_empty() {
            overlap_input.push((
                member.session_id.clone(),
                member.display_name.clone(),
                wt.branch.clone(),
                files.clone(),
            ));
        }
        branches.push(TeamBranchChange {
            working: member_working(sessions, &member.session_id),
            session_id: member.session_id,
            display_name: member.display_name,
            agent: info.agent,
            branch: wt.branch,
            base: wt.base,
            ahead: status.ahead.unwrap_or(0),
            dirty_count: status.changes,
            merged: status.merged,
            files,
        });
    }
    let conflicts = detect_file_overlaps(&overlap_input);
    Ok(TeamChangesReport {
        team_id: team.id.clone(),
        branches,
        conflicts,
    })
}

/// 依序合併指定（或全部未合併）團隊成員的 worktree 分支回主分支。
async fn merge_team(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(req): Json<MergeTeamRequest>,
) -> ApiResult<Json<Value>> {
    let results = blocking(move || merge_members(&state.sessions, &state.store, &id, &req))
        .await?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(json!({ "results": results })))
}

/// 合併成員的分支：
/// - 預設只合併已提交的；worktree 裡沒提交的改動不動，結果寫出還有幾個沒合併（`uncommitted`），一個提交都沒有
///   的分支不合併、說明原因。
/// - 選了「先提交」（`commit_dirty`）才替成員提交，工作中、等你處理的成員跳過（`skipped`）。
/// - 合併沒成功時主工作目錄回到合併前（`worktree::merge`），替你做的提交也撤銷（`worktree::undo_commit`），
///   改動照舊留在 worktree 裡、沒提交。
/// - 成功之後不刪 worktree：成員可能還在用、之後還會再派任務給它（刪掉後喚醒會改在專案目錄裡工作），清理留到
///   歸檔時。
///
/// 團隊不存在時是 None。要跑 git：拿團隊的 `slow`，寫時間線時才拿 `write`。
fn merge_members(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    req: &MergeTeamRequest,
) -> Result<Option<Vec<BranchMergeOutcome>>> {
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let Some(team) = load_team(store, team_id)? else {
        return Ok(None);
    };
    let project = find_project(store, &team.project_id)?;
    let project_path = std::path::Path::new(&project.path);
    let members = load_members(store, team_id)?;
    let mode = req.mode.unwrap_or(crate::worktree::Mode::Merge);

    let mut outcomes = Vec::new();
    let mut seen = HashSet::new();
    for member in members {
        if !req.session_ids.is_empty() && !req.session_ids.contains(&member.session_id) {
            continue;
        }
        let Some(info) = current_info(sessions, store, &member.session_id) else {
            continue;
        };
        let Some(wt) = info.worktree.filter(|w| w.live()) else {
            continue;
        };
        if !seen.insert(wt.path.clone()) {
            continue;
        }
        let status = crate::worktree::branch_status(project_path, &wt);
        if status.merged && status.changes == 0 {
            continue;
        }
        let mut auto = None;
        if status.changes > 0 {
            if req.commit_dirty {
                if member_working(sessions, &member.session_id) {
                    outcomes.push(BranchMergeOutcome {
                        skipped: true,
                        ..BranchMergeOutcome::failed(
                            &member,
                            &wt.branch,
                            format!(
                                "「{}」正在工作或等待处理，未自动提交，已跳过",
                                member.display_name
                            ),
                        )
                    });
                    continue;
                }
                let message = format!(
                    "team({}): {} 合并前提交改动",
                    team.name, member.display_name
                );
                match crate::worktree::commit_undoable(&wt, &message) {
                    Ok(commit) => auto = commit,
                    Err(error) => {
                        outcomes.push(BranchMergeOutcome::failed(
                            &member,
                            &wt.branch,
                            describe(&error),
                        ));
                        continue;
                    }
                }
            } else if status.merged || status.ahead.unwrap_or(0) == 0 {
                outcomes.push(BranchMergeOutcome::failed(
                    &member,
                    &wt.branch,
                    format!(
                        "有 {} 个未提交的改动，尚未合并：可选择「合并前提交未提交的改动」，或请成员提交后再合并",
                        status.changes
                    ),
                ));
                continue;
            }
        }
        match crate::worktree::merge(project_path, &wt, mode, None) {
            Ok(merged) => {
                let uncommitted = (auto.is_none() && status.changes > 0).then_some(status.changes);
                let mut text = format!(
                    "已将「{}」的分支 {} 合并到 {}（{} 个提交，{}）",
                    member.display_name, wt.branch, wt.base, merged.commits, merged.commit
                );
                if auto.is_some() {
                    text.push_str("，合并前已提交未提交的改动");
                }
                if let Some(count) = uncommitted {
                    text.push_str(&format!("；另有 {count} 个未提交的改动未合并"));
                }
                {
                    let _write = hold(&locks.write);
                    let _ = append_event(
                        store,
                        team_id,
                        "system",
                        Some(&member.session_id),
                        None,
                        json!({ "text": text }),
                    );
                }
                outcomes.push(BranchMergeOutcome {
                    session_id: member.session_id.clone(),
                    display_name: member.display_name.clone(),
                    branch: wt.branch.clone(),
                    ok: true,
                    commit: Some(merged.commit),
                    commits: Some(merged.commits),
                    error: None,
                    skipped: false,
                    auto_committed: auto.is_some(),
                    uncommitted,
                });
            }
            Err(error) => {
                let mut message = describe(&error);
                if let Some(commit) = auto {
                    match crate::worktree::undo_commit(&wt, &commit) {
                        Ok(()) => message.push_str("；已撤销合并前的自动提交，改动仍未提交"),
                        Err(undo) => message
                            .push_str(&format!("；合并前的自动提交未能撤销：{}", describe(&undo))),
                    }
                }
                outcomes.push(BranchMergeOutcome::failed(&member, &wt.branch, message));
            }
        }
    }
    if !outcomes.is_empty() {
        // 合併、提交之後重算「未合并分支数」（要跑 git，不拿 `write`）。
        set_unmerged(team_id, count_unmerged(sessions, store, &team));
        bump_revision();
    }
    Ok(Some(outcomes))
}

/// 等會話結束（程序真的結束、存好結束的狀態），最多等到 `deadline`。傳回結束了沒有。
fn wait_ended(sessions: &Manager, session_id: &str, deadline: u64) -> bool {
    let Some(runtime) = sessions.live.lock().unwrap().get(session_id).cloned() else {
        return true;
    };
    loop {
        if runtime.info.lock().unwrap().status != "running" {
            return true;
        }
        if now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// 歸檔時最多等成員的會話結束多久。
const ARCHIVE_END_WAIT_MS: u64 = 15_000;

/// 歸檔時結束成員的會話、清理已合併的 worktree（照 worktree 接口刪除的做法）：
/// - 結束會話時等程序真的結束（`terminate` 只是送出結束，程序可能還在寫檔），等不到的寫在 `still_running`。
/// - 還有會話在跑、用著那個 worktree 的不刪（`running`），只刪已合併、沒有沒提交改動的。
/// - 刪掉之後照 `worktree_api::mark_removed_in` 記下：執行中的會話改記憶體裡那一份（程序結束時存的是它，不會把
///   刪除的時間蓋掉），同一個 worktree 的其他會話紀錄（休眠恢復前的舊會話）也記上，CLI 的工作目錄改回專案。
///
/// 要啟動 git、等程序結束：拿著團隊的 `slow`、不拿 `write` 呼叫。
fn archive_members(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    members: &[TeamMemberRecord],
    terminate: bool,
    cleanup: bool,
) -> ArchiveReport {
    let mut report = ArchiveReport::default();
    let started: Vec<&TeamMemberRecord> = members
        .iter()
        .filter(|member| !is_pending_session(&member.session_id))
        .collect();
    if terminate {
        let mut ending = Vec::new();
        for member in &started {
            let running = sessions
                .live
                .lock()
                .unwrap()
                .get(&member.session_id)
                .is_some_and(|runtime| runtime.info.lock().unwrap().status == "running");
            if running && sessions.terminate(&member.session_id).is_ok() {
                ending.push(*member);
            }
        }
        let deadline = now() + ARCHIVE_END_WAIT_MS;
        for member in ending {
            if wait_ended(sessions, &member.session_id, deadline) {
                report.terminated.push(member.display_name.clone());
            } else {
                report.still_running.push(member.display_name.clone());
            }
        }
    }
    if cleanup {
        let project = match find_project(store, &team.project_id) {
            Ok(project) => project,
            Err(_) => return report,
        };
        let project_path = std::path::Path::new(&project.path);
        let mut seen = HashSet::new();
        for member in &started {
            let Some(info) = current_info(sessions, store, &member.session_id) else {
                continue;
            };
            let Some(wt) = info.worktree.filter(|w| w.live()) else {
                continue;
            };
            if !seen.insert(wt.path.clone()) {
                continue;
            }
            let item = |reason: Option<&'static str>, message: Option<String>| CleanupItem {
                session_id: member.session_id.clone(),
                display_name: member.display_name.clone(),
                branch: wt.branch.clone(),
                reason,
                message,
            };
            if crate::worktree_api::in_use(sessions, &wt.path) {
                report
                    .skipped
                    .push(item(Some("running"), Some("成员的 CLI 仍在运行".into())));
                continue;
            }
            let status = crate::worktree::branch_status(project_path, &wt);
            if status.changes > 0 {
                report.skipped.push(item(
                    Some("dirty"),
                    Some(format!("有 {} 个未提交的改动", status.changes)),
                ));
                continue;
            }
            if !status.merged {
                report.skipped.push(item(
                    Some("unmerged"),
                    Some(format!("有 {} 个提交尚未合并", status.ahead.unwrap_or(0))),
                ));
                continue;
            }
            let options = crate::worktree::Removal {
                force: false,
                delete_branch: true,
                force_branch: false,
            };
            let removed = crate::worktree::remove(project_path, &wt, options)
                .and_then(|_| crate::worktree_api::mark_removed_in(sessions, store, &wt.path));
            match removed {
                Ok(()) => report.cleaned.push(item(None, None)),
                Err(error) => report
                    .skipped
                    .push(item(Some("failed"), Some(describe(&error)))),
            }
        }
    }
    for member in &started {
        clear_turn_tracker(&member.session_id);
    }
    forget_unmerged(&team.id);
    report
}

// ---------------------------------------------------------------------------------------------------------------------
// 刪除會話、移除專案時的團隊資料（原本都不碰團隊的四張表）

/// 會話被刪除（`Manager::remove`）：它是哪個團隊的成員，成員就改回待啟動（換一個新的佔位 ID），下次收到訊息或
/// 任務時啟動成新的會話（worktree 照 `worktree::free_name` 換名稱，不撞舊的）；分給它、還在進行的任務標成已暫停，
/// 可以重試或轉派。只拿各團隊的 `write`：呼叫的一方可能拿著建立會話的鎖，不能等 `slow`。
/// 傳回該會話是否在任何團隊成員表中被找到。
pub fn forget_session(store: &Store, session_id: &str) -> bool {
    if is_pending_session(session_id) {
        return false;
    }
    let teams = teams_of_session(store, session_id);
    for team_id in &teams {
        let locks = team_locks(team_id);
        let _write = hold(&locks.write);
        let Ok(members) = load_members(store, team_id) else {
            continue;
        };
        let Some(member) = members.into_iter().find(|m| m.session_id == session_id) else {
            continue;
        };
        let pending = new_pending_session_id();
        if let Err(error) = replace_member_session(store, team_id, session_id, &pending) {
            crate::log_warn!("会话已删除，团队成员未能改回待启动：{error:#}");
            continue;
        }
        let _ = set_briefed(store, team_id, &pending, None);
        let active = load_team(store, team_id)
            .ok()
            .flatten()
            .is_some_and(|team| team.status != "archived");
        if !active {
            continue;
        }
        let open: Vec<TeamTask> = load_tasks(store, team_id)
            .unwrap_or_default()
            .into_iter()
            .filter(|task| {
                task.assignee_session_id.as_deref() == Some(pending.as_str())
                    && matches!(
                        task.status.as_str(),
                        "pending" | "running" | "waiting_approval"
                    )
            })
            .collect();
        for task in open {
            {
                let conn = store.0.lock().unwrap();
                let _ = conn.execute(
                    "UPDATE team_tasks SET status = 'blocked', updated_at = ?1, wait_reason = NULL WHERE id = ?2",
                    params![now() as i64, task.id],
                );
            }
            let _ = append_event(
                store,
                team_id,
                "recovery",
                Some(&pending),
                Some(&task.id),
                json!({
                    "taskCode": task.code,
                    "taskTitle": task.title,
                    "text": format!("成员「{}」的会话已删除，任务已暂停，可重试或转派给其他成员", member.display_name),
                }),
            );
            notice_member_task(store, team_id, &task, NoticeKind::Deleted);
        }
        let _ = append_event(
            store,
            team_id,
            "system",
            Some(&pending),
            None,
            json!({
                "text": format!("成员「{}」的会话已删除，收到消息或任务时重新启动", member.display_name),
            }),
        );
        mark_unmerged_stale(team_id);
    }
    clear_turn_tracker(session_id);
    if !teams.is_empty() {
        bump_revision();
    }
    !teams.is_empty()
}

/// 專案從 Tap-Code 移除（`Manager::remove_project`，它的會話已一起刪掉）：它的團隊連同成員、任務與時間線一起刪掉，
/// 不再出現在清單與推送裡（原本留著，每秒被輪詢，每個操作都回「所属项目不存在」）。不歸檔：會話都已刪掉，留下的
/// 團隊打不開、也接不回去。等各團隊正在進行的操作做完（拿 `slow`）才刪：呼叫的一方不能拿著建立會話的鎖。傳回
/// 刪了幾個團隊。
pub fn forget_project(store: &Store, project_id: &str) -> Result<usize> {
    let ids: Vec<String> = {
        let conn = store.0.lock().unwrap();
        let mut stmt = conn.prepare("SELECT id FROM teams WHERE project_id = ?1")?;
        let rows = stmt
            .query_map(params![project_id], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    for id in &ids {
        let locks = team_locks(id);
        let _slow = hold(&locks.slow);
        let _write = hold(&locks.write);
        for session_id in load_members(store, id)?
            .into_iter()
            .map(|member| member.session_id)
        {
            clear_turn_tracker(&session_id);
        }
        let mut conn = store.0.lock().unwrap();
        let transaction = conn.transaction()?;
        for table in [
            "team_events",
            "team_tasks",
            "team_requirements",
            "team_batches",
            "team_task_reviews",
            "team_task_attempts",
            "team_notice_round_receipts",
            "team_watchdog_outbox",
            "team_watchdog_wake",
            "team_watchdog_incidents",
            "team_watchdog_work",
            "team_watchdog_requests",
            "team_watchdog_reminders",
            "team_watchdog_cycles",
            "team_leader_handoff_draft_requests",
            "team_leader_handoff_drafts",
            "team_leader_handoffs",
            "team_leader_requests",
            "team_leader_transfer_items",
            "team_leader_notice_buffer",
            "team_leader_transfers",
            "team_leader_leave_work",
            "team_leader_leave_results",
            "team_leader_return_due",
            "team_leader_leave_receipts",
            "team_leader_terms",
            "team_members",
            "team_reviews",
            "team_review_requests",
            "team_leader_review_requests",
            "team_review_interviews",
            "team_review_session_aliases",
            "team_flow_steps",
            "team_dependencies",
            "team_waits",
            "team_wait_targets",
            "team_wait_requests",
            "team_deliveries",
        ] {
            transaction.execute(
                &format!("DELETE FROM {table} WHERE team_id = ?1"),
                params![id],
            )?;
        }
        transaction.execute("DELETE FROM teams WHERE id = ?1", params![id])?;
        transaction.commit()?;
        drop(conn);
        forget_unmerged(id);
        forget_notices(store, id);
        flow::invalidate_diagram_cache(store, id);
    }
    if !ids.is_empty() {
        LOCKS
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .retain(|id, _| !ids.contains(id));
        bump_revision();
    }
    Ok(ids.len())
}

// ---------------------------------------------------------------------------------------------------------------------
// 「未合并分支数」的快取

/// 一個團隊的「未合并分支数」：算好的數字、什麼時候算的、要不要重算。
#[derive(Debug, Clone, Copy)]
struct Unmerged {
    count: usize,
    at: u64,
    stale: bool,
}

/// 各團隊算好的「未合并分支数」。摘要每秒可能建好幾次、也在事件通道的非同步迴圈裡建，
/// 不能跑 git：只讀這裡。背景的輪詢每秒最多重算一個團隊（沒算過的、標成要重算的、超過 `UNMERGED_TTL_MS` 的），
/// 合併、讀「分支改动」時直接換成剛算的。
static UNMERGED: LazyLock<Mutex<HashMap<String, Unmerged>>> = LazyLock::new(Default::default);

/// 沒有事件時多久重算一次（成員可能在終端裡自己提交）。
const UNMERGED_TTL_MS: u64 = 60_000;

fn unmerged_of(team_id: &str) -> usize {
    UNMERGED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .get(team_id)
        .map_or(0, |entry| entry.count)
}

/// 分支可能變了（成員一輪做完、加入或移出成員、成員啟動）：下一次輪詢時重算。
fn mark_unmerged_stale(team_id: &str) {
    if let Some(entry) = UNMERGED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .get_mut(team_id)
    {
        entry.stale = true;
    }
}

fn forget_unmerged(team_id: &str) {
    UNMERGED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .remove(team_id);
}

/// 記下剛算好的數字；跟之前不同時遞增修訂號（頁面上的摘要跟著更新）。
fn set_unmerged(team_id: &str, count: usize) {
    let previous = UNMERGED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(
            team_id.to_string(),
            Unmerged {
                count,
                at: now(),
                stale: false,
            },
        );
    if previous.map(|entry| entry.count) != Some(count) {
        bump_revision();
    }
}

/// 照現在的 git 狀態算：已啟動的成員的 worktree 還有東西沒進 base 的有幾個（同一個 worktree 只算一次）。要跑 git，
/// 不要拿著團隊的 `write` 呼叫。
fn count_unmerged(sessions: &Manager, store: &Store, team: &TeamRecord) -> usize {
    let Ok(project) = find_project(store, &team.project_id) else {
        return 0;
    };
    let project_path = std::path::Path::new(&project.path);
    let Ok(members) = load_members(store, &team.id) else {
        return 0;
    };
    let mut seen = HashSet::new();
    members
        .iter()
        .filter_map(|member| current_info(sessions, store, &member.session_id)?.worktree)
        .filter(|wt| wt.live() && seen.insert(wt.path.clone()))
        .filter(|wt| crate::worktree::pending_work(project_path, wt))
        .count()
}

/// 每秒的輪詢：重算一個最需要重算的團隊（沒算過的優先，其次是標成要重算的、最久沒算的），放掉已不在進行中的
/// 團隊。
fn refresh_unmerged(sessions: &Manager, store: &Store, teams: &[TeamRecord], now_ms: u64) {
    let next = {
        let mut cache = UNMERGED
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        cache.retain(|id, _| teams.iter().any(|team| &team.id == id));
        teams
            .iter()
            .filter_map(|team| match cache.get(&team.id) {
                None => Some((0, team)),
                Some(entry)
                    if entry.stale || now_ms.saturating_sub(entry.at) >= UNMERGED_TTL_MS =>
                {
                    Some((entry.at.max(1), team))
                }
                Some(_) => None,
            })
            .min_by_key(|(at, _)| *at)
            .map(|(_, team)| team.clone())
    };
    if let Some(team) = next {
        set_unmerged(&team.id, count_unmerged(sessions, store, &team));
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Phase 3：三大 CLI 本機協調子命令（經 hooks.sock）與成員單輪摘要自動回流

/// 成員此刻看得到的狀態（團隊摘要裡成員的狀態、待批數與排隊數照它算）：有變動就遞增修訂號，頁面上
/// 成員的狀態跟著更新（原本只在團隊資料寫入時遞增，成員在空閒、工作之間變化
/// 或會話結束時不推送）。
#[derive(Debug, Clone, Copy, PartialEq)]
struct Observed {
    cli: CliState,
    ended: bool,
    approvals: usize,
    queue: usize,
}

/// 記錄各成員上次觀測到的狀態與開始空閒的時間。
#[derive(Debug, Clone)]
struct MemberTrack {
    seen: Observed,
    idle_since_ms: Option<u64>,
}

static TURN_TRACKER: LazyLock<Mutex<HashMap<String, MemberTrack>>> =
    LazyLock::new(Default::default);

fn clear_turn_tracker(session_id: &str) {
    let mut tracker = TURN_TRACKER
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    tracker.remove(session_id);
}

/// 傳回上一次觀測的狀態與開始空閒的時間。
fn observe_member(session_id: &str, seen: Observed, now_ms: u64) -> (Observed, Option<u64>) {
    let mut tracker = TURN_TRACKER
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let entry = tracker
        .entry(session_id.to_string())
        .or_insert(MemberTrack {
            seen,
            idle_since_ms: None,
        });
    let previous = entry.seen;
    entry.seen = seen;
    if !seen.ended && seen.cli == CliState::Idle {
        entry.idle_since_ms.get_or_insert(now_ms);
    } else {
        entry.idle_since_ms = None;
    }
    (previous, entry.idle_since_ms)
}

/// 判斷某個運行中成員是否已達到空閒自動休眠門檻（純函式，便於單元測試）。
pub fn should_auto_sleep(
    idle_sleep_minutes: u32,
    now_ms: u64,
    idle_since_ms: Option<u64>,
    last_input_ms: u64,
    last_output_ms: u64,
) -> bool {
    if idle_sleep_minutes == 0 {
        return false;
    }
    let Some(idle_since) = idle_since_ms else {
        return false;
    };
    let threshold_ms = (idle_sleep_minutes as u64).saturating_mul(60_000);
    let quiet_since = idle_since.max(last_input_ms).max(last_output_ms);
    now_ms.saturating_sub(quiet_since) >= threshold_ms
}

/// 這一輪在對話紀錄裡改過幾個檔案：最後一則你的訊息之後，成功、帶差異（或增刪行數）的工具結果，照那一步的
/// 摘要（檔案路徑）去重；讀到的檔尾沒有這一輪的開頭時只算讀到的那一段。照事件格式（`transcript::Event`）算，
/// 不分是哪一種 CLI。
pub fn edited_in_turn(events: &[crate::transcript::Event]) -> usize {
    let mut edits = replies::TurnEdits::default();
    for event in events {
        edits.observe(event);
    }
    edits.count()
}

/// 單輪摘要卡寫的檔案數與範圍：成員在自己的 worktree 裡時照那個
/// worktree 算（分支相對 base 已提交與還沒提交的，跟「分支改动」一致，範圍 `branch`）；在專案目錄裡時照這一輪的
/// 對話紀錄算（`edited_in_turn`，共用目錄裡別人的改動不算進來，範圍 `turn`）。在 worktree 裡的要跑 git，不要拿著
/// 鎖呼叫。
fn turn_files(
    store: &Store,
    team: &TeamRecord,
    session_id: &str,
    edited: usize,
) -> Option<(usize, &'static str)> {
    let worktree = store
        .session(session_id)
        .ok()
        .and_then(|info| info.worktree)
        .filter(|worktree| worktree.live());
    match worktree {
        Some(worktree) => {
            let project = find_project(store, &team.project_id).ok()?;
            let files =
                crate::worktree::touched_files(std::path::Path::new(&project.path), &worktree);
            Some((files.len(), "branch"))
        }
        None => Some((edited, "turn")),
    }
}

/// 清理通知與文字狀態使用的短摘要；時間線另外保存原始全文。
pub fn clip_turn_summary(raw: &str, max_chars: usize) -> String {
    let cleaned = raw
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    let mut out: String = cleaned.chars().take(max_chars).collect();
    if cleaned.chars().count() > max_chars {
        out.push('…');
    }
    out
}

/// 依成員名稱或會話 ID 查找成員失敗的原因。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MemberLookupError {
    NotFound,
    Ambiguous(Vec<String>),
}

impl MemberLookupError {
    pub fn into_error(&self, target: &str, with_status_hint: bool) -> anyhow::Error {
        match self {
            Self::NotFound => {
                if with_status_hint {
                    anyhow::anyhow!("找不到成员「{target}」，可用 team status 查看成员名称")
                } else {
                    anyhow::anyhow!("成员「{target}」不在团队中")
                }
            }
            Self::Ambiguous(candidates) => anyhow::anyhow!(
                "目标「{target}」匹配到多位成员：{}，请改用完整原名或会话 ID",
                candidates.join("、")
            ),
        }
    }
}

/// 依成員名稱（精確或不分大小寫）或會話 ID 尋找團隊成員；未傳入啟用中的語言轉換設定時不載入轉換引擎。
/// 命中兩位以上時回傳歧義錯誤並列出候選，不默默取第一位。
pub fn resolve_member_by_target<'a>(
    members: &'a [TeamMemberRecord],
    target: &str,
) -> Result<&'a TeamMemberRecord, MemberLookupError> {
    resolve_member_by_target_with(members, target, None)
}

/// 帶 `lang-convert` 啟用設定的成員比對（精確命中或插件停用 `cfg == None` 時均不載入引擎；
/// 僅在插件啟用且精確／大小寫皆比不到時才做簡繁等價，支援正式寫法與個人詞庫）。
pub fn resolve_member_by_target_with<'a>(
    members: &'a [TeamMemberRecord],
    target: &str,
    cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<&'a TeamMemberRecord, MemberLookupError> {
    let needle = target.trim();
    if needle.is_empty() {
        return Err(MemberLookupError::NotFound);
    }
    // 1. 精確比對（不載入語言轉換引擎）。
    if let Some(found) = members
        .iter()
        .find(|m| m.session_id == needle || m.display_name == needle)
    {
        return Ok(found);
    }
    // 2. 不分大小寫比對（不載入語言轉換引擎）。
    let lower = needle.to_lowercase();
    let ci_matches: Vec<&TeamMemberRecord> = members
        .iter()
        .filter(|m| m.display_name.to_lowercase() == lower)
        .collect();
    match ci_matches.as_slice() {
        [only] => return Ok(only),
        many if many.len() > 1 => {
            return Err(MemberLookupError::Ambiguous(
                many.iter().map(|m| m.display_name.clone()).collect(),
            ));
        }
        _ => {}
    }
    // 3. 僅當插件啟用（`cfg` 為 `Some`）、精確與大小寫皆比不到、且含漢字時才走簡繁等價；
    //    插件停用時跳過等價比對，即使打錯字也不會載入語言轉換引擎。
    let Some(cfg) = cfg else {
        return Err(MemberLookupError::NotFound);
    };
    if !crate::lang_convert::has_han(needle) {
        return Err(MemberLookupError::NotFound);
    }
    let fold_match = |config: Option<&crate::lang_convert::LangConvertConfig>| -> Result<Option<&'a TeamMemberRecord>, MemberLookupError> {
        let folded = crate::lang_convert::fold_for_match_with(needle, config);
        let matches: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| crate::lang_convert::fold_for_match_with(&m.display_name, config) == folded)
            .collect();
        match matches.as_slice() {
            [] => Ok(None),
            [only] => Ok(Some(only)),
            many => Err(MemberLookupError::Ambiguous(
                many.iter().map(|m| m.display_name.clone()).collect(),
            )),
        }
    };
    if let Some(found) = fold_match(Some(cfg))? {
        return Ok(found);
    }
    if !cfg.has_custom_rules() {
        return Err(MemberLookupError::NotFound);
    }
    fold_match(None)?.ok_or(MemberLookupError::NotFound)
}

/// 依會話查詢所屬團隊的成員名與專案驗證名稱，供投遞期語言轉換遮罩識別字使用。
pub(crate) fn lang_convert_context(
    store: &Store,
    session_id: &str,
) -> crate::lang_convert::TeamMaskContext {
    let team_and_project: Option<(String, String)> = {
        let conn = store.0.lock().unwrap();
        conn.query_row(
            "SELECT t.id, t.project_id
             FROM team_members m
             JOIN teams t ON t.id = m.team_id
             WHERE m.session_id = ?1
             LIMIT 1",
            [session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .ok()
        .flatten()
    };
    let Some((team_id, project_id)) = team_and_project else {
        return crate::lang_convert::TeamMaskContext::default();
    };
    lang_convert_context_for_team(store, &team_id, &project_id)
}

pub(crate) fn lang_convert_context_for_team(
    store: &Store,
    team_id: &str,
    project_id: &str,
) -> crate::lang_convert::TeamMaskContext {
    let member_names = load_members(store, team_id)
        .unwrap_or_default()
        .into_iter()
        .map(|m| m.display_name)
        .collect();
    let verify_names = find_project(store, project_id)
        .ok()
        .map(|project| verify::configured_names(std::path::Path::new(&project.path)))
        .unwrap_or_default();
    crate::lang_convert::TeamMaskContext {
        member_names,
        verify_names,
    }
}

/// 成員在任務進行中結束（輪詢的情況 1）：拿到鎖之後照最新的任務找它進行中的任務（可能剛被停止、重試或轉派），標成
/// 已暫停、寫恢復事件，並記下要通知統籌（統籌自己的不通知）。拿著團隊的 `write` 呼叫。傳回有沒有改。
fn pause_ended_member_task(store: &Store, team: &TeamRecord, member: &TeamMemberRecord) -> bool {
    let tasks = load_tasks(store, &team.id).unwrap_or_default();
    let running = turn_task(store, &tasks, &member.session_id)
        .filter(|task| matches!(task.status.as_str(), "running" | "waiting_approval"));
    let Some(task) = running else {
        return false;
    };
    {
        let conn = store.0.lock().unwrap();
        let _ = conn.execute(
            "UPDATE team_tasks SET status = 'blocked', updated_at = ?1 WHERE id = ?2",
            params![now() as i64, task.id],
        );
    }
    let _ = append_event(
        store,
        &team.id,
        "recovery",
        Some(&member.session_id),
        Some(&task.id),
        json!({
            "taskCode": task.code,
            "taskTitle": task.title,
            "text": format!("成员「{}」的会话已结束，任务已暂停，可重试或转派给其他成员", member.display_name),
        }),
    );
    queue_notice(
        store,
        team,
        member,
        Notice::new(NoticeKind::Ended, member, Some(&task)),
    );
    true
}

/// 成員做完一輪：有背景工作或進行中的驗證時只記進度，其餘回覆附給統籌驗收。拿著團隊的 `write` 呼叫。
#[cfg(test)]
fn record_turn(
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    text: &str,
    files: Option<(usize, &'static str)>,
    reply_key: &str,
    background: bool,
) -> bool {
    record_turn_with_work(store, team, member, text, files, reply_key, background)
}

fn record_turn_with_work(
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    text: &str,
    files: Option<(usize, &'static str)>,
    reply_key: &str,
    unfinished: bool,
) -> bool {
    let Ok(tasks) = load_tasks(store, &team.id) else {
        return false;
    };
    let assigned = turn_task(store, &tasks, &member.session_id);
    let at = now();
    let held_done = if unfinished {
        HashSet::new()
    } else {
        notice::held_done_task_ids(store, &team.id, &member.session_id, at)
    };
    let summary = clip_turn_summary(text, 299);
    let save = || -> Result<(Value, bool)> {
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        let mut classification =
            watchdog::projected(&tx, &team.id, &member.session_id, reply_key, unfinished)?;
        let mut matched_reported_done = false;
        if classification["workTaskId"].is_null() && !unfinished {
            // 若成員本輪剛把某項任務標成完成且該任務仍有延後中的完成通知，優先歸給那一項，
            // 避免因手上同時有最近送達的另一項任務而錯歸、造成統籌收到兩則通知。
            if let Some(recent_id) =
                watchdog::recent_done_task(&tx, &team.id, &member.session_id, &held_done)?
            {
                if let Some(recent_task) = tasks.iter().find(|t| t.id == recent_id) {
                    if let Some(done_work) =
                        watchdog::reported_turn(&tx, recent_task, &member.session_id, at)?
                    {
                        classification = done_work;
                        matched_reported_done = true;
                    }
                }
            }
            if classification["workTaskId"].is_null() {
                if let Some(task) = assigned {
                    if let Some(done_work) =
                        watchdog::reported_turn(&tx, task, &member.session_id, at)?
                    {
                        classification = done_work;
                        matched_reported_done = true;
                    } else {
                        classification = watchdog::conclude_current(&tx, task, reply_key, at)?;
                    }
                }
            }
        }
        let attributed = classification["workTaskId"]
            .as_str()
            .and_then(|id| tasks.iter().find(|t| t.id == id))
            .or(assigned);
        insert_event(
            &tx,
            &team.id,
            "member_update",
            Some(&member.session_id),
            attributed.map(|t| t.id.as_str()),
            json!({
                "text": text,
                "summary": summary,
                "taskCode": attributed.map(|t| t.code.clone()),
                "taskTitle": attributed.map(|t| t.title.clone()),
                "autoProjected": true,
                "replyKey": reply_key,
                "workKind":classification["workKind"],
                "workTaskId":classification["workTaskId"],
                "attemptId":classification["attemptId"],
                "conclusionKey":classification["conclusionKey"],
                "filesChanged": files.map(|(count, _)| count),
                "filesScope": files.map(|(_, scope)| scope),
            }),
        )?;
        tx.commit()?;
        Ok((classification, matched_reported_done))
    };
    if let Ok((classification, matched_reported_done)) = save() {
        let matched = classification["workTaskId"]
            .as_str()
            .and_then(|id| tasks.iter().find(|t| t.id == id));
        if let Some(task) = matched.or(assigned) {
            let base = Notice::new(NoticeKind::Turn, member, Some(task))
                .classified(&classification)
                .in_progress(unfinished)
                .files(files);
            // 成員回報完成後第一個有結論的回合：沿用同次派送收據並保留較長篇幅以便與回報合併或轉為補充；
            // 其餘回合（含之後使用者 @成员 追問）維持 300 字摘錄。
            let notice = if matched_reported_done {
                base.done_followup().full_summary(text)
            } else {
                base.summary(text)
            };
            queue_notice(store, team, member, notice);
        }
        return true;
    }
    false
}

/// 啟動活躍團隊成員狀態與額度背景監視：僅在存在活躍團隊時每秒掃描，
/// 無活躍團隊時以 `Notify` 休眠避免空轉；新建或變更團隊觸發 `bump_revision` 時即時喚醒。
pub fn spawn_poller(state: Arc<AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            let s = Arc::clone(&state);
            let active = tokio::task::spawn_blocking(move || poll_member_turns(&s))
                .await
                .unwrap_or(false);
            if active {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = tick.tick() => {}
                }
            } else {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = POLLER_WAKE.notified() => {}
                }
                tick.reset();
            }
        }
    });
}

/// 由 `spawn_poller` 於背景執行緒呼叫：監測活躍團隊成員單輪執行結束、異常停止與空閒逾時自動
/// 休眠，該通知統籌時通知；成員的狀態有變動就遞增修訂號，頁面上成員的狀態跟著更新。要喚醒休眠的統籌時另開
/// 執行緒（啟動 CLI 要幾秒，不卡住每秒的輪詢）。傳回目前是否仍有活躍團隊。
pub fn poll_member_turns(state: &Arc<AppState>) -> bool {
    if let Err(error) = quota::poll(&state.sessions, &state.store, &state.quota, now()) {
        crate::log_warn!("团队额度状态未能更新：{error:#}");
    }
    let leader_leave_running = leader_leave::tick(state);
    let (wake, returns) = poll_teams_with_returns(&state.sessions, &state.store, now());
    let at = now();
    let exhausted = state.quota.exhausted(at);
    if let Ok(teams) = load_teams(&state.store, false) {
        for team in teams {
            if let Err(error) = handoff::reconcile_writing_draft(state, &team.id, at) {
                crate::log_warn!("无法更新统筹交接说明：{error:#}");
            }
            if let Err(error) =
                leadership::handover::refill(&state.sessions, &state.store, &team.id)
            {
                crate::log_warn!("无法继续释放统筹交接消息：{error:#}");
            }
            match watchdog::sweep(&state.sessions, &state.store, &team, &exhausted, at) {
                Ok(true) => bump_revision(),
                Ok(false) => {}
                Err(error) => crate::log_warn!("团队看守未能更新：{error:#}"),
            }
            match heartbeat::tick(state, &team, at) {
                Ok(true) => bump_revision(),
                Ok(false) => {}
                Err(error) => crate::log_warn!("团队进度心跳提醒未能更新：{error:#}"),
            }
            match outbox::tick(state, &team, at) {
                Ok(true) => bump_revision(),
                Ok(false) => {}
                Err(error) => crate::log_warn!("团队看守通知未能更新：{error:#}"),
            }
            match member_limits::tick(state, &team, at) {
                Ok(true) => bump_revision(),
                Ok(false) => {}
                Err(error) => crate::log_warn!("成员内存上限未能更新：{error:#}"),
            }
            match process_watch::tick(state, &team, at) {
                Ok(true) => bump_revision(),
                Ok(false) => {}
                Err(error) => crate::log_warn!("成员进程检查未能更新：{error:#}"),
            }
        }
    }
    for team_id in wake {
        let state = Arc::clone(state);
        std::thread::spawn(move || wake_and_notify(&state.sessions, &state.store, &team_id));
    }
    for (team_id, session_id) in returns {
        let state = Arc::clone(state);
        std::thread::spawn(move || {
            if let Err(error) =
                resume_parked_tasks(&state.sessions, &state.store, &team_id, &session_id)
            {
                crate::log_warn!("成员到期回归后未能恢复送达排队任务：{error:#}");
            }
        });
    }
    leader_leave_running
        || load_teams(&state.store, false)
            .map(|teams| !teams.is_empty())
            .unwrap_or(true)
}

/// 每把鎖只用來取一個數字或短清單。直接寫在同一個 tuple 內會拿著審批鎖等待佇列鎖。
fn member_open_approvals_and_queue(runtime: &Runtime) -> (Vec<String>, usize) {
    let open_ids = runtime
        .approvals
        .lock()
        .unwrap()
        .iter()
        .filter(|pending| pending.open())
        .map(|pending| pending.id.clone())
        .collect();
    let queue = runtime.queue.lock().unwrap().items().len();
    (open_ids, queue)
}

fn member_pending_counts(runtime: &Runtime) -> (usize, usize) {
    let (open_ids, queue) = member_open_approvals_and_queue(runtime);
    (open_ids.len(), queue)
}

/// 檢查單一休假成員是否已到回歸時間；若到期則銷假、記時間線並排統籌通知。
/// 傳回 `Some(true)` 表示有擱置任務需要背景喚醒送達，`Some(false)` 表示已銷假但無擱置任務，`None` 表示未變更。
fn expire_member_vacation(
    store: &Store,
    team_id: &str,
    session_id: &str,
    now_ms: u64,
) -> Option<bool> {
    let locks = team_locks(team_id);
    let _slow = match locks.slow.try_lock() {
        Ok(guard) => guard,
        Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(TryLockError::WouldBlock) => return None,
    };
    let _write = hold(&locks.write);
    let Ok(Some(team)) = load_team(store, team_id) else {
        return None;
    };
    if team.status == "archived" {
        return None;
    }
    let Ok(mut members) = load_members(store, team_id) else {
        return None;
    };
    let member = members.iter_mut().find(|m| m.session_id == session_id)?;
    if leadership::is_leadership_seat(&member.role)
        || !member.on_vacation()
        || !member.vacation_until.is_some_and(|until| now_ms >= until)
    {
        return None;
    }
    match end_member_vacation_locked(store, &team, member, "expired", now_ms) {
        Ok(parked) => Some(!parked.is_empty()),
        Err(error) => {
            crate::log_warn!("成员休假到期自动回归失败：{error:#}");
            None
        }
    }
}

/// 休假中的成員本輪結束並閒置後立即休眠（不受 `idle_sleep_minutes` 限制）。
fn try_vacation_sleep(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
    now_ms: u64,
) -> bool {
    let locks = team_locks(team_id);
    let _slow = match locks.slow.try_lock() {
        Ok(guard) => guard,
        Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(TryLockError::WouldBlock) => return false,
    };
    let _write = hold(&locks.write);
    let Ok(Some(team)) = load_team(store, team_id) else {
        return false;
    };
    if team.status == "archived" {
        return false;
    }
    let Ok(mut members) = load_members(store, team_id) else {
        return false;
    };
    let Some(member) = members.iter_mut().find(|m| m.session_id == session_id) else {
        return false;
    };
    if !member.on_vacation() {
        return false;
    }
    if !sleep_vacation_member(sessions, store, team_id, member, now_ms) {
        return false;
    }
    let _ = append_event(
        store,
        team_id,
        "system",
        Some(session_id),
        None,
        json!({
            "text": format!("成员「{}」已完成本轮工作，进入休假休眠", member.display_name),
        }),
    );
    true
}

/// 輪詢一次；傳回要在背景喚醒統籌、送出通知的團隊。
#[cfg(test)]
fn poll_teams(sessions: &Manager, store: &Store) -> Vec<String> {
    poll_teams_with_returns(sessions, store, now()).0
}

/// 寫結論前照這一刻的 CLI 判斷：佇列每秒才更新一次快取的忙閒，紀錄可能已寫出新一輪的回覆，快取卻還停在
/// 上一輪結束時的空閒。這一刻在忙或等確認、回覆之後也沒有人再送東西進去時，回覆還在這一輪裡（`None`）。
/// 回覆之後送過東西（排著的下一則開了新的一輪）時，回覆是上一輪最後的話，照快取記下；判斷不出時也沿用快取。
fn settled_cli(
    sessions: &Manager,
    runtime: Option<&Arc<Runtime>>,
    cached: CliState,
    reply_at: u64,
) -> Option<(CliState, bool)> {
    let Some(rt) = runtime else {
        return Some((cached, false));
    };
    let cached_shells = || rt.cli_extra.lock().unwrap().detail.shells;
    match sessions.cli_view(rt) {
        (state @ (CliState::Idle | CliState::Background), detail) => Some((state, detail.shells)),
        (CliState::Unknown, _) => Some((cached, cached_shells())),
        _ if rt.entered.load(Ordering::Relaxed) > reply_at => Some((cached, cached_shells())),
        _ => None,
    }
}

/// 測試用的「放掉不再看的成員記著的狀態」：測試同一程序會平行輪詢多份隔離資料庫，成員狀態、回合追蹤與
/// 「未合并分支数」卻是整個程序共用的。照正式環境的寫法清掉或只留這份資料庫正在看的會話，會連另一項測試
/// 剛記下的狀態一起刪掉（私人評價的測試剛輪詢完、還沒讀到成員狀態就被清空）。這裡只放掉這份資料庫自己的
/// 會話與團隊，放掉的範圍與正式環境對這份資料庫做的相同。`all_teams_gone`：沒有未歸檔的團隊，連「未合并分支数」也放掉。
#[cfg(test)]
fn forget_own_state(store: &Store, watched: &HashSet<String>, all_teams_gone: bool) {
    // 先在各自的鎖內取出鍵、放開，再查資料庫：送達登記會拿著資料庫讀成員狀態，不能反過來拿著成員狀態等資料庫。
    let owned = |keys: Vec<String>, sql: &str| -> HashSet<String> {
        let db = store.0.lock().unwrap();
        keys.into_iter()
            .filter(|key| db.query_row(sql, [key], |r| r.get(0)).unwrap_or(false))
            .collect()
    };
    const SESSION: &str = "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1)
        OR EXISTS(SELECT 1 FROM team_members WHERE session_id=?1)";
    let tracked: Vec<String> = TURN_TRACKER
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .keys()
        .filter(|id| !watched.contains(*id))
        .cloned()
        .collect();
    let gone = owned(tracked, SESSION);
    TURN_TRACKER
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .retain(|session_id, _| !gone.contains(session_id));
    if all_teams_gone {
        let teams: Vec<String> = UNMERGED
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .keys()
            .cloned()
            .collect();
        let gone = owned(teams, "SELECT EXISTS(SELECT 1 FROM teams WHERE id=?1)");
        UNMERGED
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .retain(|team_id, _| !gone.contains(team_id));
    }
    let statuses: Vec<String> = MEMBER_STATUS
        .lock()
        .unwrap()
        .keys()
        .filter(|id| !watched.contains(*id))
        .cloned()
        .collect();
    let gone = owned(statuses, SESSION);
    MEMBER_STATUS
        .lock()
        .unwrap()
        .retain(|session_id, _| !gone.contains(session_id));
}

/// 輪詢一次；分別傳回需背景喚醒統籌的團隊，以及到期回歸且有擱置任務待喚醒送達的 `(team_id, session_id)`。
fn poll_teams_with_returns(
    sessions: &Manager,
    store: &Store,
    now_ms: u64,
) -> (Vec<String>, Vec<(String, String)>) {
    expire_approvals_from_before_boot(store);
    let Ok(teams) = load_teams(store, false) else {
        return (Vec::new(), Vec::new());
    };
    // 測試同一程序會平行輪詢多份隔離資料庫，不能用其中一份清除其他測試的通知匣。
    #[cfg(not(test))]
    notice::retain_notices(&teams);
    if teams.is_empty() {
        // 最後一個團隊歸檔或刪掉之後，記著的成員狀態與「未合并分支数」也放掉（原本
        // 沒有團隊時直接返回，一直留著）。
        #[cfg(not(test))]
        {
            TURN_TRACKER
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .clear();
            UNMERGED
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .clear();
            MEMBER_STATUS.lock().unwrap().clear();
        }
        #[cfg(test)]
        forget_own_state(store, &HashSet::new(), true);
        return (Vec::new(), Vec::new());
    }
    let live_map = sessions.live.lock().unwrap().clone();
    let mut bumped = false;
    let mut watched = HashSet::new();
    let mut wake = Vec::new();
    let mut returns = Vec::new();

    for team in &teams {
        let Ok(members) = load_members(store, &team.id) else {
            continue;
        };
        for mut member in members {
            // 休假到期自動回歸（含待啟動、休眠與已結束成員，後端重啟後仍有效）。
            if member.on_vacation() && member.vacation_until.is_some_and(|until| now_ms >= until) {
                if let Some(has_parked) =
                    expire_member_vacation(store, &team.id, &member.session_id, now_ms)
                {
                    bumped = true;
                    member.vacation_since = None;
                    member.vacation_until = None;
                    if has_parked {
                        returns.push((team.id.clone(), member.session_id.clone()));
                    }
                }
            }
            // 尚未啟動的佔位成員不參與輪詢與休眠計時。
            if is_pending_session(&member.session_id) {
                continue;
            }
            watched.insert(member.session_id.clone());
            if refresh_member_status(sessions, store, &member.session_id, now_ms) {
                bumped = true;
            }
            let runtime = live_map.get(&member.session_id);
            let current_cli = match runtime {
                Some(rt) => rt
                    .cli
                    .lock()
                    .unwrap()
                    .map(|(s, _)| s)
                    .unwrap_or(CliState::Unknown),
                None => CliState::Unknown,
            };
            let ended = match runtime {
                Some(rt) => rt.info.lock().unwrap().status != "running",
                None => store
                    .session(&member.session_id)
                    .map(|info| info.status != "running")
                    .unwrap_or(false),
            };
            let (approvals, queue) = match runtime {
                Some(rt) => member_pending_counts(rt),
                None => (0, 0),
            };
            let seen = Observed {
                cli: current_cli,
                ended,
                approvals,
                queue,
            };
            let (previous, idle_since_ms) = observe_member(&member.session_id, seen, now_ms);
            if previous != seen {
                bumped = true;
            }
            let was_active = matches!(previous.cli, CliState::Busy | CliState::Background);
            // 一輪做完或會話結束：分支可能多了提交或改動，「未合并分支数」下一次重算。
            if was_active && !matches!(current_cli, CliState::Busy | CliState::Background) {
                mark_unmerged_stale(&team.id);
            }

            // 情況 1：成員執行中意外結束，自動將進行中任務標為 blocked 並寫入恢復事件。
            if was_active && ended {
                let locks = team_locks(&team.id);
                let _write = hold(&locks.write);
                bumped |= pause_ended_member_task(store, team, &member);
                continue;
            }

            // 模型已可接收輸入時投影新結論；持續等待背景工作的成員也會有下一輪，不能只等 Busy → Idle。
            // 最新回覆由增量讀取快取提供，檔案沒新增回覆時不重讀整段對話；工具前的旁白不是結論，
            // 等這一輪寫出之後的回覆或結束。
            let latest = MEMBER_STATUS
                .lock()
                .unwrap()
                .get(&member.session_id)
                .and_then(|entry| {
                    let (key, text, written) = entry.latest_reply.as_ref()?;
                    (!entry.reply_turn.open() && entry.checked.get(&team.id) != Some(key))
                        .then(|| (key.clone(), text.clone(), *written, entry.edits.count()))
                });
            if !ended && matches!(current_cli, CliState::Idle | CliState::Background) {
                if let Some((key, summary, written_at, edited)) = latest {
                    let checked = match replies::needs_conclusion(
                        store,
                        &team.id,
                        &member.session_id,
                        &key,
                    ) {
                        Ok(false) => true,
                        Ok(true) => match settled_cli(sessions, runtime, current_cli, written_at) {
                            // 這一輪還在做：不記為看過，下一次輪詢再判斷。
                            None => false,
                            Some((cli, shells)) => {
                                let files = turn_files(store, team, &member.session_id, edited);
                                let locks = team_locks(&team.id);
                                let _write = hold(&locks.write);
                                let unfinished = cli == CliState::Background
                                    || shells
                                    || verify::active_requesters(store, &team.id)
                                        .map_or(true, |active| {
                                            active.contains_key(&member.session_id)
                                        });
                                let written = record_turn_with_work(
                                    store, team, &member, &summary, files, &key, unfinished,
                                );
                                bumped |= written;
                                written
                            }
                        },
                        Err(error) => {
                            crate::log_warn!("无法读取成员结论记录：{error:#}");
                            false
                        }
                    };
                    if checked {
                        if let Some(entry) =
                            MEMBER_STATUS.lock().unwrap().get_mut(&member.session_id)
                        {
                            entry.checked.insert(team.id.clone(), key);
                        }
                    }
                }
            }
            // 成員主動執行 `team report --status running` 後若未再寫出新回覆而直接停在 Idle（無背景工作與驗證），
            // 等空閒滿 CONCLUSION_GRACE（5 秒）後補送一次，避免輪詢先看到空閒、幾秒內才讀到最後回覆時重複通知；
            // 先在鎖外以輕量單列查詢判斷是否有候選，無候選時不取團隊寫鎖、不查驗證、也不讀全部任務。
            if !ended && current_cli == CliState::Idle && approvals == 0 {
                let cli_idle_since = runtime
                    .and_then(|rt| *rt.cli.lock().unwrap())
                    .and_then(|(st, since)| (st == CliState::Idle).then_some(since))
                    .or(idle_since_ms);
                let idle_settled = cli_idle_since.is_some_and(|since| {
                    now_ms.saturating_sub(since) >= watchdog::CONCLUSION_GRACE
                }) && matches!(
                    settled_cli(sessions, runtime, current_cli, now_ms),
                    Some((CliState::Idle, false))
                ) && runtime.is_none_or(|rt| {
                    rt.step.lock().unwrap().tasks.is_empty()
                        && rt.sending.load(Ordering::Relaxed) == 0
                        && !rt.typing.load(Ordering::Relaxed)
                });
                if let Some(since) = cli_idle_since.filter(|_| idle_settled) {
                    if watchdog::has_unnotified_running_candidate(
                        store,
                        &team.id,
                        &member.session_id,
                        since,
                        now_ms,
                    ) {
                        let locks = team_locks(&team.id);
                        let _write = hold(&locks.write);
                        let has_active_verify = verify::active_requesters(store, &team.id)
                            .map_or(true, |active| active.contains_key(&member.session_id));
                        if !has_active_verify {
                            if let Ok(Some((task, progress_text))) =
                                watchdog::conclude_unnotified_running_report(
                                    store,
                                    &team.id,
                                    &member.session_id,
                                    since,
                                    now_ms,
                                )
                            {
                                queue_notice(
                                    store,
                                    team,
                                    &member,
                                    Notice::new(NoticeKind::Turn, &member, Some(&task))
                                        .summary(&progress_text),
                                );
                                bumped = true;
                            }
                        }
                    }
                }
            }

            // 情況 3：休假中成員完成本輪後立即休眠；一般成員空閒滿設定分鐘數後自動休眠。
            if let Some(rt) = runtime.filter(|_| !ended && current_cli == CliState::Idle) {
                if member.on_vacation() {
                    if try_vacation_sleep(sessions, store, &team.id, &member.session_id, now_ms) {
                        bumped = true;
                    }
                    continue;
                }
                if team.idle_sleep_minutes == 0 || leadership::is_leadership_seat(&member.role) {
                    continue;
                }
                if idle_enough(rt, team.idle_sleep_minutes, now_ms, idle_since_ms) {
                    if try_auto_sleep(
                        sessions,
                        store,
                        &team.id,
                        &member.session_id,
                        idle_since_ms,
                        now_ms,
                    ) {
                        bumped = true;
                    }
                } else if approvals > 0
                    || queue > 0
                    || rt.sending.load(Ordering::Relaxed) > 0
                    || rt.typing.load(Ordering::Relaxed)
                {
                    // 有事在等（審批、排隊、送到一半、打到一半的字）：空閒從下一次閒下來重新算。
                    let mut tracker = TURN_TRACKER
                        .lock()
                        .unwrap_or_else(|poisoned| poisoned.into_inner());
                    if let Some(entry) = tracker.get_mut(&member.session_id) {
                        entry.idle_since_ms = None;
                    }
                }
            }
        }
    }
    // 已不是成員的會話（改指接替的會話、移出團隊、團隊歸檔）不再記著。
    #[cfg(not(test))]
    {
        TURN_TRACKER
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .retain(|session_id, _| watched.contains(session_id));
        MEMBER_STATUS
            .lock()
            .unwrap()
            .retain(|session_id, _| watched.contains(session_id));
    }
    #[cfg(test)]
    forget_own_state(store, &watched, false);
    // 喚醒前檢查等待佇列：按先來先放順序檢查資源與 10 秒遲滯，可放行時交給 resume_parked_tasks 喚醒並派送。
    let waiting_in_db = waiting_resource_members(store);
    if !waiting_in_db.is_empty() {
        // 若某成員已經在運行（例如使用者手動喚醒或重啟恢復），直接派送其等待中的任務。
        for (team_id, sid, _) in &waiting_in_db {
            if running_runtime(sessions, sid).is_some()
                && !returns.iter().any(|(t, s)| t == team_id && s == sid)
            {
                returns.push((team_id.clone(), sid.clone()));
            }
        }
        match admission::poll_waiting(
            sessions,
            store,
            &waiting_in_db,
            |_, sid| running_runtime(sessions, sid).is_some(),
            now_ms,
        ) {
            admission::PollAction::Launch {
                team_id,
                session_id,
            } => {
                if !returns
                    .iter()
                    .any(|(t, s)| t == &team_id && s == &session_id)
                {
                    returns.push((team_id, session_id));
                }
            }
            admission::PollAction::Waiting(updates) => {
                let conn = store.0.lock().unwrap();
                for (team_id, sid, reason) in updates {
                    if let Ok(changed) = conn.execute(
                        "UPDATE team_tasks SET wait_reason = ?1
                         WHERE team_id = ?2 AND assignee_session_id = ?3
                           AND status = 'pending' AND queue_id IS NULL
                           AND wait_reason IS NOT NULL AND wait_reason != ?1",
                        params![reason, team_id, sid],
                    ) {
                        if changed > 0 {
                            bumped = true;
                        }
                    }
                }
            }
            admission::PollAction::Empty | admission::PollAction::Busy => {}
        }
    } else {
        // 資料庫裡已無等待任務時清空可能殘留的佇列項（不觸發系統資源與設定讀取）。
        admission::clear_stale_queue(store);
    }
    if bumped {
        bump_revision();
    }
    // 該通知統籌的送出（成員的狀態都看過、結論都寫進時間線之後）。
    for team in &teams {
        if notice_step(sessions, store, team, now_ms) == NoticeStep::Wake {
            wake.push(team.id.clone());
        }
    }
    // 最後才跑 git（每秒最多一個團隊）：上面的狀態與休眠不必等它。
    refresh_unmerged(sessions, store, &teams, now_ms);
    (wake, returns)
}

/// 成員閒得夠久、可以休眠：CLI 空著，沒有等你決定的請求、排隊或正在送的訊息、輸入框裡打到一半的字，
/// 而且靜默滿設定的分鐘數。
fn idle_enough(rt: &Runtime, minutes: u32, now_ms: u64, idle_since: Option<u64>) -> bool {
    let cli = rt.cli.lock().unwrap().map(|(s, _)| s);
    let shells = rt.cli_extra.lock().unwrap().detail.shells;
    let tasks = !rt.step.lock().unwrap().tasks.is_empty();
    if cli != Some(CliState::Idle)
        || shells
        || tasks
        || !rt.approvals.lock().unwrap().is_empty()
        || !rt.queue.lock().unwrap().items().is_empty()
        || rt.sending.load(Ordering::Relaxed) > 0
        || rt.typing.load(Ordering::Relaxed)
    {
        return false;
    }
    let last_input = rt.input_at.load(Ordering::Relaxed);
    let last_output = rt
        .activity
        .lock()
        .unwrap()
        .last_output_at
        .unwrap_or(0)
        .max(rt.output_at.load(Ordering::Relaxed));
    should_auto_sleep(minutes, now_ms, idle_since, last_input, last_output)
}

/// 讓閒置的成員休眠：先拿團隊的鎖，拿到之後重新確認團隊還在、休眠沒關掉、成員還指著這個會話（沒被換掉、
/// 沒被移出）、會話還在跑而且還閒著（原本先檢查後拿鎖，可能結束剛開始工作的成員，
/// 連帶把剛排進去的訊息標成失敗）。派發、喚醒正在進行時拿不到 `slow`，等下一秒。傳回有沒有休眠。
fn try_auto_sleep(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    session_id: &str,
    idle_since: Option<u64>,
    now_ms: u64,
) -> bool {
    let locks = team_locks(team_id);
    let _slow = match locks.slow.try_lock() {
        Ok(guard) => guard,
        Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(TryLockError::WouldBlock) => return false,
    };
    let _write = hold(&locks.write);
    let Ok(Some(team)) = load_team(store, team_id) else {
        return false;
    };
    if team.status == "archived" || team.idle_sleep_minutes == 0 {
        return false;
    }
    let Ok(members) = load_members(store, team_id) else {
        return false;
    };
    let Some(member) = members.into_iter().find(|m| m.session_id == session_id) else {
        return false;
    };
    if member.sleeping_at.is_some()
        || leadership::is_leadership_seat(&member.role)
        || member.on_vacation()
    {
        return false;
    }
    let Some(rt) = running_runtime(sessions, session_id) else {
        return false;
    };
    if !idle_enough(&rt, team.idle_sleep_minutes, now_ms, idle_since)
        || watchdog::unfinished(store, team_id, session_id)
    {
        return false;
    }
    if sessions.terminate(session_id).is_err() {
        return false;
    }
    let _ = set_member_sleeping(store, team_id, session_id, Some(now_ms));
    let _ = append_event(
        store,
        team_id,
        "system",
        Some(session_id),
        None,
        json!({
            "text": format!(
                "成员「{}」已空闲 {} 分钟，已自动休眠以释放资源，下次派发任务时自动恢复",
                member.display_name, team.idle_sleep_minutes
            ),
        }),
    );
    clear_turn_tracker(session_id);
    true
}

// ---------------------------------------------------------------------------------------------------------------------
// 協調子命令（`tap-code-server team …`，經 hooks.sock）

/// 同一位統籌在這段時間裡送出相同的 `assign`（同一位成員、標題、要求與 `--worktree`），任務還沒結束時
/// 不再建立新的：CLI 等不到回覆、命令被它的逾時結束而重試時，後端多半已經建好任務。
const ASSIGN_REPEAT_MS: u64 = 10 * 60_000;
/// 路徑放不進命令時的開頭（POSIX）：成員會話帶的環境變數（其他殼層見 `Shell::server_from_env`）。
#[cfg(test)]
const TEAM_COMMAND_ENV: &str = "\"$TAP_CODE_SERVER\" --data-dir \"$TAP_CODE_DATA_DIR\"";

/// 收命令的會話用哪一種殼層跑命令（照它的 CLI，見 `Cli::command_shell`；Unix 一律是 POSIX）。協調命令的提示照它
/// 寫：Windows 上 PowerShell、cmd 與 Git Bash 的引號與變數寫法都不同。
pub(crate) fn shell_of(sessions: &Manager, session: &str) -> Shell {
    if !cfg!(windows) {
        return Shell::Posix;
    }
    sessions
        .agent_of(session)
        .map_or_else(Shell::native, |agent| shell_of_agent(&agent))
}

/// 這個 CLI 用哪一種殼層跑命令（見 `shell_of`）。
pub(crate) fn shell_of_agent(agent: &str) -> Shell {
    if !cfg!(windows) {
        return Shell::Posix;
    }
    crate::agents::defs::Kind::of(agent)
        .cli()
        .map_or_else(Shell::native, |cli| cli.command_shell())
}

/// 協調命令的開頭（照抄就能跑）：後端執行檔與資料目錄的絕對路徑（`Manager::hook_server`），照收命令的殼層寫。
/// 路徑放不進這種殼層時改用成員會話帶的環境變數。
fn command_base(sessions: &Manager, shell: Shell) -> String {
    sessions
        .hook_server()
        .and_then(|server| server.base(shell))
        .unwrap_or_else(|| shell.server_from_env().to_string())
}

/// 命令列裡的一個參數（照殼層跳脫，見 cmdline.rs）；放不進這種殼層時是 `None`，呼叫的一方改用別的寫法（成員改用
/// 會話 ID、例子改用佔位字），不硬塞。
fn shell_word(shell: Shell, text: &str) -> Option<String> {
    shell.word(text)
}

/// 統籌第一次收到團隊的訊息時接在前面的說明：有哪些成員、各用什麼 CLI，協調命令怎麼用，命令可以照抄
/// （開頭見 `command_base`）。照第一則訊息送，不照 CLI 加系統提示：Claude Code、Codex、Antigravity 都收得到，
/// 核心不必分辨是哪一種 CLI。之後恢復、接替的會話接著原本的對話，不再送（`briefed_at`）。
/// `members` 是統籌以外的成員：名稱、CLI 的名稱、是不是在自己的 worktree 裡、角色第一行摘要。`notify` 是團隊開著「成员完成后通知
/// 统筹」（成員的結論會自動送來，見 `notice.rs`）。
/// 統籌第一次收到的團隊說明的開頭。
const LEADER_BRIEFING_HEAD: &str = headers::BRIEFING;

fn leader_briefing(
    team_name: &str,
    members: &[(String, String, bool, String)],
    command: &str,
    shell: Shell,
    notify: bool,
) -> String {
    let mut lines = vec![format!(
        "{LEADER_BRIEFING_HEAD}你是团队「{team_name}」的统筹，负责拆分用户的需求、分派给成员并验收结果。成员："
    )];
    for (name, cli, worktree, prompt) in members {
        let place = if *worktree { "，独立 worktree" } else { "" };
        let mut line = format!("- {name}（{cli}{place}）");
        if !prompt.is_empty() {
            // 清單保留辨識與分派所需的文字；命令路徑長短不影響角色摘要。
            line.push_str(&format!("；角色：{prompt}"));
        }
        lines.push(line);
    }
    let placeholder = || shell_word(shell, "成员名称").unwrap_or_default();
    let example = members
        .first()
        .and_then(|(name, _, _, _)| shell_word(shell, name))
        .unwrap_or_else(placeholder);
    let instructions = |command: &str| {
        [
        "在终端运行：".to_string(),
        "- 用户请求评价时：team review --to <成员> --score <0–100> --comment \"评价\" [--request <请求 ID>]（评价仅供用户查看）。".into(),
        format!("- 查看成员与任务：{command} team status；查实时进度：team progress [--to <成员>] [--task <T>]"),
        format!("- 设置角色说明：{command} team role --to {example} --prompt \"角色说明\"（空字符串清除）"),
        "分派时参考角色说明。没有说明时，按角色名称用 team role 写初稿，用户可在页面上修改。".into(),
        format!("- 验证（仅统筹可执行）：{} team verify <名称> [--rerun] [--wait <分钟>]；优先复用结果。", shell.server_env()),
        "- 需用户决定时，调用原生提问工具（AskUserQuestion、request_user_input 或 ask_question）提供 2–4 个选项（推荐项排首），勿纯文字等待。".into(),
            "- 续派原任务：team assign --task <编号> --prompt '继续执行的具体指示'。".into(),
        format!(
            "- 分派任务：{command} team assign --to {example} --title \"任务标题\" --prompt \"具体要求\""
        ),
        "  独立分支加 --worktree，恢复中途通知加 --notify-progress，更正运行中工作加 --now；相同命令不重复分派；休假中的成员不能分派。"
            .to_string(),
        format!(
            "- 汇报与验收：{command} team report --summary \"结论\" --task T01 --status done（进度 running 留最新一笔不通知统筹，受阻 blocked 可带 --waiting-on user|leader|member|external|resource，取消 cancelled）；成员 done 须填 --commit/--changes/--verification/--notes（工作树须干净，例外加 --allow-dirty）"
        ),
        "- 记录需求与批次：team requirement add/set｜team batch open/set；分派时可带 --requirement <R> --batch <B> --rework-of <T> [--report <路径>]（返工自动附审查报告原文，含返工结论行时自动登记审查结果），或用 team task set 补登归类。".into(),
        "- 阶段与依赖：带需求的新任务须指定 --stage <阶段>（方案、开发、审查、整合验证、交付、其他；审查用 --review-of <T>，返工沿用原阶段），可选 --after <T>、--next \"下一步\"；另可用 team step add/skip、team depend add。".into(),
        "- 流程关卡：提交方案确认用 team gate open --requirement <R> --title \"标题\" --file <路径>（取消自愿确认用 team gate cancel --id <D> [--release]，用户已在对话决定时用 team gate resolve --id <D> --revision <N> --option <o1|o2|o3> [--comment/--member] 补记，查询用 team gate list）；连续退回达上限会自动开启返工关卡。".into(),
        "- 整合与交付：批次进入整合后用 team verify <名称> --batch <B> 验证（只算该批本轮整合，上一轮的结果须再要求一次）；合入后将无改动的成员工作树切为分离 HEAD，并以 git branch -D 删除已合入的来源与整合分支（含前序返工分支）；发布、部署或验收后用 team deliver --requirement <R> [--batch <B>] --kind released|deployed|accepted --ref <版本或提交> 记录交付。".into(),
        "- 记录审查结果：team review-result --task <编号> --report <路径> [--reason \"原因\"]（自动读报告结论行，或传 --must/--should/--optional/--verdict，详见 --help）。".into(),
        if notify {
            format!(
                "结论与改动的文件数会自动发给你（以{}开头）；不再通知中途进度，需要时用 team progress；验收用 team report --task <编号> --status done。",
                headers::NOTICE
            )
        } else {
            "成员每轮结束后，结论自动写入团队时间线，可用 team status 查看。".to_string()
        },
        String::new(),
        notice::USER_LINE.to_string(),
    ]
    };
    let help = instructions(command);
    let size = lines
        .iter()
        .chain(&help)
        .map(|line| line.chars().count() + 1)
        .sum::<usize>()
        - 1;
    // 統籌自己的角色全文也要放進說明；路徑過長時縮短命令前綴，保留完整的成員清單。
    let reserved = ROLE_PROMPT_MAX_CHARS + format!("{}\n\n\n", headers::ROLE).chars().count();
    lines.extend(if size + reserved > crate::queue::TEXT_LIMIT {
        instructions(shell.server_from_env())
    } else {
        help
    });
    lines.join("\n")
}

fn shortened(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        return text.to_string();
    }
    if limit == 0 {
        return String::new();
    }
    format!("{}…", text.chars().take(limit - 1).collect::<String>())
}

/// 摘要只取第一行，避免多行角色說明佔滿統籌的成員清單。
fn role_summary(prompt: Option<&str>) -> String {
    shortened(
        prompt
            .unwrap_or_default()
            .lines()
            .next()
            .unwrap_or_default()
            .trim(),
        80,
    )
}

/// 成員尚未收到首次團隊／角色說明（`briefed_at` 是空的）。
#[cfg(test)]
fn needs_briefing(store: &Store, team_id: &str, session_id: &str) -> bool {
    let conn = store.0.lock().unwrap();
    conn.query_row(
        "SELECT briefed_at IS NULL FROM team_members WHERE team_id = ?1 AND session_id = ?2",
        params![team_id, session_id],
        |row| row.get::<_, bool>(0),
    )
    .unwrap_or(false)
}

fn set_briefed(store: &Store, team_id: &str, session_id: &str, at: Option<u64>) -> Result<()> {
    write_briefed(&store.0.lock().unwrap(), team_id, session_id, at)
}

fn write_briefed(
    conn: &rusqlite::Connection,
    team_id: &str,
    session_id: &str,
    at: Option<u64>,
) -> Result<()> {
    conn.execute(
        "UPDATE team_members SET briefed_at = ?1, role_prompt_sent_version = CASE WHEN ?1 IS NULL THEN 0 ELSE role_prompt_version END, rules_sent_version = CASE WHEN ?1 IS NULL THEN 0 ELSE (SELECT rules_version FROM teams WHERE id = ?2) END WHERE team_id = ?2 AND session_id = ?3",
        params![at.map(|v| v as i64), team_id, session_id],
    )?;
    Ok(())
}

/// 首次或更新時附送的團隊／規則／角色說明及其段落種類（供訊息來源標記與前言分界用）。
#[derive(Clone, Debug)]
pub(super) struct Briefing {
    pub(super) text: String,
    pub(super) kinds: Vec<crate::message_origin::PrefaceKind>,
    pub(super) sections: Vec<crate::message_origin::StoredSection>,
}

impl Briefing {
    #[cfg(test)]
    pub(super) fn single(
        text: impl Into<String>,
        kind: crate::message_origin::PrefaceKind,
    ) -> Self {
        let text = text.into();
        let trimmed = text
            .strip_suffix(notice::USER_LINE)
            .or_else(|| text.strip_suffix("以下是本次的消息："))
            .unwrap_or(&text)
            .trim_end()
            .to_string();
        let sections = (!trimmed.is_empty())
            .then(|| {
                vec![crate::message_origin::StoredSection {
                    kind: kind.to_standalone_kind(),
                    text: trimmed,
                }]
            })
            .unwrap_or_default();
        Self {
            text,
            kinds: vec![kind],
            sections,
        }
    }

    pub(super) fn primary_kind(&self) -> crate::message_origin::TapCodeKind {
        self.kinds
            .first()
            .copied()
            .map(crate::message_origin::PrefaceKind::to_standalone_kind)
            .unwrap_or(crate::message_origin::TapCodeKind::Briefing)
    }

    pub(super) fn without_user_line(&self) -> Self {
        Self {
            text: format!(
                "{}\n",
                self.text
                    .strip_suffix(notice::USER_LINE)
                    .unwrap_or(&self.text)
                    .trim_end()
            ),
            kinds: self.kinds.clone(),
            sections: self.sections.clone(),
        }
    }
}

/// 首次附送團隊／角色說明，之後只在角色修改後附送一次。拿著團隊的 slow 呼叫。
#[cfg(test)]
fn briefing_for(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    members: &[TeamMemberRecord],
    member: &TeamMemberRecord,
) -> Option<String> {
    briefing_for_meta(sessions, store, team, members, member).map(|b| b.text)
}

pub(super) fn briefing_for_meta(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    members: &[TeamMemberRecord],
    member: &TeamMemberRecord,
) -> Option<Briefing> {
    use crate::message_origin::PrefaceKind;
    let effective = leadership::load(store, &team.id)
        .ok()?
        .is_effective(&member.session_id);
    let (first, updated, rules_updated) = {
        let conn = store.0.lock().unwrap();
        conn.query_row(
            "SELECT m.briefed_at IS NULL, m.role_prompt_version != m.role_prompt_sent_version, m.rules_sent_version != t.rules_version FROM team_members m JOIN teams t ON t.id = m.team_id WHERE m.team_id = ?1 AND m.session_id = ?2",
            params![team.id, member.session_id],
            |row| Ok((row.get::<_, bool>(0)?, row.get::<_, bool>(1)?, row.get::<_, bool>(2)?)),
        ).ok()?
    };
    if !first && !updated && !rules_updated {
        return None;
    }
    // 團隊規則：只有使用者存過規則的團隊才附（舊團隊的說明與規則上線前相同）；第一次或規則改過之後附。
    let stored_rules = rules::load(store, &team.id).ok()?;
    let rules_text = if stored_rules.explicit && (first || rules_updated) {
        let branch = rules_default_branch(store, team, &stored_rules.rules);
        if effective {
            rules::leader_block(&stored_rules.rules, branch.as_deref(), !first)
        } else {
            rules::briefing_block(&stored_rules.rules, branch.as_deref(), !first)
        }
    } else {
        None
    };
    let role = if (first && member.role_prompt.is_none()) || (!first && !updated) {
        None
    } else {
        Some(format!(
            "{}\n{}\n\n",
            if first {
                headers::ROLE
            } else {
                headers::ROLE_UPDATED
            },
            member.role_prompt.as_deref().unwrap_or("角色说明已清除。")
        ))
    };
    let mut kinds = Vec::new();
    let mut sections = Vec::new();
    if effective && first {
        kinds.push(PrefaceKind::Briefing);
        if rules_text.is_some() {
            kinds.push(PrefaceKind::Rules);
        }
        if role.is_some() {
            kinds.push(PrefaceKind::Role);
        }
        let added = sessions.added_agents();
        let others = members
            .iter()
            .filter(|m| {
                m.session_id != member.session_id
                    && m.role != "acting_leader"
                    && (member.role != "acting_leader" || m.role != "leader")
            })
            .map(|m| {
                (
                    m.display_name.clone(),
                    crate::agents::defs::name_of(&m.agent, &added),
                    m.use_worktree && team.auto_worktree,
                    role_summary(m.role_prompt.as_deref()),
                )
            })
            .collect::<Vec<_>>();
        let shell = shell_of_agent(&member.agent);
        let mut text = leader_briefing(
            &team.name,
            &others,
            &command_base(sessions, shell),
            shell,
            team.notify_leader,
        );
        let briefing_only = text
            .strip_suffix(notice::USER_LINE)
            .unwrap_or(&text)
            .trim_end()
            .to_string();
        sections.push(crate::message_origin::StoredSection {
            kind: crate::message_origin::TapCodeKind::Briefing,
            text: briefing_only,
        });
        if let Some(rules_block) = rules_text.as_deref() {
            let trimmed = rules_block.trim_end();
            if !trimmed.is_empty() {
                sections.push(crate::message_origin::StoredSection {
                    kind: crate::message_origin::TapCodeKind::Rules,
                    text: trimmed.to_string(),
                });
            }
        }
        if let Some(role_block) = role.as_deref() {
            let trimmed = role_block.trim_end();
            if !trimmed.is_empty() {
                sections.push(crate::message_origin::StoredSection {
                    kind: crate::message_origin::TapCodeKind::Role,
                    text: trimmed.to_string(),
                });
            }
        }
        if rules_text.is_some() || role.is_some() {
            // 保留通知模組辨識的結尾，規則摘要與角色全文仍屬於第一次的團隊說明。
            text = format!(
                "{}{}{}{}",
                text.strip_suffix(notice::USER_LINE).unwrap_or(&text),
                rules_text.unwrap_or_default(),
                role.unwrap_or_default(),
                notice::USER_LINE
            );
        }
        Some(Briefing {
            text,
            kinds,
            sections,
        })
    } else {
        if let Some(rules_block) = rules_text.as_deref() {
            let kind = if first {
                PrefaceKind::Rules
            } else {
                PrefaceKind::RulesUpdate
            };
            kinds.push(kind);
            let trimmed = rules_block.trim_end();
            if !trimmed.is_empty() {
                sections.push(crate::message_origin::StoredSection {
                    kind: kind.to_standalone_kind(),
                    text: trimmed.to_string(),
                });
            }
        }
        if let Some(role_block) = role.as_deref() {
            let kind = if first {
                PrefaceKind::Role
            } else {
                PrefaceKind::RoleUpdate
            };
            kinds.push(kind);
            let trimmed = role_block.trim_end();
            if !trimmed.is_empty() {
                sections.push(crate::message_origin::StoredSection {
                    kind: kind.to_standalone_kind(),
                    text: trimmed.to_string(),
                });
            }
        }
        let body = format!(
            "{}{}",
            rules_text.unwrap_or_default(),
            role.unwrap_or_default()
        );
        (!body.is_empty()).then(|| Briefing {
            text: format!(
                "{body}{}",
                if effective {
                    notice::USER_LINE
                } else {
                    "以下是本次的消息："
                }
            ),
            kinds,
            sections,
        })
    }
}

/// 使用者訊息只帶團隊或角色說明。暫存的進展留給這輪結束後的自動通知。
#[cfg(test)]
fn deliver_team_user_message_guarded(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    briefing: Option<&str>,
    text: &str,
    leader_auth: Option<LeaderInputAuth<'_>>,
) -> Result<bool> {
    let duty = leadership::load(store, &team.id)?;
    let route = duty
        .route(&team.id)
        .filter(|route| route.session_id == member.session_id);
    let briefing =
        briefing.map(|text| Briefing::single(text, crate::message_origin::PrefaceKind::Briefing));
    deliver_team_user_message_routed(
        sessions,
        store,
        team,
        member,
        briefing.as_ref(),
        text,
        leader_auth,
        route.as_ref(),
    )
}

fn deliver_team_user_message_routed(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    briefing: Option<&Briefing>,
    text: &str,
    leader_auth: Option<LeaderInputAuth<'_>>,
    route: Option<&leadership::Route>,
) -> Result<bool> {
    let is_leader = route.is_some();
    // 第一次啟動帶著團隊說明：說明裡已是新的成員名單，待送的改名通知不重複送。
    if is_leader && briefing.is_some_and(|b| b.text.starts_with(LEADER_BRIEFING_HEAD)) {
        notice::drop_renames(&team.id);
    }
    let roles = route
        .is_some_and(|route| !route.personal || route.term.is_none())
        .then(|| {
            let shell = shell_of_agent(&member.agent);
            notice::role_updates_for_message(team, &command_base(sessions, shell), shell)
        })
        .flatten();
    let preface = roles.as_ref().map(|roles| {
        let (combined, offset) =
            notice::role_update_preface(briefing.map(|b| b.text.as_str()), roles);
        let mut kinds = briefing.map(|b| b.kinds.clone()).unwrap_or_default();
        kinds.push(crate::message_origin::PrefaceKind::Notice);
        let mut sections = briefing.map(|b| b.sections.clone()).unwrap_or_default();
        let trimmed = roles.text.trim_end();
        if !trimmed.is_empty() {
            sections.push(crate::message_origin::StoredSection {
                kind: crate::message_origin::TapCodeKind::Notice,
                text: trimmed.to_string(),
            });
        }
        (
            Briefing {
                text: combined,
                kinds,
                sections,
            },
            offset,
        )
    });
    let metadata = preface
        .as_ref()
        .zip(roles.as_ref())
        .map(|((_, offset), roles)| (Some(*offset), notice::notice_payload(&roles.shown, true)));
    let queued = deliver_briefed_with_notice_guarded_meta(
        sessions,
        store,
        &team.id,
        preface.as_ref().map(|(b, _)| b).or(briefing),
        &member.session_id,
        text,
        metadata,
        crate::queue::QueueOrigin::User,
        crate::message_origin::QueuedOrigin::user(),
        leader_auth,
        route,
    )?;
    if let Some(roles) = roles {
        roles.enqueued(&team.id);
    }
    if is_leader {
        notice::leader_user_message_queued(&team.id);
    }
    Ok(queued)
}

/// 把一段話排進成員的佇列（見 `deliver_to_session`）；有團隊說明（`briefing_for`）時接在前面，接起來超過一則的
/// 上限（8000 字）時說明先送、這段話排在後面，送出後記下已送。拿著團隊的 `write` 呼叫。
#[cfg(test)]
fn deliver_briefed(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    briefing: Option<&str>,
    session_id: &str,
    text: &str,
) -> Result<bool> {
    deliver_briefed_with_notice(sessions, store, team_id, briefing, session_id, text, None)
}

/// 附加內容一則放不下、拆成幾則時，第二則起的開頭（由 `headers::CONTINUED` 統一維護）。
pub(crate) const CONTINUED_HEAD: &str = headers::CONTINUED;

/// 每一則放得下多少附加內容（扣掉續段的開頭）。
fn chunk_chars() -> usize {
    crate::queue::TEXT_LIMIT - CONTINUED_HEAD.chars().count()
}

/// 把放不下一則的附加內容切開：第一則照原文，第二則起接上 [`CONTINUED_HEAD`]。
#[cfg(test)]
pub(crate) fn split_preface(text: &str) -> Vec<String> {
    let chars: Vec<_> = text.chars().collect();
    chars
        .chunks(chunk_chars())
        .enumerate()
        .map(|(index, chunk)| {
            let chunk: String = chunk.iter().collect();
            if index == 0 {
                chunk
            } else {
                format!("{CONTINUED_HEAD}{chunk}")
            }
        })
        .collect()
}

/// 與 [`split_preface`] 產出完全相同的分段文字，並同步將 [`Briefing::sections`] 投影到每一段的
/// `QueuedOrigin`（首段依實際落入該段的子段落列出；續段以 `continued` 標示續接部分，若其後包含完整新段落則接續列出）。
pub(super) fn split_preface_with_origins(
    text: &str,
    briefing: &Briefing,
) -> (Vec<String>, Vec<crate::message_origin::QueuedOrigin>) {
    use crate::message_origin::{QueuedOrigin, StoredSection, StoredSections, TapCodeKind};

    let limit = chunk_chars();
    let mut chunk_ranges = Vec::new();
    let mut c_start = 0usize;
    let mut count = 0usize;
    for (byte_idx, _) in text.char_indices() {
        if count == limit {
            chunk_ranges.push((c_start, byte_idx));
            c_start = byte_idx;
            count = 0;
        }
        count += 1;
    }
    if c_start < text.len() {
        chunk_ranges.push((c_start, text.len()));
    }

    let mut located = Vec::with_capacity(briefing.sections.len());
    let mut search_from = 0usize;
    let mut all_located = !briefing.sections.is_empty();
    for sec in &briefing.sections {
        if sec.text.is_empty() {
            continue;
        }
        if let Some(rel) = text[search_from..].find(&sec.text) {
            let start = search_from + rel;
            let end = start + sec.text.len();
            located.push((start, end, sec.kind));
            search_from = end;
        } else {
            all_located = false;
            break;
        }
    }

    let mut parts = Vec::with_capacity(chunk_ranges.len());
    let mut origins = Vec::with_capacity(chunk_ranges.len());
    for (index, (start, end)) in chunk_ranges.into_iter().enumerate() {
        let raw_chunk = &text[start..end];
        let chunk_text = if index == 0 {
            raw_chunk.to_string()
        } else {
            format!("{CONTINUED_HEAD}{raw_chunk}")
        };
        let base_kind = if index == 0 {
            briefing.primary_kind()
        } else {
            TapCodeKind::Continued
        };
        let mut origin = QueuedOrigin::tapcode(base_kind);
        if all_located {
            let mut chunk_sections = Vec::new();
            if index == 0 {
                for &(s_start, s_end, kind) in &located {
                    let ov_start = s_start.max(start);
                    let ov_end = s_end.min(end);
                    if ov_start < ov_end {
                        let slice = text[ov_start..ov_end].trim();
                        if !slice.is_empty() {
                            chunk_sections.push(StoredSection {
                                kind,
                                text: slice.to_string(),
                            });
                        }
                    }
                }
            } else if let Some(&(_, s_end, _)) = located
                .iter()
                .find(|&&(s_start, s_end, _)| s_start < start && s_end > start)
            {
                let cont_end = s_end.min(end);
                let cont_text = format!("{CONTINUED_HEAD}{}", &text[start..cont_end])
                    .trim_end()
                    .to_string();
                if !cont_text.is_empty() {
                    chunk_sections.push(StoredSection {
                        kind: TapCodeKind::Continued,
                        text: cont_text,
                    });
                }
                for &(s_start, s_end, kind) in &located {
                    if s_start >= cont_end && s_start < end {
                        let slice = text[s_start..s_end.min(end)].trim();
                        if !slice.is_empty() {
                            chunk_sections.push(StoredSection {
                                kind,
                                text: slice.to_string(),
                            });
                        }
                    }
                }
            } else {
                let starting: Vec<_> = located
                    .iter()
                    .copied()
                    .filter(|&(s_start, _, _)| s_start >= start && s_start < end)
                    .collect();
                if starting.is_empty() {
                    let trimmed = chunk_text.trim();
                    if !trimmed.is_empty() {
                        chunk_sections.push(StoredSection {
                            kind: TapCodeKind::Continued,
                            text: trimmed.to_string(),
                        });
                    }
                } else {
                    chunk_sections.push(StoredSection {
                        kind: TapCodeKind::Continued,
                        text: CONTINUED_HEAD.to_string(),
                    });
                    for (s_start, s_end, kind) in starting {
                        let slice = text[s_start..s_end.min(end)].trim();
                        if !slice.is_empty() {
                            chunk_sections.push(StoredSection {
                                kind,
                                text: slice.to_string(),
                            });
                        }
                    }
                }
            }
            if !chunk_sections.is_empty() {
                origin = origin.with_sections(StoredSections::Parts(chunk_sections));
            }
        }
        parts.push(chunk_text);
        origins.push(origin);
    }
    (parts, origins)
}

/// 在 `max_chars` 字元內尋找切分點：優先在換行後切開（至少佔上限一半以避免過度切碎），否則硬切。
fn take_chunk_boundary(text: &str, max_chars: usize) -> usize {
    let mut chars_seen = 0usize;
    let mut hard_end = text.len();
    let mut last_newline: Option<(usize, usize)> = None;
    for (idx, ch) in text.char_indices() {
        if chars_seen == max_chars {
            hard_end = idx;
            break;
        }
        chars_seen += 1;
        if ch == '\n' {
            last_newline = Some((idx + ch.len_utf8(), chars_seen));
        }
    }
    if hard_end == text.len() {
        return text.len();
    }
    if let Some((nl_end, nl_chars)) = last_newline {
        if nl_chars * 2 >= max_chars {
            return nl_end;
        }
    }
    hard_end
}

/// 把超過單則上限的派工正文切為多段：第一段維持原開頭，第二段起加上 `CONTINUED_HEAD + "\n"`，
/// 確保每段不超過 `TEXT_LIMIT` 且不丟失或改動原文字元。
fn split_body_chunks(text: &str) -> Vec<String> {
    if text.chars().count() <= crate::queue::TEXT_LIMIT {
        return vec![text.to_string()];
    }
    let cont_prefix = format!("{CONTINUED_HEAD}\n");
    let cont_limit = crate::queue::TEXT_LIMIT - cont_prefix.chars().count();
    let mut chunks = Vec::new();
    let mut rest = text;
    let mut first = true;
    while !rest.is_empty() {
        let limit = if first {
            crate::queue::TEXT_LIMIT
        } else {
            cont_limit
        };
        let split_byte = take_chunk_boundary(rest, limit);
        let (head, tail) = rest.split_at(split_byte);
        if first {
            chunks.push(head.to_string());
            first = false;
        } else {
            chunks.push(format!("{cont_prefix}{head}"));
        }
        rest = tail;
    }
    chunks
}

/// 一則放不下角色、團隊說明或長正文時拆開；最後一項永遠是本次本文（或本文最後一段），並同步產出每段的結構化來源標記。
pub(super) fn briefed_parts_with_origin(
    briefing: Option<&Briefing>,
    text: &str,
    body_origin: crate::message_origin::QueuedOrigin,
) -> (Vec<String>, Vec<crate::message_origin::QueuedOrigin>) {
    let Some(briefing) = briefing else {
        let body_parts = split_body_chunks(text);
        let origins = vec![body_origin; body_parts.len()];
        return (body_parts, origins);
    };
    let joined = format!("{}\n{text}", briefing.text);
    if joined.chars().count() <= crate::queue::TEXT_LIMIT {
        let origin = body_origin.with_preface_and_sections(
            briefing.kinds.clone(),
            briefing.text.clone(),
            text.to_string(),
            briefing.sections.clone(),
        );
        return (vec![joined], vec![origin]);
    }
    let (mut parts, mut origins) = split_preface_with_origins(&briefing.text, briefing);
    let body_parts = split_body_chunks(text);
    parts.reserve(body_parts.len());
    origins.reserve(body_parts.len());
    for chunk in body_parts {
        parts.push(chunk);
        origins.push(body_origin.clone());
    }
    (parts, origins)
}

/// 一則放不下角色或團隊說明時拆開；最後一項永遠是本次本文，供任務登記送達用。
#[cfg(test)]
fn briefed_parts(briefing: Option<&str>, text: &str) -> Vec<String> {
    let Some(briefing) = briefing else {
        return vec![text.to_string()];
    };
    let joined = format!("{briefing}\n{text}");
    if joined.chars().count() <= crate::queue::TEXT_LIMIT {
        return vec![joined];
    }
    let mut parts = split_preface(briefing);
    parts.push(text.to_string());
    parts
}

/// 獨立通知附在本文；隨使用者訊息送出的角色更新附在含角色通知開頭的項目。
#[cfg(test)]
fn deliver_briefed_with_notice(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    briefing: Option<&str>,
    session_id: &str,
    text: &str,
    notice: Option<(Option<usize>, Value)>,
) -> Result<bool> {
    let briefing =
        briefing.map(|text| Briefing::single(text, crate::message_origin::PrefaceKind::Briefing));
    deliver_briefed_with_notice_guarded_meta(
        sessions,
        store,
        team_id,
        briefing.as_ref(),
        session_id,
        text,
        notice,
        crate::queue::QueueOrigin::Team {
            kind: crate::queue::TeamKind::Notice,
        },
        crate::message_origin::QueuedOrigin::tapcode(crate::message_origin::TapCodeKind::Notice),
        None,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn deliver_briefed_with_notice_guarded_meta(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    briefing: Option<&Briefing>,
    session_id: &str,
    text: &str,
    notice: Option<(Option<usize>, Value)>,
    origin: crate::queue::QueueOrigin,
    body_origin: crate::message_origin::QueuedOrigin,
    leader_auth: Option<LeaderInputAuth<'_>>,
    route: Option<&leadership::Route>,
) -> Result<bool> {
    let (parts, origins) = briefed_parts_with_origin(briefing, text, body_origin);
    let attach = notice.map(|(offset, payload)| {
        (
            offset
                .map(|offset| (offset / chunk_chars()).min(parts.len() - 1))
                .unwrap_or(parts.len() - 1),
            crate::queue::TeamNoticeDelivery {
                team_id: team_id.to_string(),
                payload,
            },
        )
    });
    let queued = deliver_parts_guarded_with_origins(
        sessions,
        session_id,
        &parts,
        origin,
        attach,
        Some(&origins),
        leader_auth,
        route,
    )?;
    set_briefed(store, team_id, session_id, Some(now()))?;
    Ok(queued)
}

/// 從 `pid` 往上找它屬於哪個會話：自己或祖先是某個會話的 CLI，或跟 CLI 在同一個終端工作階段（CLI 是工作
/// 階段的領頭；在背景開、父程序已經結束的程式也還在同一個工作階段）。`owners` 是 CLI 的 PID → 會話，
/// `lookup` 傳回程序的父程序與工作階段。Windows 不這樣找（見 Windows 的 `caller_session`）。
#[cfg_attr(windows, allow(dead_code))]
fn owner_of(
    pid: u32,
    owners: &HashMap<u32, String>,
    lookup: impl Fn(u32) -> Option<(u32, u32)>,
) -> Option<String> {
    let mut current = pid;
    for _ in 0..64 {
        if let Some(owner) = owners.get(&current) {
            return Some(owner.clone());
        }
        let (parent, session) = lookup(current)?;
        if let Some(owner) = owners.get(&session) {
            return Some(owner.clone());
        }
        if parent <= 1 || parent == current {
            return None;
        }
        current = parent;
    }
    None
}

/// 執行協調命令的是哪個會話：照連線另一端的 PID（核心給的，呼叫的一方無法偽造；請求裡寫的會話與環境變數
/// 都可以照抄別人的），往上找到執行中會話的 CLI（見 `owner_of`）。「终端」分頁開的附屬終端算它的主會話。
#[cfg(not(windows))]
fn caller_session(sessions: &Manager, pid: u32) -> Option<String> {
    let owners: HashMap<u32, String> = sessions
        .live_runtimes()
        .into_iter()
        .filter_map(|runtime| {
            let pid = runtime.pid?;
            let info = runtime.info.lock().unwrap();
            (info.status == "running")
                .then(|| (pid, info.parent.clone().unwrap_or_else(|| info.id.clone())))
        })
        .collect();
    owner_of(pid, &owners, |pid| {
        crate::system::process(pid).map(|proc| (proc.ppid, proc.sid))
    })
}

/// Windows：讀不到別的程序的父程序，照它在哪個會話的 Job 裡認（CLI 與它開的程式都在那個 Job 裡，見 system/job.rs）；
/// 那個會話要在執行中，附屬終端一樣算它的主會話。
#[cfg(windows)]
fn caller_session(sessions: &Manager, pid: u32) -> Option<String> {
    let session = crate::system::job::session_of(pid)?;
    sessions.live_runtimes().into_iter().find_map(|runtime| {
        let info = runtime.info.lock().unwrap();
        (info.id == session && info.status == "running")
            .then(|| info.parent.clone().unwrap_or_else(|| info.id.clone()))
    })
}

/// 呼叫的會話在哪個進行中的團隊、是哪一位成員。有指定團隊（`--team`、`TAP_CODE_TEAM_ID`）時要是那個團隊的
/// 成員；沒指定時照它所在的團隊（只在一個團隊裡時）。
fn resolve_caller(
    store: &Store,
    session_id: &str,
    wanted: Option<&str>,
) -> Result<(TeamRecord, TeamMemberRecord)> {
    let mut found = Vec::new();
    for team_id in teams_of_session(store, session_id) {
        let Some(team) = load_team(store, &team_id)?.filter(|team| team.status != "archived")
        else {
            continue;
        };
        if let Some(member) = load_members(store, &team_id)?
            .into_iter()
            .find(|member| member.session_id == session_id)
        {
            found.push((team, member));
        }
    }
    if found.is_empty() {
        bail!("当前会话不是任何进行中团队的成员，无法使用团队命令");
    }
    match wanted {
        Some(id) => found
            .into_iter()
            .find(|(team, _)| team.id == id)
            .context("当前会话不是该团队的成员，只能查看和协调自己所在的团队"),
        None if found.len() == 1 => Ok(found.remove(0)),
        None => bail!("当前会话属于多个团队，请用 --team 指定团队 ID"),
    }
}

/// 成員只能回報分給自己的任務；統籌負責驗收，團隊裡的任務都能回報（原本誰都能把
/// 別人的任務標成完成）。
fn may_report(member: &TeamMemberRecord, task: &TeamTask, effective: bool) -> Result<()> {
    if effective || task.assignee_session_id.as_deref() == Some(&member.session_id) {
        Ok(())
    } else {
        bail!("任务 {} 不是分派给你的，只能汇报自己的任务", task.code)
    }
}

/// 一次 `assign` 的指紋：同一位成員、標題、要求與 `--worktree` 相同時一樣（見 `repeated_assign`）。
fn assign_key(member: &str, title: &str, prompt: Option<&str>, worktree: bool) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    for part in [member, title, prompt.unwrap_or_default()] {
        hasher.update(part.as_bytes());
        hasher.update([0u8]);
    }
    hasher.update([u8::from(worktree)]);
    hasher
        .finalize()
        .iter()
        .take(16)
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// 不久前（`ASSIGN_REPEAT_MS`）同一個指紋派出、還沒結束的任務：重試的 `assign` 傳回它，不再建立新的。
fn repeated_assign(
    store: &Store,
    team_id: &str,
    key: &str,
    now_ms: u64,
) -> Result<Option<TeamTask>> {
    let task_id: Option<String> = {
        let conn = store.0.lock().unwrap();
        conn.query_row(
            "SELECT task_id FROM team_events
             WHERE team_id = ?1 AND kind = 'dispatch' AND created_at >= ?2
               AND json_extract(payload_json, '$.requestKey') = ?3
             ORDER BY seq DESC LIMIT 1",
            params![team_id, now_ms.saturating_sub(ASSIGN_REPEAT_MS) as i64, key],
            |row| row.get(0),
        )
        .optional()?
        .flatten()
    };
    let Some(task_id) = task_id else {
        return Ok(None);
    };
    Ok(load_tasks(store, team_id)?.into_iter().find(|task| {
        task.id == task_id
            && matches!(
                task.status.as_str(),
                "pending" | "running" | "waiting_approval"
            )
    }))
}

/// `assign --worktree`：成員要在自己的 worktree 裡做，跟建立團隊時成員勾選的「worktree」（`use_worktree`）同一個
/// 意思：團隊開著 worktree、專案能建 worktree 時才生效。成員還沒啟動時記下來、啟動時建 worktree；已經在自己
/// 的 worktree 裡的沿用；已經在專案目錄裡啟動過的無法改用（換目錄要開新的對話），回錯。拿著團隊的 `slow` 呼叫。
fn prepare_worktree(
    state: &AppState,
    team: &TeamRecord,
    member: &mut TeamMemberRecord,
) -> Result<()> {
    let project = find_project(&state.store, &team.project_id)?;
    if !team.auto_worktree || !project_supports_worktree(std::path::Path::new(&project.path)) {
        bail!("团队未启用 worktree，或项目不是已有提交的 Git 仓库，无法使用 --worktree；去掉 --worktree 后成员在项目目录中工作");
    }
    if !is_pending_session(&member.session_id) {
        let current = latest_replacement(&state.store, &member.session_id)
            .or_else(|| state.store.session(&member.session_id).ok());
        if current.is_some_and(|info| info.worktree.is_some()) {
            return Ok(());
        }
        bail!(
            "成员「{}」已在项目目录中启动，无法改用 worktree；可去掉 --worktree，或分派给尚未启动的成员",
            member.display_name
        );
    }
    if !member.use_worktree {
        let locks = team_locks(&team.id);
        let _write = hold(&locks.write);
        let conn = state.store.0.lock().unwrap();
        conn.execute(
            "UPDATE team_members SET use_worktree = 1 WHERE team_id = ?1 AND session_id = ?2",
            params![team.id, member.session_id],
        )?;
        member.use_worktree = true;
    }
    Ok(())
}

/// 送給成員的任務文字（HTTP 的分派與協調命令一致）。
fn task_text(code: &str, title: &str, prompt: Option<&str>) -> String {
    match prompt {
        Some(body) => format!("[团队任务 {code}] {title}\n\n{body}"),
        None => format!("[团队任务 {code}] {title}"),
    }
}

/// 舊任務未保存要求時保留原訊息；新任務沿用首次派發格式，避免接手者只能看到標題。
fn resumed_task_text(task: &TeamTask, reassign: bool, extra: &str) -> String {
    let action = if reassign { "转派" } else { "重试" };
    let request = if reassign {
        "请接手并完成"
    } else {
        "请重新推进"
    };
    let first = format!("[{action}任务 {}] {request}「{}」。", task.code, task.title);
    match task.prompt.as_deref().filter(|text| !text.is_empty()) {
        Some(prompt) => format!(
            "{first}\n{}{extra}",
            task_text(&task.code, &task.title, Some(prompt))
        ),
        None => format!("{first}{extra}"),
    }
}

/// 成員此刻的狀態（`team status` 寫給統籌看）。
fn member_state_text(live_state: &str) -> &str {
    match live_state {
        "standby" => "待启动",
        "running" => "工作中",
        "idle" => "空闲",
        "quota_exhausted" => "额度已用完",
        "waiting_approval" => "等待用户批准",
        "blocked" => "任务已暂停",
        "done" => "任务已完成",
        "sleeping" => "休眠中",
        "vacation" => "休假中",
        "ended" => "已结束",
        other => other,
    }
}

fn task_status_text(status: &str) -> &str {
    match status {
        "pending" => "待开始",
        "running" => "进行中",
        "waiting_approval" => "等待用户批准",
        "blocked" => "已暂停",
        "cancelled" => "已取消",
        "done" => "已完成",
        other => other,
    }
}

/// 單輪摘要卡寫的檔案數（`filesChanged`、`filesScope`，見 `turn_files`）。
fn files_text(count: u64, scope: Option<&str>) -> String {
    match scope {
        Some("branch") => format!("分支共改动 {count} 个文件"),
        _ => format!("本轮改动 {count} 个文件"),
    }
}

/// 每個任務最新的結論（成員單輪結束的摘要、回報、恢復）：任務 ID → 事件內容。
fn latest_results(store: &Store, team_id: &str) -> Result<HashMap<String, Value>> {
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare(
        "SELECT task_id, payload_json FROM team_events
         WHERE team_id = ?1 AND task_id IS NOT NULL
           AND kind IN ('member_update', 'task_done', 'task_blocked', 'recovery')
         ORDER BY seq ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows
        .into_iter()
        .filter_map(|(task, raw)| Some((task, serde_json::from_str(&raw).ok()?)))
        .collect())
}

/// `team status` 給統籌看的文字：比整份 JSON 短，不佔太多上下文。`me` 是執行命令的會話，`cli_name` 照 CLI 的
/// ID 給名稱。
#[cfg(test)]
fn status_text(
    summary: &TeamSummary,
    tasks: &[TeamTask],
    results: &HashMap<String, Value>,
    me: &str,
    cli_name: impl Fn(&str) -> String,
) -> String {
    status_text_with_planning(
        summary,
        &summary.requirements,
        &summary.batches,
        tasks,
        results,
        me,
        cli_name,
    )
}

#[cfg(test)]
fn status_text_with_planning(
    summary: &TeamSummary,
    requirements: &[dashboard::TeamRequirement],
    batches: &[dashboard::TeamBatch],
    tasks: &[TeamTask],
    results: &HashMap<String, Value>,
    me: &str,
    cli_name: impl Fn(&str) -> String,
) -> String {
    status_text_with_planning_and_progress(
        summary,
        requirements,
        batches,
        tasks,
        results,
        &HashMap::new(),
        me,
        cli_name,
    )
}

#[allow(clippy::too_many_arguments)]
fn status_text_with_planning_and_progress(
    summary: &TeamSummary,
    requirements: &[dashboard::TeamRequirement],
    batches: &[dashboard::TeamBatch],
    tasks: &[TeamTask],
    results: &HashMap<String, Value>,
    progress: &HashMap<String, heartbeat::LatestProgress>,
    me: &str,
    cli_name: impl Fn(&str) -> String,
) -> String {
    let is_leader = summary
        .members
        .iter()
        .any(|member| member.session_id == me && member.is_effective_leader);
    let done = tasks.iter().filter(|task| task.status == "done").count();
    let mut lines = vec![
        format!(
            "团队「{}」：{} 名成员，{done}/{} 项任务已完成",
            summary.name,
            summary
                .members
                .iter()
                .filter(|m| m.leadership_seat != Some("deputy") && !m.leadership_seat_archived)
                .count(),
            summary.stats.total_tasks
        ),
        "成员：".to_string(),
    ];
    for member in &summary.members {
        let mut tags = vec![cli_name(&member.agent)];
        if member.leadership_seat_archived {
            tags.push("临时统筹（已封存）".into());
        } else if member.leadership_seat == Some("deputy") {
            tags.push(
                if member.is_effective_leader {
                    "临时统筹（当值）"
                } else {
                    "临时统筹"
                }
                .into(),
            );
        } else if member.is_effective_leader {
            tags.push("统筹".into());
        } else if member.leadership_seat == Some("primary") {
            tags.push(
                if summary.leadership.primary_on_leave() {
                    "原统筹（休假）"
                } else {
                    "原统筹"
                }
                .into(),
            );
        }
        if member.session_id == me {
            tags.push("你".to_string());
        }
        let mut state = match &member.vacation {
            Some(vacation) if member.live_state == "vacation" => {
                vacation_status_text(vacation.until)
            }
            Some(vacation) => format!(
                "{}，{}",
                member_state_text(&member.live_state),
                vacation_status_text(vacation.until)
            ),
            None => member_state_text(&member.live_state).to_string(),
        };
        if member.vacation.is_some() {
            let paused: Vec<&TeamTask> = tasks
                .iter()
                .filter(|task| {
                    task.assignee_session_id.as_deref() == Some(member.session_id.as_str())
                        && task.status == "pending"
                })
                .collect();
            if !paused.is_empty() {
                let list = paused
                    .iter()
                    .map(|task| format!("{}「{}」", task.code, task.title))
                    .collect::<Vec<_>>()
                    .join("、");
                state.push_str(&format!("，已搁置任务：{list}"));
            }
        }
        if let Some(quota) = &member.quota {
            if member.live_state != "quota_exhausted" {
                state.push_str("，额度已用完");
            }
            state.push_str(&quota::reset_text(quota.resets_at));
        }
        if let Some(branch) = &member.branch {
            state.push_str(&format!("，分支 {branch}"));
        }
        if member.pending_approvals > 0 {
            state.push_str(&format!("，{} 项待批准", member.pending_approvals));
        }
        if member.queue_length > 0 {
            state.push_str(&format!("，{} 条消息排队中", member.queue_length));
        }
        let role = role_summary(member.role_prompt.as_deref());
        if !role.is_empty() {
            state.push_str(&format!("；角色：{role}"));
        }
        if is_leader
            && member.leadership_seat.is_none()
            && !member.leadership_seat_archived
            && !member.is_effective_leader
        {
            if let Some(review) = &member.reviews.latest_review {
                state.push_str(&format!("；最近评价：{} 分", review.score));
            }
        }
        lines.push(format!(
            "- {}（{}）：{state}",
            member.display_name,
            tags.join("，")
        ));
    }
    if is_leader {
        let mut roles = summary
            .members
            .iter()
            .filter_map(|member| {
                member
                    .role_prompt
                    .as_deref()
                    .map(|prompt| format!("「{}」：\n{prompt}", member.display_name))
            })
            .peekable();
        if roles.peek().is_some() {
            lines.push("角色说明：".into());
            lines.extend(roles);
        }
    }
    dashboard::append_planning_sections(requirements, batches, &mut lines);
    if tasks.is_empty() {
        lines.push("任务：暂无".to_string());
    } else {
        lines.push("任务：".to_string());
    }
    for task in tasks {
        let assignee = task
            .assignee_session_id
            .as_deref()
            .and_then(|session| {
                summary
                    .members
                    .iter()
                    .find(|member| member.session_id == session)
            })
            .map(|member| member.display_name.as_str())
            .unwrap_or("未指定");
        lines.push(format!(
            "- {} {} → {assignee}：{}",
            task.code,
            task.title,
            task_status_text(&task.status)
        ));
        dashboard::append_task_planning_lines(task, &mut lines);
        if let Some(latest) = progress.get(&task.id) {
            let text = clip_turn_summary(&latest.text, 200).replace('\n', " ");
            if !text.is_empty() {
                let time = heartbeat::format_progress_time_utc(latest.at)
                    .map(|t| format!("（{t}）"))
                    .unwrap_or_default();
                lines.push(format!("  最新进度：{text}{time}"));
            }
        }
        if let Some(result) = results.get(&task.id) {
            let text = clip_turn_summary(
                result["summary"]
                    .as_str()
                    .or_else(|| result["text"].as_str())
                    .unwrap_or_default(),
                200,
            )
            .replace('\n', " ");
            let files = result["filesChanged"]
                .as_u64()
                .filter(|count| *count > 0)
                .map(|count| format!("（{}）", files_text(count, result["filesScope"].as_str())))
                .unwrap_or_default();
            if !text.is_empty() {
                lines.push(format!("  最新结论：{text}{files}"));
            }
        }
    }
    lines.push("待启动、休眠或已结束的成员收到任务时自动启动；休假中的成员不能分派。".to_string());
    lines.join("\n")
}

/// 處理來自 `tap-code-server team`（經 hooks.sock）的協調請求。是哪個會話在問照連線另一端的
/// 程序認（`peer`，見 `caller_session`），不信請求裡填的會話：只能看自己的團隊，只有統籌能分派，成員只能回報
/// 自己的任務（原本任何會話、會話開的程式都能看別的團隊、替別的團隊派任務）。
pub async fn handle_ipc(state: &Arc<AppState>, request: &Value, peer: Option<u32>) -> Value {
    let state = Arc::clone(state);
    let req = request.clone();
    let result = tokio::task::spawn_blocking(move || -> Result<Value> {
        let cmd = req
            .get("team")
            .and_then(Value::as_str)
            .context("缺少 team 子命令")?;
        let caller = peer
            .and_then(|pid| caller_session(&state.sessions, pid))
            .context("无法确认调用方：团队命令只能在团队成员的会话中运行")?;
        let wanted = req
            .get("teamId")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|id| !id.is_empty());
        let (team, me) = resolve_caller(&state.store, &caller, wanted)?;
        match cmd {
            "status" => ipc_status(&state, team, &me, &req),
            "progress" => progress::ipc_progress(&state, &team, &me, &req),
            "assign" => ipc_assign(&state, &team, &me, &req),
            "requirement" => dashboard::ipc_requirement(&state.store, &team, &me, &req),
            "batch" => dashboard::ipc_batch(&state.store, &team, &me, &req),
            "task" => dashboard::ipc_task(&state.store, &team, &me, &req),
            "step" => flow_records::ipc_step(&state.store, &team, &me, &req),
            "depend" => flow_records::ipc_depend(&state.store, &team, &me, &req),
            "wait" => flow_waits::ipc_wait(&state.store, &team, &me, &req),
            "gate" => flow_waits::ipc_gate(
                &state.store,
                &team,
                &me,
                &req,
                state.plugins.lang_convert_active_config().as_ref(),
            ),
            "deliver" => flow_deliveries::ipc_deliver(&state.store, &team, &me, &req),
            "review-result" => dashboard::ipc_review_result(&state.store, &team, &me, &req),
            "role" => ipc_role_with(
                &state.store,
                &team,
                &me,
                &req,
                state.plugins.lang_convert_active_config().as_ref(),
            ),
            "review-reflect" => reviews::reflect(&state.store, &team, &me, &req),
            "review" => reviews::ipc_with(
                &state.store,
                &team,
                &me,
                &req,
                state.plugins.lang_convert_active_config().as_ref(),
            ),
            "report" => ipc_report(&state, &team, &me, &req),
            "verify" => verify::ipc(&state, &team, &me, &req),
            "handoff" => handoff::ipc(&state.store, &team, &me, &req),
            "rules" => ipc_rules_for(&state, &team, &me),
            "run" | "queue" | "cancel" => crate::build_queue::ipc(&state, &team, &me, cmd, &req),
            other => bail!("未知的 team 子命令：{other}"),
        }
    })
    .await;

    match result {
        Ok(Ok(value)) => value,
        Ok(Err(err)) => json!({ "ok": false, "error": describe(&err) }),
        Err(err) => json!({ "ok": false, "error": err.to_string() }),
    }
}

fn ipc_status(
    state: &AppState,
    team: TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let team_id = team.id.clone();
    let snapshot = TaskSnapshot::load(&state.store, &team_id, TaskScope::Full)?;
    let summary = summary_from_tasks(state, team, &snapshot)?;
    let tasks = &snapshot.tasks;
    if req.get("json").and_then(Value::as_bool) == Some(true) {
        let values = attempts::status(&state.store, &team_id, tasks)?;
        let tasks =
            watchdog::task_views(&state.store, &team_id, tasks, &snapshot.attention, values)?;
        let tasks = heartbeat::attach_latest_progress(&state.store, &team_id, tasks)?;
        let mut summary_json =
            reviews::status_summary(&summary, snapshot.leadership.is_effective(&me.session_id))?;
        if let Some(obj) = summary_json.as_object_mut() {
            obj.remove("requirements");
            obj.remove("batches");
        }
        return Ok(json!({
            "ok": true,
            "summary": summary_json,
            "requirements": snapshot.requirements,
            "batches": snapshot.batches,
            "tasks": tasks,
        }));
    }
    let results = latest_results(&state.store, &team_id)?;
    let progress = {
        let conn = state.store.0.lock().unwrap();
        heartbeat::load_latest_progress(&conn, &team_id)?
    };
    let added = state.sessions.added_agents();
    let text = status_text_with_planning_and_progress(
        &summary,
        &snapshot.requirements,
        &snapshot.batches,
        tasks,
        &results,
        &progress,
        &me.session_id,
        |agent| crate::agents::defs::name_of(agent, &added),
    );
    Ok(json!({ "ok": true, "text": text }))
}

#[cfg(test)]
fn ipc_role(store: &Store, team: &TeamRecord, me: &TeamMemberRecord, req: &Value) -> Result<Value> {
    ipc_role_with(store, team, me, req, None)
}

fn ipc_role_with(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
    lang_cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<Value> {
    let route =
        leadership::require_effective_caller(&store.0.lock().unwrap(), &team.id, &me.session_id)
            .context("只有统筹可以设置角色说明")?;
    let locks = team_locks(&team.id);
    let _slow = hold(&locks.slow);
    let _write = hold(&locks.write);
    route.require(&store.0.lock().unwrap())?;
    let target = req["to"].as_str().context("缺少 --to 目标成员")?;
    let prompt = req["prompt"].as_str().context("缺少 --prompt 角色说明")?;
    let members = load_members(store, &team.id)?;
    let member = resolve_member_by_target_with(&members, target, lang_cfg)
        .map_err(|err| err.into_error(target, false))?;
    let changed = save_role_prompt(store, member, prompt, Some(&route))?;
    if changed {
        bump_revision();
    }
    Ok(json!({"ok":true, "changed":changed, "memberName":member.display_name}))
}

/// 只有明確返工來源時才跨成員恢復任務，其他新指令依席位或非空工作樹分支核對。
fn resume_blocked(db: &Connection, new: &TeamTask) -> Result<Vec<String>> {
    let mut changed = Vec::new();
    for task in read_tasks(db, &new.team_id)? {
        if task.status != "blocked" {
            continue;
        }
        let matches = match &new.rework_of {
            Some(code) => task.code == *code,
            None => {
                new.assignee_session_id.is_some()
                    && task.assignee_session_id == new.assignee_session_id
                    || new
                        .worktree_branch
                        .as_deref()
                        .is_some_and(|b| !b.is_empty())
                        && task.worktree_branch == new.worktree_branch
            }
        };
        if matches {
            write_report_task_status(db, &task.id, "running")?;
            watchdog::reopen(db, &task, new.updated_at)?;
            notice::clear_task_buffer(db, &task.team_id, &task.id)?;
            insert_event(
                db,
                &task.team_id,
                "system",
                None,
                Some(&task.id),
                json!({"text":format!("已派发接续任务 {}，原任务 {} 恢复执行",new.code,task.code),"taskAction":"resume","followup":new.code}),
            )?;
            changed.push(task.id);
        }
    }
    Ok(changed)
}
fn clear_resumed_notices(team: &str, ids: &[String]) {
    for id in ids {
        notice::forget_task_notices(team, id);
        notice::reset_task_notices(team, id);
    }
}

fn ipc_assign(
    state: &AppState,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = leadership::require_effective_caller(
        &state.store.0.lock().unwrap(),
        &team.id,
        &me.session_id,
    )
    .context("只有统筹可以分派任务；成员可用 team report 汇报自己任务的结论")?;
    assign_instruction(state, team, Some((&route, &me.session_id)), req)
}

fn check_continuation(task: &TeamTask, target: &str) -> Result<()> {
    let action = if task.assignee_session_id.as_deref() == Some(target) {
        "续派"
    } else {
        "转派"
    };
    match task.status.as_str() {
        "done" => bail!("任务已完成，无法{action}"),
        "cancelled" => bail!("任务已取消，无法{action}"),
        _ => Ok(()),
    }
}

/// 續派帶了需求、批次時改的是既有任務的歸屬（沒給的沿用原本的）：與 `team task set` 一樣先查依賴圖。
fn check_resume_reassign(
    conn: &Connection,
    task: &TeamTask,
    requirement_id: Option<&str>,
    batch_id: Option<&str>,
    caller: flow_records::Caller,
) -> Result<()> {
    flow_records::check_task_reassign(
        conn,
        &task.team_id,
        &task.id,
        requirement_id.or(task.requirement_id.as_deref()),
        batch_id.or(task.batch_id.as_deref()),
        task.rework_of.as_deref(),
        caller,
    )
}

const DISPATCH_PROMPT_MAX_CHARS: usize = 4_000;

/// 為 `dispatch` 事件附加本次實際送出的派工內容；無內容時不加欄位，超過 4000 字時截斷並標記 `promptTruncated`。
fn dispatch_event_payload(mut payload: Value, effective_prompt: Option<&str>) -> Value {
    if let Some(raw) = effective_prompt.filter(|s| !s.trim().is_empty()) {
        let mut chars = raw.chars();
        let clipped: String = chars.by_ref().take(DISPATCH_PROMPT_MAX_CHARS).collect();
        let truncated = chars.next().is_some();
        payload["prompt"] = json!(clipped);
        if truncated {
            payload["promptTruncated"] = json!(true);
        }
    }
    payload
}

/// HTTP 的使用者操作沿用頁面派工權限，CLI 則在入列交易內重驗原當值者。
fn assign_instruction(
    state: &AppState,
    team: &TeamRecord,
    caller: Option<(&leadership::Route, &str)>,
    req: &Value,
) -> Result<Value> {
    let require = |db: &Connection| -> Result<()> {
        if let Some((route, _)) = caller {
            route.require(db)?;
        }
        Ok(())
    };
    let actor = caller.map(|(_, sid)| sid);
    // 沒有統筹路由的是頁面的續派與立刻派工：流程記錄的錯誤訊息照介面文字寫，不帶命令參數。
    let flow_caller = if caller.is_some() {
        flow_records::Caller::Command
    } else {
        flow_records::Caller::Page
    };
    let locks = team_locks(&team.id);
    let _slow = hold(&locks.slow);
    require(&state.store.0.lock().unwrap())?;
    let team = load_team(&state.store, &team.id)?
        .filter(|team| team.status != "archived")
        .context("团队不存在或已归档")?;
    let resume = if let Some(hint) = req["task"].as_str() {
        anyhow::ensure!(req["reworkOf"].is_null(), "续派原任务不能同时指定返工来源");
        let task = load_tasks(&state.store, &team.id)?
            .into_iter()
            .find(|t| t.id == hint || t.code.eq_ignore_ascii_case(hint))
            .context("找不到指定任务")?;
        Some(task)
    } else {
        None
    };
    let to = req["to"]
        .as_str()
        .or_else(|| resume.as_ref()?.assignee_session_id.as_deref())
        .context("未指定负责成员")?;
    let title = validate_name(
        req["title"]
            .as_str()
            .or_else(|| resume.as_ref().map(|t| t.title.as_str()))
            .unwrap_or_default(),
        "任务标题",
    )?;
    let prompt = req
        .get("prompt")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if prompt.is_some_and(|p| p.chars().count() > MESSAGE_MAX_CHARS) {
        bail!("任务要求最多 {MESSAGE_MAX_CHARS} 字");
    }
    let worktree = req
        .get("worktree")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let immediate = req["now"].as_bool().unwrap_or(false);
    let notify_progress_opt = req.get("notifyProgress").and_then(Value::as_bool);
    let req_hint = req.get("requirement").and_then(Value::as_str);
    let batch_hint = req.get("batch").and_then(Value::as_str);
    let rework_hint = req.get("reworkOf").and_then(Value::as_str);
    let explicit_report =
        dashboard::normalize_report_path(req.get("report").and_then(Value::as_str))?;
    if explicit_report.is_some() && rework_hint.is_none() {
        bail!("--report 仅在指定 --rework-of 时使用");
    }
    let mut plan_hints = flow_records::PlanHints::from_request(req);
    let initial_classification = dashboard::resolve_assign_classification(
        &state.store.0.lock().unwrap(),
        &team.id,
        req_hint,
        batch_hint,
        rework_hint,
    )?;
    plan_hints.batch_id = initial_classification.batch_id.clone();
    let mut members = load_members(&state.store, &team.id)?;
    let lang_cfg = state.plugins.lang_convert_active_config();
    let target_sid = resolve_member_by_target_with(&members, to, lang_cfg.as_ref())
        .map(|m| m.session_id.clone())
        .map_err(|err| err.into_error(to, caller.is_some()))?;
    let fallback_leader_sid = members
        .iter()
        .find(|m| m.role == "leader")
        .map(|m| m.session_id.clone());
    let member_idx = members
        .iter()
        .position(|m| m.session_id == target_sid)
        .with_context(|| format!("找不到成员「{to}」"))?;
    if let Some(task) = &resume {
        check_continuation(task, &target_sid)?;
    }
    ensure_not_on_vacation(&members[member_idx])?;

    // 返工任務自動讀取審查報告原文，並準備返工審查結果自動登記（明確給 --report 讀不到直接失敗，不派工）。
    let mut warnings: Vec<String> = Vec::new();
    let mut attached_report: Option<(String, String)> = None;
    let mut auto_review: Option<(String, String, String, review_report::ParsedVerdict)> = None;
    if let Some(rework_code) = initial_classification.rework_of.as_deref() {
        let rework_target = load_tasks(&state.store, &team.id)?
            .into_iter()
            .find(|t| t.code.eq_ignore_ascii_case(rework_code))
            .with_context(|| format!("找不到返工来源任务 {rework_code}"))?;
        let report_source: Option<(String, bool)> = if let Some(path) = explicit_report.clone() {
            Some((path, true))
        } else {
            dashboard::latest_review_report_path(
                &state.store.0.lock().unwrap(),
                &team.id,
                &rework_target.id,
            )?
            .map(|path| (path, false))
        };
        if let Some((path, is_explicit)) = report_source {
            let project_dir = find_project(&state.store, &team.project_id)
                .ok()
                .map(|p| p.path);
            let full_path = review_report::resolve_report_path(project_dir.as_deref(), &path);
            match review_report::read_report_file(&full_path) {
                Ok(content) => {
                    if let Some(parsed) = review_report::parse_verdict_line(&content) {
                        if parsed.verdict == "rework" {
                            auto_review = Some((
                                rework_target.id.clone(),
                                rework_target.code.clone(),
                                path.clone(),
                                parsed,
                            ));
                        } else if parsed.verdict == "pass" {
                            warnings.push(format!(
                                "审查报告 {path} 的结论为「通过」，未自动登记返工审查结果"
                            ));
                        }
                    } else if !dashboard::has_review_for_report(
                        &state.store.0.lock().unwrap(),
                        &team.id,
                        &rework_target.id,
                        &path,
                    )? {
                        warnings.push(format!("审查报告 {path} 中没有结论行，未自动登记审查结果"));
                    }
                    attached_report = Some((path, content));
                }
                Err(err) => {
                    if is_explicit {
                        return Err(err);
                    }
                    warnings.push(format!("审查报告 {path} 无法读取，未附原文"));
                }
            }
        }
    }
    // 續派換人或成員結束暫停後接手時，在拿寫鎖前從原負責人工作目錄讀取交接檔前 60 行。
    let resume_handoff = resume.as_ref().and_then(|prior| {
        let switched_owner = prior.assignee_session_id.as_deref() != Some(target_sid.as_str());
        if switched_owner || prior.status == "blocked" {
            heartbeat::handoff_attachment_for_task(
                &state.sessions,
                &state.store,
                &team,
                prior,
                prior.assignee_session_id.as_deref(),
            )
        } else {
            None
        }
    });
    let attached_section = attached_report
        .as_ref()
        .map(|(path, content)| review_report::format_attached_report(path, content));
    let effective_prompt: Option<String> = match (prompt, attached_section.as_deref()) {
        (Some(p), Some(a)) => Some(format!("{p}\n\n{a}")),
        (None, Some(a)) => Some(a.to_string()),
        (Some(p), None) => Some(p.to_string()),
        (None, None) => None,
    };

    let mut key = assign_key(&members[member_idx].display_name, &title, prompt, worktree);
    if let Some(task) = &resume {
        key.push_str(&format!(
            ":resume:{}:{:?}:{:?}",
            task.id, initial_classification.requirement_id, initial_classification.batch_id
        ));
    }
    if let Some(code) = &initial_classification.rework_of {
        key.push_str(&format!(":rework:{code}"));
    }
    if let Some(target) = plan_hints
        .review_of
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        key.push_str(&format!(":review:{}", target.to_ascii_uppercase()));
    }
    if let Some(path) = explicit_report.as_deref() {
        key.push_str(&format!(":report:{path}"));
    }
    if immediate {
        key.push_str(":now");
    }
    if notify_progress_opt == Some(true) {
        key.push_str(":notify_progress");
    }
    if let Some(task) = repeated_assign(&state.store, &team.id, &key, now())? {
        let classification_unchanged = (!initial_classification.is_empty()
            && !initial_classification.matches_task(&task))
            || flow_records::plan_differs(
                &state.store.0.lock().unwrap(),
                &team.id,
                &plan_hints,
                &task,
            )?;
        return Ok(json!({
            "ok": true,
            "task": task,
            "memberName": members[member_idx].display_name,
            "repeated": true,
            "classificationUnchanged": classification_unchanged,
        }));
    }
    let auto_reviewer_sid = actor
        .map(str::to_string)
        .or_else(|| {
            leadership::effective_leader(&state.store.0.lock().unwrap(), &team.id)
                .ok()
                .and_then(|view| view.effective_leader_session_id)
        })
        .or(fallback_leader_sid);
    let pending_auto_review = || {
        let (target_task_id, _, report_path, parsed) = auto_review.as_ref()?;
        let reviewer_sid = auto_reviewer_sid.as_deref()?;
        Some((
            target_task_id.as_str(),
            report_path.as_str(),
            parsed.must,
            parsed.should,
            parsed.optional,
            reviewer_sid,
        ))
    };
    // 階段、步驟、續派歸屬與流程關卡先驗證：寫錯或被關卡攔下時在建工作樹、叫醒成員與取號之前就拒絕（拿寫鎖後再照最新資料算一次）。
    let precheck_plan = {
        let conn = state.store.0.lock().unwrap();
        let mut requirement_id = initial_classification.requirement_id.clone();
        let plan = flow_records::resolve_task_plan(
            &conn,
            &team.id,
            &plan_hints,
            &mut requirement_id,
            initial_classification.rework_of.as_deref(),
            resume.as_ref().map(|task| task.id.as_str()),
            flow_caller,
        )?;
        if let Some(task) = &resume {
            check_resume_reassign(
                &conn,
                task,
                requirement_id.as_deref(),
                initial_classification.batch_id.as_deref(),
                flow_caller,
            )?;
        }
        (requirement_id, plan)
    };
    if resume.is_none() && initial_classification.rework_of.is_some() {
        let _write = hold(&locks.write);
        let committed = {
            let mut conn = state.store.0.lock().unwrap();
            flow_records::commit_missed_rework_gate_if_needed(
                &mut conn,
                &team,
                initial_classification.rework_of.as_deref(),
                pending_auto_review(),
                actor,
            )?
        };
        if committed {
            bump_revision();
        }
    }
    {
        let conn = state.store.0.lock().unwrap();
        flow_records::check_dispatch_gates(
            &conn,
            &team,
            &precheck_plan.1,
            precheck_plan.0.as_deref(),
            initial_classification.batch_id.as_deref(),
            initial_classification.rework_of.as_deref(),
            resume.as_ref().map(|task| task.id.as_str()),
            &target_sid,
            &members,
            flow_caller,
        )?;
    }
    let maybe_record_auto_review = |conn: &Connection, at: u64| -> Result<Option<Value>> {
        let Some((target_task_id, target_task_code, report_path, parsed)) = auto_review.as_ref()
        else {
            return Ok(None);
        };
        let Some(reviewer_sid) = auto_reviewer_sid.as_deref() else {
            return Ok(None);
        };
        if dashboard::has_review_for_report(conn, &team.id, target_task_id, report_path)? {
            return Ok(None);
        }
        let (saved, repeated) = dashboard::record_review_in_tx(
            conn,
            &team.id,
            target_task_id,
            reviewer_sid,
            parsed.must,
            parsed.should,
            parsed.optional,
            parsed.verdict,
            Some(report_path.clone()),
            None,
            None,
            at,
        )?;
        if repeated {
            return Ok(None);
        }
        Ok(Some(json!({
            "taskCode": target_task_code,
            "verdict": saved.verdict,
            "must": saved.must,
            "should": saved.should,
            "optional": saved.optional,
        })))
    };
    let member = &mut members[member_idx];
    if worktree {
        prepare_worktree(state, &team, member)?;
    }
    let wake_result = ensure_member_running(&state.sessions, &state.store, &team, member);
    let (real_session_id, wake, waiting_resources) = match wake_result {
        Ok((sid, wake)) => (sid, wake, None),
        Err(error) => {
            if let Some(waiting) = error.downcast_ref::<admission::WaitingResources>() {
                (
                    member.session_id.clone(),
                    WakeKind::AlreadyRunning,
                    Some(waiting.clone()),
                )
            } else {
                return Err(error);
            }
        }
    };
    let member_snapshot = member.clone();
    let member_name = member.display_name.clone();
    let mut resumed = Vec::new();
    if let Some(waiting) = waiting_resources {
        anyhow::ensure!(resume.is_none(), "成员正在等待资源，暂时无法续派原任务");
        let _write = hold(&locks.write);
        let team = load_team(&state.store, &team.id)?
            .filter(|t| t.status != "archived")
            .context("团队不存在或已归档")?;
        let latest_members = load_members(&state.store, &team.id)?;
        let mut classification = dashboard::resolve_assign_classification(
            &state.store.0.lock().unwrap(),
            &team.id,
            req_hint,
            batch_hint,
            rework_hint,
        )?;
        let mut plan = flow_records::resolve_task_plan(
            &state.store.0.lock().unwrap(),
            &team.id,
            &plan_hints,
            &mut classification.requirement_id,
            classification.rework_of.as_deref(),
            None,
            flow_caller,
        )?;
        {
            let mut conn = state.store.0.lock().unwrap();
            let committed = flow_records::commit_missed_rework_gate_if_needed(
                &mut conn,
                &team,
                classification.rework_of.as_deref(),
                pending_auto_review(),
                actor,
            )?;
            let check_res = flow_records::check_dispatch_gates(
                &conn,
                &team,
                &plan,
                classification.requirement_id.as_deref(),
                classification.batch_id.as_deref(),
                classification.rework_of.as_deref(),
                None,
                &real_session_id,
                &latest_members,
                flow_caller,
            );
            drop(conn);
            if committed {
                bump_revision();
            }
            check_res?;
        }
        plan.assigned_model =
            member_current_model(&state.store, &real_session_id, &member_snapshot.args);
        plan.actor = actor.map(str::to_string);
        let code = next_task_code(&state.store, &team.id)?;
        let planned_body = task_text(&code, &title, effective_prompt.as_deref());
        if split_body_chunks(&planned_body).len() > crate::queue::LIMIT {
            bail!(
                "任务未能派发给成员：最多排队 {} 条消息",
                crate::queue::LIMIT
            );
        }
        let branch = state
            .store
            .session(&real_session_id)
            .ok()
            .and_then(|s| s.worktree.map(|w| w.branch));
        let at = now();
        let task = TeamTask {
            delivered_at: None,
            finished_at: None,
            id: Uuid::new_v4().to_string(),
            team_id: team.id.clone(),
            code: code.clone(),
            assignee_session_id: Some(real_session_id.clone()),
            title: title.clone(),
            prompt: effective_prompt.clone(),
            status: "pending".to_string(),
            worktree_branch: branch.clone(),
            requirement_id: classification.requirement_id,
            batch_id: classification.batch_id,
            rework_of: classification.rework_of,
            notify_progress: notify_progress_opt.unwrap_or(false),
            latest_review_result: None,
            created_at: at,
            updated_at: at,
        };
        let auto_recorded;
        {
            let mut conn = state.store.0.lock().unwrap();
            let tx = conn.transaction()?;
            require(&tx)?;
            auto_recorded = maybe_record_auto_review(&tx, at)?;
            write_task_waiting(&tx, &task, &waiting.wait_reason)?;
            flow_records::apply_task_plan(&tx, &team.id, &task.id, &code, &plan, at)?;
            resumed = resume_blocked(&tx, &task)?;
            insert_event(
                &tx,
                &team.id,
                "dispatch",
                actor,
                Some(&task.id),
                dispatch_event_payload(
                    json!({
                        "text": format!("已将任务 {code} 分派给「{member_name}」：{title}（等待资源，暂缓唤醒）"),
                        "assignments": [{"code": code, "title": title, "sessionId": real_session_id, "memberName": member_name}],
                        "requestKey": key,
                        "waitReason": waiting.wait_reason,
                    }),
                    effective_prompt.as_deref(),
                ),
            )?;
            tx.commit()?;
        }
        clear_resumed_notices(&team.id, &resumed);
        // 統籌自己執行 `team assign` 時命令回覆已寫明暫緩原因，只記時間線不重複發通知。
        record_wake_delayed(
            &state.store,
            &team,
            &member_snapshot,
            &waiting,
            Some(&code),
            false,
        )?;
        notice::reset_task_notices(&team.id, &task.id);
        bump_revision();
        return Ok(json!({
            "ok": true,
            "task": task,
            "memberName": member_name,
            "queued": true,
            "delivery": "waiting_resources",
            "waitReason": waiting.wait_reason,
            "branch": branch,
            "warnings": warnings,
            "attachedReport": attached_report.as_ref().map(|(path, _)| path),
            "autoRecordedReview": auto_recorded,
            "plan": plan.to_json(),
        }));
    }
    let runtime = running_runtime(&state.sessions, &real_session_id)
        .context("成员会话未在运行，任务未送达")?;
    // 讀即時 CLI 狀態可能會找紀錄，放在短寫鎖外。剛啟動或恢復的會話仍走一般佇列。
    let input = if immediate && matches!(wake, WakeKind::AlreadyRunning | WakeKind::Adopted) {
        crate::queue::input_state(&state.sessions, &runtime)
    } else {
        CliState::Unknown
    };
    let steer = matches!(input, CliState::Busy | CliState::Background);
    let mut waiting = input == CliState::Waiting;
    let queued = matches!(
        runtime.cli.lock().unwrap().map(|(cli, _)| cli),
        Some(CliState::Busy | CliState::Background)
    );
    let _write = hold(&locks.write);
    let team = load_team(&state.store, &team.id)?
        .filter(|t| t.status != "archived")
        .context("团队不存在或已归档")?;
    let members = load_members(&state.store, &team.id)?;
    let mut classification = dashboard::resolve_assign_classification(
        &state.store.0.lock().unwrap(),
        &team.id,
        req_hint,
        batch_hint,
        rework_hint,
    )?;
    let original = if let Some(prior) = resume {
        let current = load_tasks(&state.store, &team.id)?
            .into_iter()
            .find(|t| t.id == prior.id)
            .context("任务不存在")?;
        check_continuation(&current, &real_session_id)?;
        Some(current)
    } else {
        None
    };
    let mut plan = flow_records::resolve_task_plan(
        &state.store.0.lock().unwrap(),
        &team.id,
        &plan_hints,
        &mut classification.requirement_id,
        classification.rework_of.as_deref(),
        original.as_ref().map(|task| task.id.as_str()),
        flow_caller,
    )?;
    plan.assigned_model =
        member_current_model(&state.store, &real_session_id, &member_snapshot.args);
    plan.actor = actor.map(str::to_string);
    if let Some(task) = &original {
        check_resume_reassign(
            &state.store.0.lock().unwrap(),
            task,
            classification.requirement_id.as_deref(),
            classification.batch_id.as_deref(),
            flow_caller,
        )?;
    }
    {
        let mut conn = state.store.0.lock().unwrap();
        let committed = if original.is_none() {
            flow_records::commit_missed_rework_gate_if_needed(
                &mut conn,
                &team,
                classification.rework_of.as_deref(),
                pending_auto_review(),
                actor,
            )?
        } else {
            false
        };
        let check_res = flow_records::check_dispatch_gates(
            &conn,
            &team,
            &plan,
            classification.requirement_id.as_deref(),
            classification.batch_id.as_deref(),
            classification.rework_of.as_deref(),
            original.as_ref().map(|task| task.id.as_str()),
            &real_session_id,
            &members,
            flow_caller,
        );
        drop(conn);
        if committed {
            bump_revision();
        }
        check_res?;
    }
    let previous_queue = if let Some(t) = &original {
        task_queue(&state.store, &t.id)?
    } else {
        None
    };
    let code = match &original {
        Some(t) => t.code.clone(),
        None => next_task_code(&state.store, &team.id)?,
    };
    let briefing = briefing_for_meta(
        &state.sessions,
        &state.store,
        &team,
        &members,
        members
            .iter()
            .find(|member| member.session_id == real_session_id)
            .context("成员不在团队中")?,
    );
    let mut body = task_text(
        &code,
        &title,
        effective_prompt
            .as_deref()
            .or_else(|| original.as_ref()?.prompt.as_deref()),
    );
    if let Some(handoff) = resume_handoff.as_deref() {
        body.push_str("\n\n");
        body.push_str(handoff);
    }
    let branch = state
        .store
        .session(&real_session_id)
        .ok()
        .and_then(|s| s.worktree.map(|w| w.branch));
    let at = now();
    let mut task = if let Some(t) = &original {
        // 只有同席已送達的任務可立即恢復執行；其餘等到新負責人的送達收據才參與回合歸屬。
        let delivered = t.delivered_at.filter(|_| {
            t.status != "pending"
                && t.assignee_session_id.as_deref() == Some(real_session_id.as_str())
        });
        TeamTask {
            delivered_at: delivered,
            finished_at: None,
            requirement_id: classification
                .requirement_id
                .or_else(|| t.requirement_id.clone()),
            batch_id: classification.batch_id.or_else(|| t.batch_id.clone()),
            title: title.clone(),
            assignee_session_id: Some(real_session_id.clone()),
            status: if delivered.is_some() {
                "running"
            } else {
                "pending"
            }
            .into(),
            updated_at: at,
            worktree_branch: branch.clone(),
            prompt: effective_prompt.clone().or_else(|| t.prompt.clone()),
            notify_progress: notify_progress_opt.unwrap_or(t.notify_progress),
            ..t.clone()
        }
    } else {
        TeamTask {
            delivered_at: None,
            finished_at: None,
            id: Uuid::new_v4().to_string(),
            team_id: team.id.clone(),
            code: code.clone(),
            assignee_session_id: Some(real_session_id.clone()),
            title: title.clone(),
            prompt: effective_prompt.clone(),
            status: "pending".to_string(),
            worktree_branch: branch.clone(),
            requirement_id: classification.requirement_id,
            batch_id: classification.batch_id,
            rework_of: classification.rework_of,
            notify_progress: notify_progress_opt.unwrap_or(false),
            latest_review_result: None,
            created_at: at,
            updated_at: at,
        }
    };
    // 佇列、任務和派發卡一起寫入；收到 CLI 的送達回呼時，已可依佇列 ID 找到任務。
    let conversation = runtime.info.lock().unwrap().agent_session_id.clone();
    let old_id = previous_queue.as_ref().and_then(|(_, id)| id.as_deref());
    let old_session = previous_queue.as_ref().and_then(|(sid, _)| sid.as_deref());
    let old_runtime = old_session
        .filter(|sid| *sid != real_session_id)
        .and_then(|sid| state.sessions.live.lock().unwrap().get(sid).cloned());
    let mut dispatch = |queue: &mut crate::queue::Queue,
                        other: Option<&mut crate::queue::Queue>|
     -> Result<_> {
        let steer = steer && !reviews::steer_blocked(&state.store, &real_session_id, queue)?;
        let dispatch_kind = if original.is_some() {
            "resume"
        } else if steer {
            "steer"
        } else {
            "assign"
        };
        let (parts, origins) = briefed_parts_with_origin(
            briefing.as_ref(),
            &body,
            crate::message_origin::QueuedOrigin::dispatch(dispatch_kind),
        );
        let save = |conn: &Connection, items: &[crate::queue::Queued]| -> Result<_> {
            require(conn)?;
            let item = items.last().context("缺少任务正文")?;
            let auto_recorded = maybe_record_auto_review(conn, at)?;
            let kind = if original.is_some() {
                if let Some(old) = old_id {
                    attempts::cancel_handover(conn, &team.id, old)?;
                }
                watchdog::reopen(conn, &task, at)?;
                notice::clear_task_buffer(conn, &team.id, &task.id)?;
                conn.execute(
                    "UPDATE team_tasks SET status=?8,title=?2,prompt=?3,assignee_session_id=?4,worktree_branch=?5,
                     updated_at=?6,queue_id=?7,delivered_at=?9,finished_at=NULL,requirement_id=?10,batch_id=?11,wait_reason=NULL,notify_progress=?12 WHERE id=?1",
                    params![task.id,task.title,task.prompt,real_session_id,branch,at,item.id,task.status,task.delivered_at,task.requirement_id,task.batch_id,i64::from(task.notify_progress)],
                )?;
                resumed.push(task.id.clone());
                "resume"
            } else {
                write_task(conn, &task, Some(&item.id))?;
                resumed = resume_blocked(conn, &task)?;
                if steer {
                    "steer"
                } else {
                    "assign"
                }
            };
            flow_records::apply_task_plan(conn, &team.id, &task.id, &task.code, &plan, at)?;
            attempts::enqueue(conn, &task, item, kind, conversation.as_deref(), &body)?;
            write_briefed(conn, &team.id, &real_session_id, Some(at))?;
            let action = if original.is_some() {
                "续派"
            } else {
                "分派"
            };
            insert_event(
                conn,
                &team.id,
                "dispatch",
                actor,
                Some(&task.id),
                dispatch_event_payload(
                    json!({
                        "text":format!("已将任务 {code} {action}给「{member_name}」：{title}"),
                        "assignments":[{"code":code,"title":title,"sessionId":real_session_id,"memberName":member_name}],
                        "requestKey":key,"taskAction":if original.is_some(){"resume"}else{"assign"},
                    }),
                    effective_prompt.as_deref(),
                ),
            )?;
            Ok((items.to_vec(), steer, auto_recorded))
        };
        queue.replace_dispatch_mode_with_origins(
            &parts,
            at,
            crate::queue::TeamKind::Task,
            old_id,
            other,
            None,
            Some(&origins),
            steer,
            save,
        )
    };
    let (items, steer, auto_recorded) = match old_runtime.as_ref() {
        Some(old) if old_session < Some(real_session_id.as_str()) => {
            let mut old = old.queue.lock().unwrap();
            let mut target = runtime.queue.lock().unwrap();
            dispatch(&mut target, Some(&mut old))
        }
        Some(old) => {
            let mut target = runtime.queue.lock().unwrap();
            let mut old = old.queue.lock().unwrap();
            dispatch(&mut target, Some(&mut old))
        }
        None => dispatch(&mut runtime.queue.lock().unwrap(), None),
    }
    .map_err(|err| anyhow::anyhow!("任务未能派发给成员：{}", describe(&err)))?;
    clear_resumed_notices(&team.id, &resumed);
    if let Some(prior) = original.as_ref() {
        heartbeat::withdraw_task_reminders(
            &state.sessions,
            &team.id,
            &task.id,
            prior.assignee_session_id.as_deref(),
        );
    }
    notice::reset_task_notices(&team.id, &task.id);
    bump_revision();
    // 與頁面共用的送達回呼也會拿 write，不能拿著它寫 CLI。
    drop(_write);
    if let Some(old) = old_runtime.filter(|_| old_id.is_some()) {
        old.touch();
    }
    runtime.touch();
    state.sessions.changed.notify_waiters();
    if steer {
        for (index, item) in items.iter().enumerate() {
            match crate::queue::steer(state, &runtime, item) {
                Ok(true) => {}
                Ok(false) => {
                    runtime.queue.lock().unwrap().defer(&items[index..], true)?;
                    runtime.touch();
                    state.sessions.changed.notify_waiters();
                    waiting = true;
                    break;
                }
                Err(failure) => {
                    runtime
                        .queue
                        .lock()
                        .unwrap()
                        .defer(&items[index + 1..], false)?;
                    bail!("任务 {code} 未能直接发送：{}", failure.message());
                }
            }
        }
        task = load_tasks(&state.store, &team.id)?
            .into_iter()
            .find(|saved| saved.id == task.id)
            .context("任务不存在")?;
    }
    let delivery = if waiting {
        "waiting"
    } else if steer && task.delivered_at.is_some() {
        "direct"
    } else if immediate {
        "queued"
    } else {
        "normal"
    };
    Ok(json!({
        "ok": true,
        "task": task,
        "memberName": member_name,
        "queued": queued,
        "delivery": delivery,
        "branch": branch,
        "warnings": warnings,
        "attachedReport": attached_report.as_ref().map(|(path, _)| path),
        "autoRecordedReview": auto_recorded,
        "plan": plan.to_json(),
    }))
}

/// 取得成員進行 Git 提交查核的工作目錄：
/// 僅在會話的 worktree 未移除且目錄仍存在時採用它，否則依序回退至會話另選目錄（若存在）與團隊專案目錄。
fn member_work_dir(
    state: &AppState,
    team: &TeamRecord,
    me: &TeamMemberRecord,
) -> Result<std::path::PathBuf> {
    let project = find_project(&state.store, &team.project_id)?;
    if let Some(info) = current_info(&state.sessions, &state.store, &me.session_id) {
        if let Some(wt) = info.worktree.as_ref().filter(|wt| wt.live() && wt.exists()) {
            let dir = wt.dir();
            if dir.is_dir() {
                return Ok(dir);
            }
        }
        if let Some(dir) = info
            .directory
            .as_deref()
            .filter(|dir| !dir.trim().is_empty())
            .map(std::path::PathBuf::from)
            .filter(|dir| dir.is_dir())
        {
            return Ok(dir);
        }
    }
    let project_dir = std::path::PathBuf::from(&project.path);
    if !project_dir.is_dir() {
        bail!("找不到成员工作目录，无法查核提交");
    }
    Ok(project_dir)
}

/// 驗證提交是否存在於成員工作目錄所屬的 Git 倉庫中並解析為確定的提交雜湊：
/// - 使用 `git rev-parse --verify --quiet --end-of-options <提交>^{commit}`；
/// - 傳入 4–40 位純十六進位雜湊時原樣保留；傳入 `HEAD`、`main` 等符號引用時改寫為實際的 8 碼短雜湊，避免事後分支推進導致紀錄失真。
fn resolve_git_commit_pair(work_dir: &std::path::Path, commit: &str) -> Result<(String, String)> {
    if commit.is_empty()
        || commit.starts_with('-')
        || commit.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        bail!("提交编号格式有误：{commit}");
    }
    let spec = format!("{commit}^{{commit}}");
    let output = std::process::Command::new("git")
        .args([
            "rev-parse",
            "--verify",
            "--quiet",
            "--end-of-options",
            &spec,
        ])
        .current_dir(work_dir)
        .env("GIT_TERMINAL_PROMPT", "0")
        .output()
        .map_err(|_| anyhow::anyhow!("无法在成员工作目录中执行 git 检查提交 {commit}"))?;
    if !output.status.success() {
        bail!("在成员工作目录中找不到提交 {commit}，请确认提交编号正确且已提交到当前仓库");
    }
    let resolved = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if resolved.len() < 8 || !resolved.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("在成员工作目录中找不到提交 {commit}，请确认提交编号正确且已提交到当前仓库");
    }
    let is_hex_hash =
        (4..=40).contains(&commit.len()) && commit.bytes().all(|b| b.is_ascii_hexdigit());
    let display = if is_hex_hash {
        commit.to_string()
    } else {
        resolved[..8].to_string()
    };
    Ok((display, resolved.to_ascii_lowercase()))
}

/// 依固定欄位順序組裝成員完成回報的結論文字。
fn compose_structured_done_report(
    commits: &[String],
    changes: &str,
    verification: &str,
    notes: &str,
) -> String {
    format!(
        "### 提交\n{}\n\n### 改动\n{}\n\n### 验证\n{}\n\n### 未覆盖与注意事项\n{}",
        commits.join("、"),
        changes,
        verification,
        notes,
    )
}

/// 解析並核對 `team report` 的結論內容：
/// - 非當值統籌成員回報 `--status done` 時，強制要求四個固定欄位並查核 `--commit`（`"无"` 除外）；
///   僅給 `--summary`（包含舊版 CLI 只傳 `summary` 的請求）時直接拒絕並列出必填參數。
/// - `running`、`blocked`、階段回報與當值統籌驗收／取消照舊接受 `--summary`。
fn resolve_report_summary(
    state: &AppState,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
    status: Option<&str>,
    is_effective_leader: bool,
) -> Result<String> {
    let raw_summary = req
        .get("summary")
        .and_then(Value::as_str)
        .map(notice_markdown::trim_blank_lines)
        .filter(|s| !s.is_empty());

    let raw_commits = match req.get("commits") {
        None | Some(Value::Null) => None,
        Some(Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let s = item.as_str().context("--commit 格式有误")?.trim();
                out.push(s.to_string());
            }
            Some(out)
        }
        Some(_) => bail!("--commit 格式有误"),
    };
    let changes = req
        .get("changes")
        .and_then(Value::as_str)
        .map(notice_markdown::trim_blank_lines)
        .filter(|s| !s.is_empty());
    let verification = req
        .get("verification")
        .and_then(Value::as_str)
        .map(notice_markdown::trim_blank_lines)
        .filter(|s| !s.is_empty());
    let notes = req
        .get("notes")
        .and_then(Value::as_str)
        .map(notice_markdown::trim_blank_lines)
        .filter(|s| !s.is_empty());
    let allow_dirty = match req.get("allowDirty") {
        None | Some(Value::Null) => None,
        Some(Value::String(raw)) => {
            if status != Some("done") {
                bail!("--allow-dirty 只能与 --status done 一起使用");
            }
            let trimmed = notice_markdown::trim_blank_lines(raw).trim().to_string();
            if trimmed.is_empty() {
                bail!("--allow-dirty 需要填写原因");
            }
            Some(trimmed)
        }
        Some(_) => bail!("--allow-dirty 格式有误"),
    };

    // 團隊規則的 `report.structured` 關掉時，成員回報完成也可以只寫摘要。
    let member_done = status == Some("done")
        && !is_effective_leader
        && rules::load(&state.store, &team.id)?.rules.report.structured;
    let has_any_structured = raw_commits.as_ref().is_some_and(|v| !v.is_empty())
        || changes.is_some()
        || verification.is_some()
        || notes.is_some();

    if member_done || (raw_summary.is_none() && has_any_structured) {
        let mut missing = Vec::new();
        let commits_vec = match raw_commits {
            Some(ref list) if !list.is_empty() => Some(list),
            _ => {
                missing.push("--commit");
                None
            }
        };
        if changes.is_none() {
            missing.push("--changes");
        }
        if verification.is_none() {
            missing.push("--verification");
        }
        if notes.is_none() {
            missing.push("--notes");
        }
        if !missing.is_empty() {
            bail!(
                "成员汇报任务完成（--status done）必须提供固定字段，不能仅使用 --summary（缺少：{}）；请提供：--commit <提交或\"无\">（可多次）、--changes <改动内容>、--verification <验证命令与实际结果>、--notes <未覆盖与注意事项>",
                missing.join("、")
            );
        }
        let commits = commits_vec.expect("checked non-empty");
        if commits.iter().any(|c| c.is_empty()) {
            bail!("--commit 不能为空；没有代码改动时请填写 无");
        }
        let has_none_marker = commits.iter().any(|c| c == "无");
        if has_none_marker && commits.len() > 1 {
            bail!("--commit 无 不能与其他提交编号同时使用");
        }
        let mut final_notes = notes.expect("checked").to_string();
        let resolved_commits = if !has_none_marker {
            let project = find_project(&state.store, &team.project_id)?;
            let work_dir = member_work_dir(state, team, me)?;
            let mut resolved = Vec::with_capacity(commits.len());
            let mut full_shas = Vec::with_capacity(commits.len());
            for commit in commits {
                let (disp, full) = resolve_git_commit_pair(&work_dir, commit)?;
                resolved.push(disp);
                full_shas.push(full);
            }
            if !is_effective_leader && status == Some("done") {
                match progress::verify_done_worktree_cleanliness(
                    &work_dir,
                    std::path::Path::new(&project.path),
                    &full_shas,
                    allow_dirty.as_deref(),
                )? {
                    progress::WorktreeCheckOutcome::CleanOrSkipped => {}
                    progress::WorktreeCheckOutcome::AllowedDirty { reason } => {
                        final_notes.push_str(&format!("\n\n工作树保留未提交文件说明：{reason}"));
                    }
                    progress::WorktreeCheckOutcome::Unverified => {
                        if let Some(reason) = allow_dirty.as_deref() {
                            final_notes
                                .push_str(&format!("\n\n工作树保留未提交文件说明：{reason}"));
                        }
                        final_notes.push_str("\n\n（未核对工作树）");
                    }
                }
            }
            resolved
        } else {
            if let Some(reason) = allow_dirty.as_deref() {
                final_notes.push_str(&format!("\n\n工作树保留未提交文件说明：{reason}"));
            }
            commits.clone()
        };
        let composed = compose_structured_done_report(
            &resolved_commits,
            changes.expect("checked"),
            verification.expect("checked"),
            &final_notes,
        );
        if composed.chars().count() > MESSAGE_MAX_CHARS {
            bail!("请输入 1–{MESSAGE_MAX_CHARS} 字的汇报内容");
        }
        return Ok(composed);
    }

    let mut summary = raw_summary.context("汇报内容不能为空")?.to_string();
    if let Some(reason) = allow_dirty.as_deref() {
        summary.push_str(&format!("\n\n工作树保留未提交文件说明：{reason}"));
    }
    if summary.chars().count() > MESSAGE_MAX_CHARS {
        bail!("请输入 1–{MESSAGE_MAX_CHARS} 字的汇报内容");
    }
    Ok(summary)
}

fn ipc_report(
    state: &AppState,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let status = req
        .get("status")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if status.is_some_and(|st| !matches!(st, "running" | "done" | "blocked" | "cancelled")) {
        bail!("--status 只能是 running、done、blocked 或 cancelled");
    }
    let waiting_on = match req
        .get("waitingOn")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(raw) => {
            if status != Some("blocked") {
                bail!("--waiting-on 只能与 --status blocked 一起使用");
            }
            Some(flow_records::parse_waiting_on(
                raw,
                flow_records::Caller::Command,
            )?)
        }
        None => None,
    };
    let route = leadership::load(&state.store, &team.id)?
        .route(&team.id)
        .filter(|route| route.session_id == me.session_id);
    if status == Some("cancelled") && route.is_none() {
        bail!("只有统筹可以取消任务");
    }
    let hint = req
        .get("task")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    // 先檢查目標任務與歸屬權限，再在鎖外執行 git 提交查核，避免持有團隊寫鎖時執行外部程序。
    {
        let tasks = load_tasks(&state.store, &team.id)?;
        let target = match hint {
            Some(hint) => Some(
                tasks
                    .iter()
                    .find(|t| t.id == hint || t.code.eq_ignore_ascii_case(hint))
                    .with_context(|| format!("找不到任务 {hint}"))?,
            ),
            None => turn_task(&state.store, &tasks, &me.session_id),
        };
        if let Some(task) = target {
            may_report(me, task, route.is_some())?;
        }
        if let Some(st) = status {
            let task = target.context("没有可以更新状态的任务，请用 --task 指定任务编号")?;
            let pre_reopen = route.is_some() && st == "running" && hint.is_some();
            check_report_status(&state.store, task, st, pre_reopen, true)?;
        }
    }

    let summary_owned = resolve_report_summary(state, team, me, req, status, route.is_some())?;
    let summary = summary_owned.as_str();

    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    let tasks = load_tasks(&state.store, &team.id)?;
    let target = match hint {
        Some(hint) => Some(
            tasks
                .iter()
                .find(|t| t.id == hint || t.code.eq_ignore_ascii_case(hint))
                .with_context(|| format!("找不到任务 {hint}"))?,
        ),
        None => turn_task(&state.store, &tasks, &me.session_id),
    };
    if let Some(task) = target {
        may_report(me, task, route.is_some())?;
    }
    let reopen = target.filter(|_| route.is_some() && status == Some("running") && hint.is_some());
    let is_progress_report = target.is_some() && status == Some("running") && reopen.is_none();
    if let Some(st) = status {
        let task = target.context("没有可以更新状态的任务，请用 --task 指定任务编号")?;
        if st == "cancelled" {
            drop(_write);
            let actor = route.as_ref().context("只有统筹可以取消任务")?;
            let (_, event) = cancel_team_task(state, &team.id, &task.id, Some((actor, summary)))?
                .context("任务不存在")?;
            return Ok(json!({"ok":true,"seq":event.seq,"taskCode":task.code}));
        }
        check_report_status(&state.store, task, st, reopen.is_some(), true)?;
    }
    let kind = match status {
        Some("blocked") => "task_blocked",
        Some("done") => "task_done",
        _ => "member_update",
    };
    let unfinished =
        watchdog::member_has_external_work(&state.sessions, &state.store, &team.id, &me.session_id);
    let mut db = state.store.0.lock().unwrap();
    let tx = db.transaction()?;
    if let Some(route) = &route {
        route.require(&tx)?;
    }
    if let (Some(task), Some(status)) = (target, status) {
        write_report_task_status(&tx, &task.id, status)?;
    }
    if let Some(task) = reopen {
        watchdog::reopen(&tx, task, now())?;
        notice::clear_task_done_buffer(&tx, &team.id, &task.id)?;
    }
    let classified = match target.filter(|_| hint.is_some()) {
        Some(task) => watchdog::reported(
            &tx,
            task,
            &me.session_id,
            status,
            summary,
            unfinished,
            now(),
        )?,
        None => json!({"workKind":"progress"}),
    };
    let event = if is_progress_report {
        let task = target.unwrap();
        heartbeat::replace_task_progress_event(
            &tx,
            &team.id,
            &me.session_id,
            task,
            summary,
            &classified,
            hint.is_some(),
        )?
    } else {
        let mut payload = json!({
            "text": summary,
            "summary": clip_turn_summary(summary, 299),
            "taskCode": target.map(|t| t.code.clone()),
            "taskTitle": target.map(|t| t.title.clone()),
            "status": status,
            "workKind":classified["workKind"], "workTaskId":target.filter(|_|hint.is_some()).map(|task|&task.id),
            "attemptId":classified["attemptId"], "conclusionKey":classified["conclusionKey"],
        });
        if let Some(waiting_on) = waiting_on {
            payload["waitingOn"] = json!(waiting_on);
        }
        insert_event(
            &tx,
            &team.id,
            kind,
            Some(&me.session_id),
            target.map(|t| t.id.as_str()),
            payload,
        )?
    };
    tx.commit()?;
    drop(db);
    if let Some(task) = reopen {
        notice::reset_task_notices(&team.id, &task.id);
        notice::forget_task_done_notices(&team.id, &task.id);
    }
    if let (Some(task), Some(status)) = (target, status) {
        if status != "running" {
            heartbeat::withdraw_task_reminders(
                &state.sessions,
                &team.id,
                &task.id,
                task.assignee_session_id.as_deref(),
            );
        }
    }
    if !is_progress_report {
        if let Some(task) = target.filter(|_| classified["workKind"] == "conclusion") {
            let notice = if status == Some("done") {
                Notice::new(NoticeKind::Turn, me, Some(task))
                    .classified(&classified)
                    .reported_done(Some(now() + notice::DONE_TURN_WAIT_MS))
                    .full_summary(summary)
            } else {
                Notice::new(NoticeKind::Turn, me, Some(task))
                    .classified(&classified)
                    .summary(summary)
            };
            queue_notice(&state.store, team, me, notice);
        } else if hint.is_none() && status.is_none() {
            // 成員不帶 `--task` 且非狀態／進度更新的回報：寫入時間線後照既有規則通知統籌（統籌自己回報由 queue_notice 過濾）。
            queue_notice(&state.store, team, me, Notice::member_report(me, summary));
        }
    }
    // 成員自己回報受阻：統籌要知道（統籌自己回報的不通知自己）。
    if status == Some("blocked") {
        if let Some(task) = target {
            queue_notice(
                &state.store,
                team,
                me,
                Notice::new(NoticeKind::Blocked, me, Some(task)).summary(summary),
            );
        }
    }
    bump_revision();
    Ok(json!({ "ok": true, "seq": event.seq, "taskCode": target.map(|t| t.code.clone()) }))
}

/// 送出協調請求；後端回錯時照它的說明結束（命令列印出、結束碼不是 0）。
fn ipc_call(data_dir: &std::path::Path, request: Value, fallback: &str) -> Result<Value> {
    let reply = crate::approvals::send_ipc(data_dir, &request)?;
    if reply.get("ok").and_then(Value::as_bool) != Some(true) {
        bail!(
            "{}",
            reply
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or(fallback)
        );
    }
    Ok(reply)
}

/// `team rules`：唯讀。IPC 沒有修改規則的命令，規則只有使用者能在頁面上改。
#[cfg(test)]
fn ipc_rules(store: &Store, team: &TeamRecord) -> Result<Value> {
    ipc_rules_with(store, team, None)
}

fn ipc_rules_for(state: &AppState, team: &TeamRecord, member: &TeamMemberRecord) -> Result<Value> {
    let cfg = state.plugins.lang_convert_for(&member.agent);
    ipc_rules_with(&state.store, team, cfg.as_ref())
}

fn ipc_rules_with(
    store: &Store,
    team: &TeamRecord,
    convert: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<Value> {
    let stored = rules::load(store, &team.id)?;
    let branch = rules_default_branch(store, team, &stored.rules);
    let raw_text = rules::describe(&stored, branch.as_deref());
    let text = match convert {
        Some(cfg) => {
            let ctx = lang_convert_context_for_team(store, &team.id, &team.project_id);
            crate::lang_convert::convert_team_text(&raw_text, cfg, &ctx)
        }
        None => raw_text,
    };
    Ok(json!({
        "ok": true,
        "text": text,
        "rules": stored.explicit.then(|| stored.rules.clone()),
        "effectiveRules": stored.rules.effective(branch.as_deref()),
        "rulesVersion": stored.version,
    }))
}

pub fn cli_rules(data_dir: &std::path::Path, team_id: Option<&str>, as_json: bool) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({ "team": "rules", "teamId": team_id }),
        "获取团队规则失败",
    )?;
    match reply.get("text").and_then(Value::as_str) {
        Some(text) if !as_json => println!("{text}"),
        _ => println!("{}", serde_json::to_string_pretty(&reply)?),
    }
    Ok(())
}

pub fn cli_status(data_dir: &std::path::Path, team_id: Option<&str>, as_json: bool) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({ "team": "status", "teamId": team_id, "json": as_json }),
        "获取团队状态失败",
    )?;
    match reply.get("text").and_then(Value::as_str) {
        Some(text) if !as_json => println!("{text}"),
        _ => println!("{}", serde_json::to_string_pretty(&reply)?),
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_assign(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    to: Option<&str>,
    title: Option<&str>,
    task: Option<&str>,
    prompt: Option<&str>,
    worktree: bool,
    immediate: bool,
    requirement: Option<&str>,
    batch: Option<&str>,
    rework_of: Option<&str>,
    report: Option<&str>,
    stage: Option<&str>,
    stage_name: Option<&str>,
    step: Option<&str>,
    review_of: Option<&str>,
    after: &[String],
    next: Option<&str>,
    notify_progress: bool,
) -> Result<()> {
    let report = review_report::absolutize_cli_report_path(report);
    let mut req = json!({
        "team": "assign",
        "teamId": team_id,
        "to": to, "task":task,
        "title": title,
        "prompt": prompt,
        "worktree": worktree,
        "now": immediate,
        "requirement": requirement,
        "batch": batch,
        "reworkOf": rework_of,
        "report": report,
        "stage": stage,
        "stageName": stage_name,
        "step": step,
        "reviewOf": review_of,
        "after": after,
        "next": next,
    });
    if notify_progress {
        req["notifyProgress"] = json!(true);
    }
    let reply = ipc_call(data_dir, req, "分派任务失败")?;
    let code = reply["task"]["code"].as_str().unwrap_or("T?");
    let name = reply["memberName"]
        .as_str()
        .unwrap_or(to.unwrap_or("原负责人"));
    if reply["repeated"].as_bool() == Some(true) {
        if reply["classificationUnchanged"].as_bool() == Some(true) {
            println!(
                "任务 {code} 已分派给「{name}」且尚未结束，未重复分派（归类未更改，如需补登请使用 team task set）"
            );
        } else {
            println!("任务 {code} 已分派给「{name}」且尚未结束，未重复分派");
        }
        return Ok(());
    }
    let title = reply["task"]["title"].as_str().or(title).unwrap_or("");
    let mut line = format!("已分派任务 {code} 给「{name}」：{title}");
    if let Some(branch) = reply["branch"].as_str() {
        line.push_str(&format!("（分支 {branch}）"));
    }
    if let Some(text) = flow_records::plan_text(&reply["plan"]) {
        line.push_str(&format!("（{text}）"));
    }
    match reply["delivery"].as_str() {
        Some("direct") => line.push_str("；已直接发送"),
        Some("waiting") => line.push_str("；成员正在等待审批或回答，已排队，处理后送达"),
        Some("waiting_resources") => {
            if let Some(reason) = reply["waitReason"].as_str() {
                line.push_str(&format!(
                    "；暂缓唤醒（{reason}），资源恢复后将自动启动并送达"
                ));
            } else {
                line.push_str("；等待资源，资源恢复后将自动启动并送达");
            }
        }
        Some("queued") => line.push_str("；已排队，成员可接收消息时送达"),
        _ if reply["queued"] == true => line.push_str("；成员正在工作，任务已排队，本轮结束后送达"),
        _ => {}
    }
    println!("{line}");
    if let Some(attached) = reply["attachedReport"].as_str() {
        println!("已附审查报告原文（{attached}）");
    }
    if let Some(recorded) = reply["autoRecordedReview"].as_object() {
        let r_code = recorded
            .get("taskCode")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let r_verdict = dashboard::verdict_text(
            recorded
                .get("verdict")
                .and_then(Value::as_str)
                .unwrap_or_default(),
        );
        let r_must = recorded.get("must").and_then(Value::as_u64).unwrap_or(0);
        let r_should = recorded.get("should").and_then(Value::as_u64).unwrap_or(0);
        let r_optional = recorded
            .get("optional")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        println!(
            "已自动登记任务 {r_code} 的审查结果：{r_verdict}（必修 {r_must}，应修 {r_should}，可选 {r_optional}）"
        );
    }
    if let Some(warnings) = reply["warnings"].as_array() {
        for warning in warnings.iter().filter_map(Value::as_str) {
            println!("提示：{warning}");
        }
    }
    Ok(())
}

pub fn cli_role(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    to: &str,
    prompt: &str,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team":"role", "teamId":team_id, "to":to, "prompt":prompt}),
        "设置角色说明失败",
    )?;
    let member = reply["memberName"].as_str().unwrap_or(to);
    if reply["changed"] == true {
        println!("已更新成员「{member}」的角色说明");
    } else {
        println!("成员「{member}」的角色说明未更改");
    }
    Ok(())
}

pub fn cli_review_reflect(
    data: &std::path::Path,
    team: Option<&str>,
    interview: &str,
    summary: &str,
) -> Result<()> {
    ipc_call(
        data,
        json!({"team":"review-reflect","teamId":team,"interview":interview,"summary":summary}),
        "提交反思结论失败",
    )?;
    println!("已提交反思结论");
    Ok(())
}

pub fn cli_review(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    to: &str,
    score: i64,
    comment: &str,
    request: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team":"review", "teamId":team_id, "to":to, "score":score, "comment":comment, "requestId":request}),
        "提交评价失败",
    )?;
    let member = reply["memberName"].as_str().unwrap_or(to);
    println!("已评价成员「{member}」：{score} 分");
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_report(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    summary: Option<&str>,
    commits: &[String],
    changes: Option<&str>,
    verification: Option<&str>,
    notes: Option<&str>,
    status: Option<&str>,
    waiting_on: Option<&str>,
    allow_dirty: Option<&str>,
    task: Option<&str>,
) -> Result<()> {
    let mut body = json!({
        "team": "report",
        "teamId": team_id,
        "summary": summary,
        "status": status,
        "task": task,
    });
    if let Some(waiting_on) = waiting_on {
        body["waitingOn"] = json!(waiting_on);
    }
    if let Some(allow_dirty) = allow_dirty {
        body["allowDirty"] = json!(allow_dirty);
    }
    if !commits.is_empty() {
        body["commits"] = json!(commits);
    }
    if let Some(changes) = changes {
        body["changes"] = json!(changes);
    }
    if let Some(verification) = verification {
        body["verification"] = json!(verification);
    }
    if let Some(notes) = notes {
        body["notes"] = json!(notes);
    }
    let reply = ipc_call(data_dir, body, "提交团队汇报失败")?;
    match reply["taskCode"].as_str() {
        Some(code) => println!("已汇报至团队时间线（任务 {code}）"),
        None => println!("已汇报至团队时间线"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    /// 暫時的資料庫：資料夾跟著它一起刪掉（原本 `keep()`，每跑一次留下一個資料夾）。
    /// 欄位照宣告的順序放掉：先關資料庫，再刪資料夾。
    pub(super) struct TempStore {
        store: Store,
        _dir: tempfile::TempDir,
    }

    impl std::ops::Deref for TempStore {
        type Target = Store;

        fn deref(&self) -> &Store {
            &self.store
        }
    }

    pub(super) fn test_member_done(task: Option<&str>, changes: &str) -> Value {
        let mut body = json!({
            "status": "done",
            "commits": ["无"],
            "changes": changes,
            "verification": "单元测试通过",
            "notes": "无",
        });
        if let Some(task) = task {
            body["task"] = json!(task);
        }
        body
    }

    pub(super) fn temp_store() -> TempStore {
        let dir = tempdir().unwrap();
        TempStore {
            store: Store::open(dir.path()).unwrap(),
            _dir: dir,
        }
    }

    pub(super) fn sample_member(
        team_id: &str,
        session_id: &str,
        display_name: &str,
        role: &str,
        use_worktree: bool,
        sort_order: i64,
    ) -> TeamMemberRecord {
        TeamMemberRecord {
            team_id: team_id.into(),
            session_id: session_id.into(),
            display_name: display_name.into(),
            role: role.into(),
            use_worktree,
            sort_order,
            agent: "claude".into(),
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

    #[test]
    fn task_snapshot_tolerates_team_deleted_after_listing() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = team("deleted-during-summary");
        insert_team(&store, &team).unwrap();
        let listed = load_teams(&store, false).unwrap();
        assert_eq!(listed.len(), 1);
        store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM teams WHERE id=?1", [&team.id])
            .unwrap();
        let snapshot = TaskSnapshot::load(&store, &listed[0].id, TaskScope::Open).unwrap();
        assert_eq!(snapshot.verify_request_revision, 0);
    }

    #[test]
    fn role_prompts_validate_unicode_and_upgrade_existing_members() {
        assert_eq!(
            validate_role_prompt(Some("  负责界面\n验证交互  ")).unwrap(),
            Some("负责界面\n验证交互".into())
        );
        assert_eq!(validate_role_prompt(Some(" \n ")).unwrap(), None);
        assert!(validate_role_prompt(Some(&"界".repeat(4000))).is_ok());
        assert_eq!(
            validate_role_prompt(Some(&"界".repeat(4001)))
                .unwrap_err()
                .to_string(),
            "角色说明最多 4000 字"
        );
        let dir = tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &team("old")).unwrap();
            insert_member(
                &store,
                &sample_member("old", "old-member", "成员", "member", false, 0),
            )
            .unwrap();
            let conn = store.0.lock().unwrap();
            for column in [
                "role_prompt",
                "role_prompt_version",
                "role_prompt_sent_version",
            ] {
                conn.execute(
                    &format!("ALTER TABLE team_members DROP COLUMN {column}"),
                    [],
                )
                .unwrap();
            }
        }
        let store = Store::open(dir.path()).unwrap();
        assert_eq!(load_members(&store, "old").unwrap()[0].role_prompt, None);
        assert!(needs_briefing(&store, "old", "old-member"));
        set_briefed(&store, "old", "old-member", Some(now())).unwrap();
        assert!(!needs_briefing(&store, "old", "old-member"));
    }

    #[test]
    fn role_and_reply_columns_upgrade_from_either_branch_or_the_old_schema() {
        for absent in [
            vec![
                "role_prompt",
                "role_prompt_version",
                "role_prompt_sent_version",
            ],
            vec!["joined_at", "last_reply_key"],
            vec![
                "role_prompt",
                "role_prompt_version",
                "role_prompt_sent_version",
                "joined_at",
                "last_reply_key",
            ],
        ] {
            let dir = tempdir().unwrap();
            {
                let store = Store::open(dir.path()).unwrap();
                insert_team(&store, &team("upgrade")).unwrap();
                let mut member = sample_member("upgrade", "member", "成员", "member", false, 0);
                member.role_prompt = Some("负责接口".into());
                insert_member(&store, &member).unwrap();
                let conn = store.0.lock().unwrap();
                conn.execute("UPDATE team_members SET joined_at = 123, last_reply_key = 'reply-1', role_prompt_version = 3, role_prompt_sent_version = 2", []).unwrap();
                for column in &absent {
                    conn.execute(
                        &format!("ALTER TABLE team_members DROP COLUMN {column}"),
                        [],
                    )
                    .unwrap();
                }
            }
            let store = Store::open(dir.path()).unwrap();
            let conn = store.0.lock().unwrap();
            let (prompt, version, sent, joined, reply): (Option<String>, i64, i64, u64, Option<String>) = conn.query_row(
                "SELECT role_prompt, role_prompt_version, role_prompt_sent_version, joined_at, last_reply_key FROM team_members", [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?))
            ).unwrap();
            if absent.contains(&"role_prompt") {
                assert_eq!((prompt, version, sent), (None, 0, 0));
            } else {
                assert_eq!((prompt, version, sent), (Some("负责接口".into()), 3, 2));
            }
            if absent.contains(&"joined_at") {
                assert!(joined > 123);
                assert_eq!(reply, None);
            } else {
                assert_eq!((joined, reply), (123, Some("reply-1".into())));
            }
            drop(conn);
            drop(store);
            // 已升級的資料庫再次開啟，不重複新增欄位，也不清除既有設定。
            assert_eq!(
                load_members(&Store::open(dir.path()).unwrap(), "upgrade")
                    .unwrap()
                    .len(),
                1
            );
        }
    }

    #[test]
    fn old_database_upgrades_team_members_with_vacation_columns() {
        let dir = tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &team("upgrade-vac")).unwrap();
            let member = sample_member("upgrade-vac", "m-1", "成员", "member", false, 0);
            insert_member(&store, &member).unwrap();
            let conn = store.0.lock().unwrap();
            for column in ["vacation_since", "vacation_until"] {
                conn.execute(
                    &format!("ALTER TABLE team_members DROP COLUMN {column}"),
                    [],
                )
                .unwrap();
            }
        }
        // 重新開啟舊資料庫：自動補上 vacation_since 與 vacation_until 欄位，預設皆為 NULL。
        let store = Store::open(dir.path()).unwrap();
        let members = load_members(&store, "upgrade-vac").unwrap();
        assert_eq!(members.len(), 1);
        assert_eq!(members[0].vacation_since, None);
        assert_eq!(members[0].vacation_until, None);
        assert!(!members[0].on_vacation());

        // 升級後可正常寫入與重讀休假時間，再次開啟不遺失。
        set_member_vacation_db(
            &store,
            "upgrade-vac",
            "m-1",
            Some(1_796_292_000_000),
            Some(1_796_432_400_000),
        )
        .unwrap();
        drop(store);
        let reopened = Store::open(dir.path()).unwrap();
        let loaded = load_members(&reopened, "upgrade-vac").unwrap();
        assert_eq!(loaded[0].vacation_since, Some(1_796_292_000_000));
        assert_eq!(loaded[0].vacation_until, Some(1_796_432_400_000));
    }

    #[test]
    fn status_text_and_leader_briefing_reflect_member_vacation_and_paused_tasks() {
        let briefing = leader_briefing(
            "休假测试组",
            &[("后端".into(), "Claude Code".into(), true, String::new())],
            "tap-code-server",
            Shell::Posix,
            true,
        );
        assert!(briefing.contains("休假中的成员不能分派"), "{briefing}");

        let make_member =
            |sid: &str, name: &str, role: &str, state: &str, vac: Option<MemberVacation>| {
                TeamMemberView {
                    attention: None,
                    color_index: None,
                    latest_reply: None,
                    session_id: sid.into(),
                    display_name: name.into(),
                    role: role.into(),
                    leadership_seat: (role == "leader").then_some("primary"),
                    leadership_seat_archived: false,
                    is_effective_leader: role == "leader",
                    use_worktree: false,
                    sort_order: 0,
                    agent: "claude".into(),
                    args: Vec::new(),
                    profile: None,
                    context_window: None,
                    role_prompt: None,
                    cli_status: None,
                    quota: None,
                    activity: None,
                    vacation: vac,
                    reviews: Default::default(),
                    status: "exited".into(),
                    live_state: state.into(),
                    pending_approvals: 0,
                    queue_length: 0,
                    branch: None,
                    task_id: None,
                    task_code: None,
                    task_title: None,
                }
            };
        let until_ms = 1_796_432_400_000_u64; // 2026-12-05T01:00:00Z
        let summary = TeamSummary {
            leadership: Default::default(),
            watchdog: Default::default(),
            id: "t-vac".into(),
            name: "休假测试组".into(),
            project_id: "p1".into(),
            auto_worktree: false,
            idle_sleep_minutes: 10,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 0,
            updated_at: 0,
            members: vec![
                make_member("s-lead", "统筹", "leader", "running", None),
                make_member(
                    "s-dated",
                    "后端",
                    "member",
                    "vacation",
                    Some(MemberVacation {
                        since: 1_796_292_000_000,
                        until: Some(until_ms),
                    }),
                ),
                make_member(
                    "s-manual",
                    "前端",
                    "member",
                    "vacation",
                    Some(MemberVacation {
                        since: 1_796_292_000_000,
                        until: None,
                    }),
                ),
            ],
            requirements: Vec::new(),
            batches: Vec::new(),
            stats: TeamStats {
                pending_items: 0,
                flow_pending_count: 0,
                attention_count: 0,
                attention_tasks: 0,
                verify_running: 0,
                verify_queued: 0,
                total_tasks: 1,
                done_tasks: 0,
                running_members: 1,
                waiting_approvals: 0,
                blocked_tasks: 0,
                unmerged_branches: 0,
            },
            last_seq: 0,
            verify_request_revision: 0,
            revision: 1,
            rules: None,
            effective_rules: rules::TeamRules::legacy(),
            rules_version: 0,
        };
        let tasks = vec![TeamTask {
            delivered_at: None,
            finished_at: None,
            id: "tk-2".into(),
            team_id: "t-vac".into(),
            code: "T02".into(),
            assignee_session_id: Some("s-dated".into()),
            title: "补接口".into(),
            prompt: None,
            status: "pending".into(),
            worktree_branch: None,
            requirement_id: None,
            batch_id: None,
            rework_of: None,
            notify_progress: false,
            latest_review_result: None,
            created_at: 1,
            updated_at: 1,
        }];
        let text = status_text(&summary, &tasks, &HashMap::new(), "s-lead", |a| {
            a.to_string()
        });
        assert!(
            text.contains("休假中（至 2026-12-05T01:00:00Z 回归）"),
            "{text}"
        );
        assert!(text.contains("已搁置任务：T02「补接口」"), "{text}");
        assert!(text.contains("休假中（需手动销假）"), "{text}");
        assert!(text.contains("休假中的成员不能分派"), "{text}");
    }

    #[test]
    fn leader_role_summaries_are_one_line_and_the_roster_stays_bounded() {
        assert_eq!(role_summary(Some("负责界面\n运行测试")), "负责界面");
        assert_eq!(role_summary(Some(&"界".repeat(100))).chars().count(), 80);
        let members = (0..MAX_MEMBERS)
            .map(|n| {
                (
                    format!("成员{n}"),
                    "Shell".to_string(),
                    false,
                    role_summary(Some(&"角色".repeat(100))),
                )
            })
            .collect::<Vec<_>>();
        let text = leader_briefing("团队", &members, "tap-code-server", Shell::Posix, true);
        assert!(text.chars().count() < crate::queue::TEXT_LIMIT);
        for n in 0..MAX_MEMBERS {
            assert!(text.contains(&format!("成员{n}")), "{text}");
        }
        assert!(text.contains("角色："));
        let long_names = members
            .into_iter()
            .map(|(_, cli, worktree, prompt)| ("成员".repeat(40), cli, worktree, prompt))
            .collect::<Vec<_>>();
        let text = leader_briefing("团队", &long_names, "tap-code-server", Shell::Posix, true);
        assert!(text.chars().count() < crate::queue::TEXT_LIMIT);
        assert_eq!(text.matches("；角色：").count(), MAX_MEMBERS);
    }

    #[test]
    fn leader_briefing_writes_commands_for_the_leaders_shell() {
        let members = |name: &str| [(name.to_string(), "Codex".to_string(), false, String::new())];
        // PowerShell：成員名稱加單引號，環境變數寫 `$env:`。
        let base = r"& 'C:\Tap\tap-code-server.exe' --data-dir 'C:\Tap\data'";
        let text = leader_briefing(
            "团队",
            &members("前端 & 后端"),
            base,
            Shell::PowerShell,
            true,
        );
        assert!(
            text.contains(&format!("{base} team assign --to '前端 & 后端' --title")),
            "{text}"
        );
        assert!(text.contains("& $env:TAP_CODE_SERVER team verify <名称>"));
        assert!(!text.contains("\"$TAP_CODE_SERVER\""));
        // cmd：加雙引號，`%` 寫在引號外。
        let text = leader_briefing("团队", &members("50% 测试"), "@x", Shell::Cmd, true);
        assert!(
            text.contains("@x team assign --to \"50\"^%\" 测试\" --title"),
            "{text}"
        );
        assert!(text.contains("@\"%TAP_CODE_SERVER%\" team verify"));
        // 放不進這種殼層的名稱不硬塞：例子改用佔位字。
        let text = leader_briefing("团队", &members("say \"hi\""), "@x", Shell::Cmd, true);
        assert!(
            text.contains("@x team assign --to \"成员名称\" --title"),
            "{text}"
        );
        let text = leader_briefing(
            "团队",
            &members("say \"hi\""),
            "& x",
            Shell::PowerShell,
            true,
        );
        assert!(
            text.contains("team assign --to '成员名称' --title"),
            "{text}"
        );
        // 路徑太長時改用環境變數，也照殼層寫。
        let long = "x".repeat(crate::queue::TEXT_LIMIT);
        let text = leader_briefing("团队", &members("a"), &long, Shell::PowerShell, true);
        assert!(text.contains(
            "& $env:TAP_CODE_SERVER --data-dir $env:TAP_CODE_DATA_DIR team role --to a --prompt"
        ));
        // Unix 一律是 POSIX。
        if !cfg!(windows) {
            assert_eq!(shell_of_agent("codex"), Shell::Posix);
            assert_eq!(shell_of_agent("claude"), Shell::Posix);
        }
    }

    #[test]
    fn leader_briefing_keeps_five_role_summaries_with_production_command_paths() {
        let command =
            "'/usr/local/lib/tap-code/current/tap-code-server' --data-dir '/var/lib/tap-code'";
        let members = [
            (
                "后端攻坚架构师",
                "Claude Code",
                "负责疑难架构方案与技术取舍",
            ),
            ("后端主力", "Codex", "负责后端实现与整合测试"),
            ("前端主力", "Antigravity", "负责主要页面与交互"),
            ("前端后备成员", "Claude Code", "负责协助前端与复核反馈"),
            ("测试", "Codex", "负责验证验收条件与复现问题"),
        ]
        .map(|(name, cli, role)| {
            (
                name.into(),
                cli.into(),
                false,
                format!("{role}{}", "界".repeat(30)),
            )
        });
        let very_long = "x".repeat(4096);
        for (prefix, expected) in [(command, command), (very_long.as_str(), TEAM_COMMAND_ENV)] {
            let text = leader_briefing("团队", &members, prefix, Shell::Posix, true);
            assert!(text.contains(&format!("{expected} team role")), "{text}");
            assert!(text.ends_with(notice::USER_LINE));
            for (name, cli, _, role) in &members {
                let start: String = role.chars().take(20).collect();
                assert!(
                    text.lines()
                        .any(|line| line.starts_with(&format!("- {name}（{cli}）；角色：{start}"))),
                    "{text}"
                );
            }
            let own = format!(
                "{}\n{}\n\n",
                headers::ROLE,
                "角".repeat(ROLE_PROMPT_MAX_CHARS)
            );
            assert!(text.chars().count() + own.chars().count() <= crate::queue::TEXT_LIMIT);
        }
    }

    #[test]
    fn teams_tables_roundtrip_and_incremental_events() {
        let store = temp_store();
        let team = TeamRecord {
            id: "team-1".into(),
            name: "核心开发组".into(),
            project_id: "proj-1".into(),
            auto_worktree: true,
            idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 1000,
            updated_at: 1000,
        };
        insert_team(&store, &team).unwrap();
        insert_member(
            &store,
            &sample_member("team-1", "s-leader", "Leader", "leader", false, 0),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-1", "s-fe", "前端主力", "member", true, 1),
        )
        .unwrap();

        let code1 = next_task_code(&store, "team-1").unwrap();
        assert_eq!(code1, "T01");
        insert_task(
            &store,
            &TeamTask {
                delivered_at: None,
                finished_at: None,
                id: "task-1".into(),
                team_id: "team-1".into(),
                code: code1,
                assignee_session_id: Some("s-fe".into()),
                title: "优化长对话滚动".into(),
                prompt: None,
                status: "running".into(),
                worktree_branch: Some("team/frontend".into()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: 1001,
                updated_at: 1001,
            },
        )
        .unwrap();
        assert_eq!(next_task_code(&store, "team-1").unwrap(), "T02");

        let e1 = append_event(
            &store,
            "team-1",
            "system",
            None,
            None,
            json!({"text": "已创建"}),
        )
        .unwrap();
        let e2 = append_event(
            &store,
            "team-1",
            "user_msg",
            Some("s-leader"),
            None,
            json!({"text": "开始排查"}),
        )
        .unwrap();

        let teams = load_teams(&store, false).unwrap();
        assert_eq!(teams.len(), 1);
        assert_eq!(teams[0].idle_sleep_minutes, DEFAULT_IDLE_SLEEP_MINUTES);
        assert_eq!(load_members(&store, "team-1").unwrap().len(), 2);
        assert_eq!(load_tasks(&store, "team-1").unwrap().len(), 1);
        assert_eq!(load_events(&store, "team-1", 0).unwrap().len(), 2);
        let inc = load_events(&store, "team-1", e1.seq).unwrap();
        assert_eq!(inc.len(), 1);
        assert_eq!(inc[0].seq, e2.seq);
        assert_eq!(last_event_seq(&store, "team-1").unwrap(), e2.seq);
    }

    #[test]
    fn parse_mention_prefers_longest_member_name_and_respects_boundary() {
        let members = vec![
            sample_member("t", "s1", "前端", "member", true, 1),
            sample_member("t", "s2", "前端主力", "member", true, 2),
        ];
        assert_eq!(
            parse_mention("@前端主力 请补充测试", &members).map(|m| m.session_id.as_str()),
            Some("s2")
        );
        assert_eq!(
            parse_mention("请 @前端，看下样式", &members).map(|m| m.session_id.as_str()),
            Some("s1")
        );
        assert_eq!(parse_mention("发给统筹拆解", &members), None);
    }

    #[test]
    fn worktree_name_produces_valid_ascii_branch() {
        assert_eq!(
            worktree_name("abcdef1234", "Frontend Lead", 1),
            "team-abcdef-m2-frontend-lead"
        );
        assert_eq!(worktree_name("abcdef1234", "前端主力", 1), "team-abcdef-m2");
        // slug 相同（`Dev 1` 與 `Dev-1`）、都是中文名稱：照成員的序號分開，不撞名。
        assert_ne!(
            worktree_name("abcdef1234", "Dev 1", 1),
            worktree_name("abcdef1234", "Dev-1", 2)
        );
        assert_ne!(
            worktree_name("abcdef1234", "前端", 1),
            worktree_name("abcdef1234", "后端", 2)
        );
        let long = worktree_name("abcdef1234", "A very long member name with many words", 11);
        assert!(crate::worktree::validate_name(&long).is_ok(), "{long}");
        assert!(
            long.len() + "-99".len() <= crate::worktree::NAME_LIMIT,
            "{long}"
        );
    }

    #[test]
    fn member_names_are_compared_without_case_or_edge_spaces() {
        assert_eq!(name_key("  Dev "), name_key("dev"));
        let mut taken = HashSet::from([name_key("统筹")]);
        assert_eq!(unique_name("修复登录", &mut taken), "修复登录");
        assert_eq!(unique_name("修复登录", &mut taken), "修复登录 2");
        assert_eq!(unique_name("统筹", &mut taken), "统筹 2");
        // 會話標題當名稱：換行改成空白，太長時截短、結尾寫「…」，截完不超過上限。
        assert_eq!(flat_title("修复\n登录  页", 60), "修复 登录 页");
        let long = flat_title(&"长".repeat(80), NAME_MAX_CHARS);
        assert_eq!(long.chars().count(), NAME_MAX_CHARS);
        assert!(long.ends_with('…'));
        assert!(validate_name(&long, "团队名称").is_ok());
        assert_eq!(flat_title("   ", 60), "");
    }

    #[test]
    fn archive_report_says_what_was_cleaned_and_what_was_kept() {
        let item = |name: &str, reason: Option<&'static str>| CleanupItem {
            session_id: format!("s-{name}"),
            display_name: name.into(),
            branch: format!("tap/{name}"),
            reason,
            message: None,
        };
        assert_eq!(ArchiveReport::default().text(), None);
        let report = ArchiveReport {
            terminated: vec!["前端".into(), "后端".into()],
            still_running: vec!["测试".into()],
            cleaned: vec![item("前端", None)],
            skipped: vec![
                item("测试", Some("running")),
                item("后端", Some("dirty")),
                item("文档", Some("unmerged")),
            ],
        };
        assert_eq!(
            report.text().unwrap(),
            "归档时已结束 2 名成员的会话；「测试」的会话尚未结束；已删除 1 个已合并的 worktree 及其分支；\
             「测试」的 CLI 仍在运行，worktree 未清理；「后端」、「文档」的分支尚未合并或有未提交的改动，已保留"
        );
    }

    #[test]
    fn approval_projection_records_and_resolves_and_blocks_on_deny() {
        let store = temp_store();
        insert_team(
            &store,
            &TeamRecord {
                id: "team-ap".into(),
                name: "审批测试组".into(),
                project_id: "p1".into(),
                auto_worktree: true,
                idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
                notify_leader: true,
                require_plan_approval: false,
                rework_limit: DEFAULT_REWORK_LIMIT,
                watchdog_profile: Default::default(),
                status: "active".into(),
                created_at: 1000,
                updated_at: 1000,
            },
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-ap", "s-be", "后端主力", "member", true, 1),
        )
        .unwrap();
        insert_task(
            &store,
            &TeamTask {
                delivered_at: None,
                finished_at: None,
                id: "t-1".into(),
                team_id: "team-ap".into(),
                code: "T01".into(),
                assignee_session_id: Some("s-be".into()),
                title: "执行数据库迁移".into(),
                prompt: None,
                status: "running".into(),
                worktree_branch: Some("tap/be".into()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: 1001,
                updated_at: 1001,
            },
        )
        .unwrap();

        let approval = crate::approvals::Approval {
            id: "ap-99".into(),
            tool: "Bash".into(),
            summary: "cargo test --lib".into(),
            detail: Some("cargo test --lib teams::tests".into()),
            detail_kind: None,
            fields: Vec::new(),
            session_rule: Some("Bash(cargo test:*)".into()),
            questions: Vec::new(),
            options: Vec::new(),
            screen_fingerprint: None,
            supports_amend: false,
            skippable: false,
            command_warning: None,
            truncated: false,
            sandbox_bypass: false,
            lead: None,
            tool_use_id: None,
            drive: false,
            at: 2000,
        };
        let ev = record_approval_arrived(&store, "s-be", &approval)
            .unwrap()
            .expect("應寫入審批事件");
        assert_eq!(ev.kind, "approval");
        assert_eq!(ev.payload["approvalId"], "ap-99");
        assert_eq!(ev.payload["resolved"], false);

        let deny = Outcome::Decided {
            decision: crate::approvals::Decision::Deny,
            message: None,
        };
        assert!(record_approval_resolved(&store, "ap-99", &deny).unwrap());
        let events = load_events(&store, "team-ap", 0).unwrap();
        let ap_ev = events.iter().find(|e| e.kind == "approval").unwrap();
        assert_eq!(ap_ev.payload["resolved"], true);
        assert_eq!(ap_ev.payload["decision"], "deny");
        // 另追加一筆帶 approvalId 的事件：只做增量讀取的裝置靠它把卡片標成已處理。
        let resolution = events.last().unwrap();
        assert_eq!(resolution.kind, "system");
        assert_eq!(resolution.payload["approvalId"], "ap-99");
        assert_eq!(resolution.payload["decision"], "deny");
        assert_eq!(resolution.payload["text"], "已拒绝权限请求，任务已暂停");
        assert!(resolution.seq > ap_ev.seq);

        let tasks = load_tasks(&store, "team-ap").unwrap();
        assert_eq!(tasks[0].status, "blocked");

        // 已經標過的不再寫（hook 收尾與別的途徑都來標一次時）。
        assert!(!record_approval_resolved(&store, "ap-99", &Outcome::Expired).unwrap());
        assert_eq!(
            load_events(&store, "team-ap", 0).unwrap().len(),
            events.len()
        );
        // 找不到卡片（不是團隊成員的請求）時什麼都不寫。
        assert!(!record_approval_resolved(&store, "ap-unknown", &deny).unwrap());
    }

    #[test]
    fn screen_approval_projects_options_and_resolves_on_team_timeline() {
        let store = temp_store();
        insert_team(&store, &team("team-agy-ap")).unwrap();
        insert_member(
            &store,
            &sample_member("team-agy-ap", "s-agy", "后端", "member", true, 1),
        )
        .unwrap();

        let prompt = crate::harness::cli::of("agy")
            .unwrap()
            .screen_prompt(
                include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
                36,
                120,
            )
            .expect("應解析真實 agy 命令審批畫面");
        let view = prompt.to_approval("ap-agy-1", 2000);
        assert!(!view.drive, "後端核對指紋直接代按，統籌頁不應受限於 drive");
        assert!(view.supports_amend);

        on_approval_arrived(&store, "s-agy", &view);
        let events = load_events(&store, "team-agy-ap", 0).unwrap();
        let card = events
            .iter()
            .find(|e| e.kind == "approval")
            .expect("團隊時間線應出現 agy 審批卡");
        assert_eq!(card.payload["approvalId"], "ap-agy-1");
        assert_eq!(card.payload["drive"], false);
        assert_eq!(card.payload["tool"], "Command");
        assert_eq!(card.payload["supportsAmend"], true);
        assert_eq!(card.payload["options"].as_array().unwrap().len(), 4);
        assert_eq!(
            card.payload["screenFingerprint"].as_str(),
            Some(prompt.fingerprint.as_str())
        );

        on_approval_resolved(
            &store,
            "ap-agy-1",
            &Outcome::Decided {
                decision: crate::approvals::Decision::Allow,
                message: None,
            },
        );
        let events = load_events(&store, "team-agy-ap", 0).unwrap();
        let card = events.iter().find(|e| e.kind == "approval").unwrap();
        assert_eq!(card.payload["resolved"], true);
        assert_eq!(card.payload["decision"], "allow");
    }

    #[test]
    fn screen_approval_decided_outcome_and_deny_blocks_member_task() {
        let store = temp_store();
        insert_team(&store, &team("team-agy-deny")).unwrap();
        insert_member(
            &store,
            &sample_member("team-agy-deny", "s-agy-deny", "后端", "member", true, 1),
        )
        .unwrap();
        insert_task(
            &store,
            &TeamTask {
                id: "task-agy-1".into(),
                team_id: "team-agy-deny".into(),
                code: "T1".into(),
                title: "执行命令".into(),
                assignee_session_id: Some("s-agy-deny".into()),
                prompt: None,
                status: "running".into(),
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                delivered_at: None,
                finished_at: None,
                created_at: 1001,
                updated_at: 1001,
            },
        )
        .unwrap();

        let prompt = crate::harness::cli::of("agy")
            .unwrap()
            .screen_prompt(
                include_bytes!("harness/agy/testdata/1.5.26-confirm-edit-long.bin"),
                36,
                120,
            )
            .expect("應解析長差異審批");
        let view = prompt.to_approval("ap-agy-deny", 3000);
        assert!(view.truncated);
        on_approval_arrived(&store, "s-agy-deny", &view);
        let events = load_events(&store, "team-agy-deny", 0).unwrap();
        let card = events.iter().find(|e| e.kind == "approval").unwrap();
        assert_eq!(card.payload["truncated"], true);

        // 無說明拒絕：時間線寫已拒绝並把成員任務標為 blocked。
        on_approval_resolved(
            &store,
            "ap-agy-deny",
            &Outcome::Decided {
                decision: crate::approvals::Decision::Deny,
                message: None,
            },
        );
        let tasks = load_tasks(&store, "team-agy-deny").unwrap();
        assert_eq!(tasks[0].status, "blocked");
        let events = load_events(&store, "team-agy-deny", 0).unwrap();
        assert_eq!(
            events.last().unwrap().payload["text"],
            "已拒绝权限请求，任务已暂停"
        );
    }

    #[test]
    fn team_approval_preserves_command_warning() {
        let mut a = approval("screen");
        assert!(approval_payload(&a, None).get("commandWarning").is_none());
        a.command_warning = Some("whitespace");
        a.truncated = true;
        let payload = approval_payload(&a, None);
        assert_eq!(payload["commandWarning"], "whitespace");
        assert_eq!(payload["truncated"], true);
    }

    /// 沙箱外執行的終端畫面審批：團隊事件帶「执行环境」那一列與沙箱外旗標，團隊頁的審批卡照它畫琥珀色警示。
    #[test]
    fn approval_payload_carries_sandbox_bypass_fields() {
        let mut card = approval("ap-sb");
        card.tool = "Command".into();
        card.fields = vec![crate::approvals::Field {
            name: "执行环境".into(),
            value: "沙箱外（可完整访问网络与磁盘）".into(),
        }];
        card.sandbox_bypass = true;
        let payload = approval_payload(&card, None);
        assert_eq!(payload["fields"][0]["name"], "执行环境");
        assert_eq!(
            payload["fields"][0]["value"],
            "沙箱外（可完整访问网络与磁盘）"
        );
        assert_eq!(payload["sandboxBypass"], true);
        // 一般的請求不帶這兩項。
        let plain = approval_payload(&approval("ap-plain"), None);
        assert!(plain["fields"].is_null());
        assert!(plain["sandboxBypass"].is_null());
    }

    fn approval(id: &str) -> crate::approvals::Approval {
        crate::approvals::Approval {
            id: id.into(),
            tool: "Bash".into(),
            summary: "npm run build".into(),
            detail: None,
            detail_kind: None,
            fields: Vec::new(),
            session_rule: None,
            questions: Vec::new(),
            options: Vec::new(),
            screen_fingerprint: None,
            supports_amend: false,
            skippable: false,
            command_warning: None,
            truncated: false,
            sandbox_bypass: false,
            lead: None,
            tool_use_id: None,
            drive: false,
            at: 2000,
        }
    }

    pub(super) fn team(id: &str) -> TeamRecord {
        TeamRecord {
            id: id.into(),
            name: "测试组".into(),
            project_id: "p1".into(),
            auto_worktree: false,
            idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 1000,
            updated_at: 1000,
        }
    }

    pub(super) fn task(team_id: &str, id: &str, assignee: &str, status: &str) -> TeamTask {
        TeamTask {
            delivered_at: None,
            finished_at: None,
            id: id.into(),
            team_id: team_id.into(),
            code: "T01".into(),
            assignee_session_id: Some(assignee.into()),
            title: "构建".into(),
            prompt: None,
            status: status.into(),
            worktree_branch: None,
            requirement_id: None,
            batch_id: None,
            rework_of: None,
            notify_progress: false,
            latest_review_result: None,
            created_at: 1001,
            updated_at: 1001,
        }
    }

    #[test]
    fn followup_resumes_only_the_selected_blocked_tasks() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        for (sid, code, branch) in [
            ("one", "T01", "shared"),
            ("two", "T02", "shared"),
            ("three", "T03", "other"),
        ] {
            let mut task = task("t", code, sid, "blocked");
            task.code = code.into();
            task.worktree_branch = Some(branch.into());
            insert_task(&store, &task).unwrap();
        }
        let mut follow = task("t", "next", "one", "pending");
        follow.code = "T04".into();
        follow.worktree_branch = Some("shared".into());
        follow.rework_of = Some("T03".into());
        let db = store.0.lock().unwrap();
        assert_eq!(resume_blocked(&db, &follow).unwrap(), ["T03"]);
        follow.rework_of = None;
        let mut ids = resume_blocked(&db, &follow).unwrap();
        ids.sort();
        assert_eq!(ids, ["T01", "T02"]);
        for (id, sid) in [("T05", "one"), ("T06", "two")] {
            let mut shared = task("t", id, sid, "blocked");
            shared.code = id.into();
            write_task(&db, &shared, None).unwrap();
        }
        follow.worktree_branch = None;
        assert_eq!(resume_blocked(&db, &follow).unwrap(), ["T05"]);
    }

    #[test]
    fn task_requirements_upgrade_from_old_rows_and_keep_legacy_retry_text() {
        let dir = tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &team("requirements")).unwrap();
            insert_task(&store, &task("requirements", "old", "member", "pending")).unwrap();
            store
                .0
                .lock()
                .unwrap()
                .execute("ALTER TABLE team_tasks DROP COLUMN prompt", [])
                .unwrap();
        }
        let store = Store::open(dir.path()).unwrap();
        let mut tasks = load_tasks(&store, "requirements").unwrap();
        let old = tasks.remove(0);
        assert_eq!(old.prompt, None);
        assert_eq!(
            resumed_task_text(&old, false, ""),
            "[重试任务 T01] 请重新推进「构建」。"
        );
        assert_eq!(
            resumed_task_text(&old, true, "\n补充说明：验证"),
            "[转派任务 T01] 请接手并完成「构建」。\n补充说明：验证"
        );
        let mut new = task("requirements", "new", "member", "pending");
        new.prompt = Some("保留接口\n增加测试".into());
        insert_task(&store, &new).unwrap();
        drop(store);
        let store = Store::open(dir.path()).unwrap();
        let tasks = load_tasks(&store, "requirements").unwrap();
        assert_eq!(tasks[1].prompt, new.prompt);
        assert_eq!(
            serde_json::to_value(&tasks[1]).unwrap()["prompt"],
            "保留接口\n增加测试"
        );
    }

    #[test]
    fn queued_tasks_start_on_delivery_and_share_one_current_task_for_cards_and_notices() {
        let store = temp_store();
        let id = Uuid::new_v4().to_string();
        let record = team(&id);
        insert_team(&store, &record).unwrap();
        let member = sample_member(&id, "worker", "成员", "member", false, 1);
        insert_member(&store, &member).unwrap();
        for (task_id, queue_id) in [("first", "q1"), ("second", "q2")] {
            insert_task(&store, &task(&id, task_id, "worker", "pending")).unwrap();
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_tasks SET queue_id = ?1 WHERE id = ?2",
                    params![queue_id, task_id],
                )
                .unwrap();
        }
        assert!(turn_task(&store, &load_tasks(&store, &id).unwrap(), "worker").is_none());
        task_delivered(&store, "worker", "q1").unwrap();
        let tasks = load_tasks(&store, &id).unwrap();
        assert_eq!(tasks[0].status, "running");
        assert_eq!(tasks[1].status, "pending");
        assert_eq!(turn_task(&store, &tasks, "worker").unwrap().id, "first");
        assert!(record_turn(
            &store,
            &record,
            &member,
            "第一项的结论",
            Some((2, "turn")),
            "reply-one",
            false,
        ));
        let events = load_events(&store, &id, 0).unwrap();
        assert_eq!(events.last().unwrap().task_id.as_deref(), Some("first"));
        assert_eq!(
            notice::pending_notices(&id)[0].task_id.as_deref(),
            Some("first")
        );
        let card = record_approval_arrived(&store, "worker", &approval("waiting"))
            .unwrap()
            .unwrap();
        assert_eq!(card.task_id.as_deref(), Some("first"));
        task_delivered(&store, "other-worker", "q2").unwrap();
        assert_eq!(load_tasks(&store, &id).unwrap()[1].status, "pending");
        task_delivered(&store, "worker", "q2").unwrap();
        let tasks = load_tasks(&store, &id).unwrap();
        assert_eq!(turn_task(&store, &tasks, "worker").unwrap().id, "second");
        assert!(tasks[1].delivered_at > tasks[0].delivered_at);
        // 重試較早建立的任務後，以送達順序判斷，不再以建立或分派的順序判斷。
        store.0.lock().unwrap().execute("UPDATE team_tasks SET status = 'pending', queue_id = 'q3', delivered_at = NULL WHERE id = 'first'", []).unwrap();
        task_delivered(&store, "worker", "q1").unwrap();
        assert_eq!(load_tasks(&store, &id).unwrap()[0].status, "pending");
        task_delivered(&store, "worker", "q3").unwrap();
        assert_eq!(
            turn_task(&store, &load_tasks(&store, &id).unwrap(), "worker")
                .unwrap()
                .id,
            "first"
        );
        assert!(pause_ended_member_task(&store, &record, &member));
        assert_eq!(load_tasks(&store, &id).unwrap()[0].status, "blocked");
        assert_eq!(load_tasks(&store, &id).unwrap()[1].status, "running");
        notice::clear_notice_memory(&id);
    }

    #[test]
    fn a_denial_with_a_note_keeps_the_task_running_and_every_ending_closes_the_card() {
        let store = temp_store();
        insert_team(&store, &team("team-note")).unwrap();
        insert_member(
            &store,
            &sample_member("team-note", "s-1", "后端", "member", false, 1),
        )
        .unwrap();
        insert_task(&store, &task("team-note", "t-1", "s-1", "running")).unwrap();
        for id in ["ap-1", "ap-2", "ap-3", "ap-4", "ap-5"] {
            record_approval_arrived(&store, "s-1", &approval(id)).unwrap();
        }
        // 拒絕並說明：CLI 帶著說明接著做，任務不暫停、不寫「任务已暂停」，說明留在卡片上。
        let explained = Outcome::Decided {
            decision: crate::approvals::Decision::Deny,
            message: Some("先只跑单测".into()),
        };
        assert!(record_approval_resolved(&store, "ap-1", &explained).unwrap());
        assert_eq!(
            load_tasks(&store, "team-note").unwrap()[0].status,
            "running"
        );
        // 在終端裡選、請求失效、在網頁上改到終端選、送鍵逾時未確認，卡片都標成已處理且不誤暫停任務。
        assert!(record_approval_resolved(&store, "ap-2", &Outcome::Terminal).unwrap());
        assert!(record_approval_resolved(&store, "ap-3", &Outcome::Expired).unwrap());
        let terminal = Outcome::Decided {
            decision: crate::approvals::Decision::Terminal,
            message: None,
        };
        assert!(record_approval_resolved(&store, "ap-4", &terminal).unwrap());
        assert!(record_approval_resolved(&store, "ap-5", &Outcome::Uncertain).unwrap());
        assert_eq!(
            load_tasks(&store, "team-note").unwrap()[0].status,
            "running"
        );

        let events = load_events(&store, "team-note", 0).unwrap();
        let card = |id: &str| {
            events
                .iter()
                .find(|e| e.kind == "approval" && e.payload["approvalId"] == id)
                .unwrap()
                .payload
                .clone()
        };
        assert_eq!(card("ap-1")["decision"], "deny");
        assert_eq!(card("ap-1")["decisionMessage"], "先只跑单测");
        assert_eq!(card("ap-2")["decision"], "terminal");
        assert_eq!(card("ap-3")["decision"], "expired");
        assert_eq!(card("ap-4")["decision"], "terminal");
        assert_eq!(card("ap-5")["decision"], "uncertain");
        assert!(events.iter().all(|e| e.payload["resolved"] != false));
        let texts: Vec<&str> = events
            .iter()
            .filter(|e| e.kind == "system")
            .filter_map(|e| e.payload["text"].as_str())
            .collect();
        assert_eq!(
            texts,
            [
                "已拒绝权限请求并附上说明，成员将按说明继续处理",
                "已改为在终端中处理权限请求",
                "权限请求已失效",
                "已改为在终端中处理权限请求",
                "结果未确认，请在终端中查看",
            ]
        );
        assert!(!texts.iter().any(|text| text.contains("任务已暂停")));
    }

    #[test]
    fn approvals_of_other_sessions_do_not_wait_for_a_busy_team() {
        let store = Arc::new(temp_store());
        insert_team(&store, &team("team-busy")).unwrap();
        insert_team(&store, &team("team-free")).unwrap();
        insert_member(
            &store,
            &sample_member("team-busy", "s-busy", "甲", "member", false, 1),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-free", "s-free", "乙", "member", false, 1),
        )
        .unwrap();
        // 甲團隊正拿著鎖（例如合併中、啟動成員中）。
        let locks = team_locks("team-busy");
        let held = hold(&locks.write);
        let (done, finished) = std::sync::mpsc::channel();
        let worker = {
            let store = Arc::clone(&store);
            std::thread::spawn(move || {
                // 不是團隊成員的會話：直接返回。
                on_approval_arrived(&store, "s-nobody", &approval("ap-x"));
                on_approval_resolved(&store, "ap-x", &Outcome::Expired);
                // 別的團隊的成員：只拿自己團隊的鎖。
                on_approval_arrived(&store, "s-free", &approval("ap-free"));
                on_approval_resolved(&store, "ap-free", &Outcome::Terminal);
                done.send(()).unwrap();
            })
        };
        finished
            .recv_timeout(Duration::from_secs(5))
            .expect("不屬於這個團隊的審批不必等它的鎖");
        worker.join().unwrap();
        drop(held);
        let free = load_events(&store, "team-free", 0).unwrap();
        assert_eq!(free.len(), 2);
        assert_eq!(free[0].payload["decision"], "terminal");
        assert!(load_events(&store, "team-busy", 0).unwrap().is_empty());
        // 投影過的才收場：沒投影過的請求收場時什麼都不寫。
        on_approval_resolved(&store, "ap-free", &Outcome::Expired);
        assert_eq!(load_events(&store, "team-free", 0).unwrap().len(), 2);
    }

    #[test]
    fn a_completed_turn_without_native_attribution_still_requests_review() {
        let store = temp_store();
        let team = team("inferred-review");
        insert_team(&store, &team).unwrap();
        let member = sample_member(&team.id, "member", "开发", "member", false, 1);
        let task = task(&team.id, "current", &member.session_id, "running");
        insert_member(&store, &member).unwrap();
        insert_task(&store, &task).unwrap();
        // 和正式輪詢走同一個入口；沒有原生 reply_key 與 attempt 關聯。
        assert!(record_turn_with_work(
            &store,
            &team,
            &member,
            "已交付结果",
            None,
            "new-reply",
            false
        ));
        let batch = notice::preview_pending(&store, &team, "tap-code").unwrap();
        assert!(batch.text.contains("--status done"), "{}", batch.text);
        let payload = notice::notice_payload(&batch.shown, false);
        assert_eq!(payload["entries"][0]["taskId"], task.id);
        assert_eq!(payload["entries"][0]["progress"], false);
        assert!(payload["entries"][0]["attemptId"].is_null());
        let event = load_events(&store, &team.id, 0).unwrap().pop().unwrap();
        assert_eq!(event.payload["workKind"], "conclusion");
        notice::record_delivery(&store, &team.id, &payload);
        assert_eq!(notice::task_notice_state(&team.id, &task.id), (1, false));
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn opening_a_team_shows_the_latest_page_and_older_pages_follow() {
        let store = temp_store();
        insert_team(&store, &team("team-page")).unwrap();
        for n in 1..=250 {
            append_event(
                &store,
                "team-page",
                "system",
                None,
                None,
                json!({ "text": format!("第 {n} 条") }),
            )
            .unwrap();
        }
        let seqs = |page: &EventPage| page.events.iter().map(|e| e.seq).collect::<Vec<_>>();
        let latest = load_event_page(&store, "team-page", EventWindow::Latest, EVENT_PAGE).unwrap();
        assert_eq!(latest.events.len(), EVENT_PAGE);
        assert_eq!(latest.events.last().unwrap().payload["text"], "第 250 条");
        assert!(seqs(&latest).windows(2).all(|pair| pair[0] < pair[1]));
        assert!(latest.has_older && !latest.has_more);
        let first = latest.events[0].seq;
        let older =
            load_event_page(&store, "team-page", EventWindow::Before(first), EVENT_PAGE).unwrap();
        assert_eq!(older.events.len(), 50);
        assert_eq!(older.events[0].payload["text"], "第 1 条");
        assert_eq!(older.events.last().unwrap().seq + 1, first);
        assert!(!older.has_older);
        // 增量讀取拿滿一頁時說後面還有，接著讀到最後一筆。
        let start = older.events[0].seq;
        let after =
            load_event_page(&store, "team-page", EventWindow::After(start), EVENT_PAGE).unwrap();
        assert_eq!(after.events.len(), EVENT_PAGE);
        assert!(after.has_more);
        let rest = load_event_page(
            &store,
            "team-page",
            EventWindow::After(after.events.last().unwrap().seq),
            EVENT_PAGE,
        )
        .unwrap();
        assert_eq!(rest.events.len(), 49);
        assert!(!rest.has_more);
        assert_eq!(rest.events.last().unwrap().payload["text"], "第 250 条");
        // 查詢參數：有 afterSeq 時照它，否則 beforeSeq，都沒有是最新的一頁。
        let query = |after: Option<i64>, before: Option<i64>| DetailQuery {
            after_seq: after,
            before_seq: before,
            ..Default::default()
        };
        assert_eq!(EventWindow::of(&query(None, None)), EventWindow::Latest);
        assert_eq!(EventWindow::of(&query(Some(0), None)), EventWindow::Latest);
        assert_eq!(
            EventWindow::of(&query(Some(5), Some(9))),
            EventWindow::After(5)
        );
        assert_eq!(
            EventWindow::of(&query(None, Some(9))),
            EventWindow::Before(9)
        );
    }

    #[test]
    fn tasks_can_only_be_stopped_retried_or_reassigned_from_sensible_states() {
        for status in ["running", "waiting_approval", "pending"] {
            assert!(
                check_task_action(status, TaskAction::Stop).is_ok(),
                "{status}"
            );
        }
        for status in ["done", "blocked"] {
            assert!(
                check_task_action(status, TaskAction::Stop).is_err(),
                "{status}"
            );
        }
        for status in ["blocked", "pending"] {
            assert!(
                check_task_action(status, TaskAction::Retry).is_ok(),
                "{status}"
            );
        }
        for status in ["done", "running", "waiting_approval"] {
            assert!(
                check_task_action(status, TaskAction::Retry).is_err(),
                "{status}"
            );
        }
        assert!(check_task_action("blocked", TaskAction::Reassign).is_ok());
        assert!(check_task_action("running", TaskAction::Reassign).is_ok());
        assert_eq!(
            check_task_action("done", TaskAction::Retry)
                .unwrap_err()
                .to_string(),
            "任务已完成，无法重试"
        );

        // 已完成的任務停止時回錯，狀態不變、不寫恢復事件。
        let store = temp_store();
        insert_team(&store, &team("team-done")).unwrap();
        insert_task(&store, &task("team-done", "t-done", "s-1", "done")).unwrap();
        let error = mark_task_stopped(&store, "team-done", "t-done").unwrap_err();
        assert_eq!(error.to_string(), "任务已完成，无法停止");
        assert_eq!(load_tasks(&store, "team-done").unwrap()[0].status, "done");
        assert!(load_events(&store, "team-done", 0).unwrap().is_empty());
    }

    #[test]
    fn member_state_changes_are_noticed_between_polls() {
        let sid = format!("observe-{}", Uuid::new_v4());
        let idle = Observed {
            cli: CliState::Idle,
            ended: false,
            approvals: 0,
            queue: 0,
        };
        // 第一次看到：沒有變化可比。
        let (previous, idle_since) = observe_member(&sid, idle, 1000);
        assert_eq!(previous, idle);
        assert_eq!(idle_since, Some(1000));
        let busy = Observed {
            cli: CliState::Busy,
            ..idle
        };
        let (previous, idle_since) = observe_member(&sid, busy, 2000);
        assert_eq!(previous, idle);
        assert_eq!(idle_since, None);
        let (previous, _) = observe_member(&sid, busy, 3000);
        assert_eq!(previous, busy);
        // 排隊數、會話結束也算變化。
        let queued = Observed { queue: 1, ..busy };
        assert_ne!(observe_member(&sid, queued, 4000).0, queued);
        let ended = Observed {
            ended: true,
            ..queued
        };
        assert_ne!(observe_member(&sid, ended, 5000).0, ended);
        clear_turn_tracker(&sid);
    }

    pub(super) fn session_info(id: &str, replaces: Option<&str>, created_at: u64) -> SessionInfo {
        SessionInfo {
            context_window: None,
            id: id.into(),
            project_id: "p1".into(),
            title: "成员".into(),
            agent: "shell".into(),
            executable: "sh".into(),
            args: Vec::new(),
            created_at,
            status: "exited".into(),
            exit_code: Some(0),
            terminal_title: None,
            agent_session_id: None,
            replaces: replaces.map(str::to_string),
            worktree: None,
            directory: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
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
        }
    }

    struct CountingStatusParser {
        bytes: std::rc::Rc<std::cell::Cell<usize>>,
        prime: u64,
    }

    impl transcript::LineParser for CountingStatusParser {
        fn prime_bytes(&self) -> u64 {
            self.prime
        }

        fn parse_line(&mut self, raw: &[u8], out: &mut Vec<transcript::Event>) {
            self.bytes.set(self.bytes.get() + raw.len() + 1);
            let value: Value = serde_json::from_slice(raw).unwrap();
            let status = Status {
                model: value["model"].as_str().map(String::from),
                effort: value["effort"].as_str().map(String::from),
                ..Default::default()
            };
            if status != Status::default() {
                out.push(transcript::Event::Status(status));
            }
        }
    }

    fn counted_status_read(
        entry: &mut MemberStatus,
        path: &std::path::Path,
        prime: u64,
    ) -> (usize, Option<transcript::Window>) {
        let bytes = std::rc::Rc::new(std::cell::Cell::new(0));
        let mut window = None;
        entry
            .read_record(status_file(path.to_path_buf()), now(), |requested| {
                window = Some(requested);
                transcript::read_with(
                    path,
                    requested,
                    &transcript::Limits::default(),
                    CountingStatusParser {
                        bytes: bytes.clone(),
                        prime,
                    },
                )
            })
            .unwrap();
        (bytes.get(), window)
    }

    #[test]
    fn member_status_native_progress_uses_activity_and_ignores_status_updates() {
        use transcript::{Event, Page};
        let tmp = tempfile::NamedTempFile::new().unwrap();
        let mut status = MemberStatus::default();
        let mut read = |at, bytes: &str, events: Vec<Event>| {
            use std::io::Write;
            std::fs::OpenOptions::new()
                .append(true)
                .open(tmp.path())
                .unwrap()
                .write_all(bytes.as_bytes())
                .unwrap();
            let record = status_file(tmp.path().to_path_buf()).unwrap();
            let offset = record.len;
            status
                .read_record(Some(record), at, |_| {
                    Ok(Page {
                        start: 0,
                        cursor: offset,
                        size: offset,
                        reset: false,
                        more: false,
                        events,
                        offsets: Vec::new(),
                        rounds_before: None,
                    })
                })
                .unwrap();
            status.native_progress_at
        };
        let reply = |at| Event::Assistant {
            uuid: None,
            at,
            cwd: None,
            text: "回复".into(),
            model: None,
            fast: false,
            phase: None,
        };
        assert_eq!(read(1000, "a\n", vec![reply(None)]), None); // 舊檔尾無日期的回覆不當成新進展。
        assert_eq!(read(2000, "b\n", vec![reply(Some(1900))]), Some(1900));
        assert_eq!(
            read(3000, "c\n", vec![Event::Status(Status::default())]),
            Some(1900)
        );
        let turn = Event::Turn {
            at: None,
            ms: 10,
            messages: None,
            cost: None,
            tps: None,
            tokens: None,
        };
        assert_eq!(read(4000, "d\n", vec![turn]), Some(4000));
    }

    #[test]
    fn member_status_reads_only_appended_complete_lines_and_bounded_context() {
        use std::io::Write;
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("record.jsonl");
        let filler = format!("{{\"padding\":\"{}\"}}\n", "x".repeat(128));
        let initial = format!(
            "{}{{\"model\":\"first\",\"effort\":\"high\"}}\n",
            filler.repeat((transcript::WINDOW as usize / filler.len()) + 100)
        );
        std::fs::write(&path, initial).unwrap();
        let mut entry = MemberStatus::default();
        let (bytes, window) = counted_status_read(&mut entry, &path, 0);
        assert!(bytes > transcript::WINDOW as usize - filler.len());
        assert_eq!(window, Some(transcript::Window::Tail));
        let cursor = entry.cursor;
        assert_eq!(counted_status_read(&mut entry, &path, 0), (0, None));

        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        let partial = "{\"model\":\"second";
        file.write_all(partial.as_bytes()).unwrap();
        assert_eq!(
            counted_status_read(&mut entry, &path, 0),
            (0, Some(transcript::Window::After(cursor)))
        );
        assert_eq!(entry.cursor, cursor);
        assert_eq!(entry.recorded.model.as_deref(), Some("first"));
        file.write_all(b"\"}\n").unwrap();
        let (bytes, window) = counted_status_read(&mut entry, &path, 0);
        assert_eq!(window, Some(transcript::Window::After(cursor)));
        assert_eq!(bytes, partial.len() + 3);
        assert_eq!(entry.recorded.model.as_deref(), Some("second"));
        assert_eq!(entry.recorded.effort.as_deref(), Some("high"));

        let cursor = entry.cursor;
        let added = "{\"model\":\"third\"}\n";
        file.write_all(added.as_bytes()).unwrap();
        let (bytes, window) = counted_status_read(&mut entry, &path, 64);
        assert_eq!(window, Some(transcript::Window::After(cursor)));
        assert!(bytes > added.len());
        assert!(
            bytes <= added.len() + 64,
            "只補讀解析器指定的有界前文：{bytes}"
        );
        assert_eq!(entry.recorded.model.as_deref(), Some("third"));
    }

    #[test]
    fn member_status_reloads_truncated_and_replaced_files_without_old_fields() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("record.jsonl");
        std::fs::write(&path, "{\"model\":\"old\",\"effort\":\"high\"}\n").unwrap();
        let mut entry = MemberStatus::default();
        counted_status_read(&mut entry, &path, 0);
        std::fs::write(&path, "{\"model\":\"new\"}\n").unwrap();
        assert_eq!(
            counted_status_read(&mut entry, &path, 0).1,
            Some(transcript::Window::Tail)
        );
        assert_eq!(entry.recorded.model.as_deref(), Some("new"));
        assert!(entry.recorded.effort.is_none());
        #[cfg(unix)]
        {
            let replacement = directory.path().join("next.jsonl");
            std::fs::write(
                &replacement,
                "{\"effort\":\"low\",\"padding\":\"a different file that is longer\"}\n",
            )
            .unwrap();
            std::fs::rename(&replacement, &path).unwrap();
            assert_eq!(
                counted_status_read(&mut entry, &path, 0).1,
                Some(transcript::Window::Tail)
            );
            assert!(entry.recorded.model.is_none());
            assert_eq!(entry.recorded.effort.as_deref(), Some("low"));
        }
        std::fs::remove_file(&path).unwrap();
        assert_eq!(counted_status_read(&mut entry, &path, 0), (0, None));
        assert_eq!(entry.recorded, Status::default());
        assert_eq!(entry.cursor, 0);
    }

    #[test]
    fn member_status_caches_location_and_clears_previous_conversation() {
        use std::cell::Cell;
        let cwd_queries = Cell::new(0);
        let finds = Cell::new(0);
        let mut info = session_info("one", None, 1);
        info.agent_session_id = Some("conversation-one".into());
        let mut entry = MemberStatus::default();
        let locate = |entry: &mut MemberStatus, info: &SessionInfo, revision: u64, at: u64| {
            entry
                .locate(
                    StatusSource::of(info, None, revision),
                    at,
                    || {
                        cwd_queries.set(cwd_queries.get() + 1);
                        Ok(info.directory.clone().or_else(|| Some("/project".into())))
                    },
                    |conversation, _| {
                        finds.set(finds.get() + 1);
                        Some(std::path::PathBuf::from(format!("/{conversation}.jsonl")))
                    },
                )
                .unwrap();
        };
        for second in 0..10 {
            locate(&mut entry, &info, 1, second * 1_000);
        }
        assert_eq!((cwd_queries.get(), finds.get()), (1, 1));
        entry.recorded = Status {
            model: Some("old".into()),
            effort: Some("high".into()),
            ..Default::default()
        };
        entry.cursor = 123;
        info.agent_session_id = Some("conversation-two".into());
        locate(&mut entry, &info, 1, 10_000);
        assert_eq!(entry.recorded, Status::default());
        assert_eq!(entry.cursor, 0);
        assert_eq!(
            entry.path.as_deref(),
            Some(std::path::Path::new("/conversation-two.jsonl"))
        );
        assert_eq!((cwd_queries.get(), finds.get()), (2, 2));
        info.directory = Some("/other".into());
        locate(&mut entry, &info, 1, 11_000);
        assert_eq!(entry.cwd.as_deref(), Some("/other"));
        info.id = "two".into();
        locate(&mut entry, &info, 1, 12_000);
        assert_eq!((cwd_queries.get(), finds.get()), (4, 4));
        // 明確工作目錄不受其他專案的更動影響；依專案目錄定位的才重新查清單。
        locate(&mut entry, &info, 2, 13_000);
        assert_eq!((cwd_queries.get(), finds.get()), (4, 4));
        info.directory = None;
        locate(&mut entry, &info, 2, 14_000);
        locate(&mut entry, &info, 3, 15_000);
        assert_eq!((cwd_queries.get(), finds.get()), (6, 6));

        let mut missing = MemberStatus::default();
        let missing_finds = Cell::new(0);
        for at in [0, 1_000, 2_000, 4_999, 5_000] {
            missing
                .locate(
                    StatusSource::of(&info, None, 3),
                    at,
                    || Ok(Some("/project".into())),
                    |_, _| {
                        missing_finds.set(missing_finds.get() + 1);
                        (at == 5_000).then(|| std::path::PathBuf::from("/new.jsonl"))
                    },
                )
                .unwrap();
        }
        assert_eq!(missing_finds.get(), 2);
        assert_eq!(
            missing.path.as_deref(),
            Some(std::path::Path::new("/new.jsonl"))
        );
    }

    #[test]
    #[ignore = "手動量測三名成員的輪詢耗時"]
    fn member_status_polling_benchmark() {
        use std::io::Write;
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        std::fs::create_dir_all(&app).unwrap();
        let project = store.add_project("量测", app.to_str().unwrap()).unwrap();
        let native = Arc::new(crate::native::Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        ));
        let sessions = Manager::new(
            directory.path().join("replay"),
            store.clone(),
            native.clone(),
        );
        let folder = native
            .projects_dir()
            .join(crate::native::encode_cwd(&project.path));
        std::fs::create_dir_all(&folder).unwrap();
        let filler = format!(
            "{{\"type\":\"padding\",\"text\":\"{}\"}}\n",
            "x".repeat(128)
        );
        let line = |tokens| {
            format!(
                "{}\n",
                json!({"type":"assistant", "message":{"model":"benchmark-model", "content":[], "usage":{"input_tokens":tokens}}})
            )
        };
        let mut members = Vec::new();
        for _ in 0..3 {
            let mut info = session_info(&Uuid::new_v4().to_string(), None, now());
            info.agent = "claude".into();
            info.project_id = project.id.clone();
            info.agent_session_id = Some(Uuid::new_v4().to_string());
            let path = folder.join(format!(
                "{}.jsonl",
                info.agent_session_id.as_deref().unwrap()
            ));
            std::fs::write(
                &path,
                format!(
                    "{}{}",
                    filler.repeat(transcript::WINDOW as usize / filler.len() + 100),
                    line(1)
                ),
            )
            .unwrap();
            store.save_session(&info).unwrap();
            refresh_member_status(&sessions, &store, &info.id, now());
            members.push((info.id, path));
        }
        let mut before = Duration::ZERO;
        let mut after = Duration::ZERO;
        let rounds = 30;
        for round in 0..rounds {
            for (_, path) in &members {
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(path)
                    .unwrap()
                    .write_all(line(round + 2).as_bytes())
                    .unwrap();
            }
            // 改前的昂貴路徑：每位成員重查專案與紀錄位置，重新解析整個檔尾。
            let started = std::time::Instant::now();
            for (id, _) in &members {
                let info = store.session(id).unwrap();
                let harness = native.harness(&info.agent).unwrap();
                let cwd = crate::worktree::cli_dir(&info, &store.projects().unwrap());
                let path = harness
                    .find(info.agent_session_id.as_deref().unwrap(), cwd.as_deref())
                    .unwrap();
                let page = transcript::read_with(
                    &path,
                    transcript::Window::Tail,
                    &transcript::Limits::default(),
                    harness.parser(cwd),
                )
                .unwrap();
                let mut status = Status::default();
                for event in page.events {
                    if let transcript::Event::Status(next) = event {
                        status.overlay(next);
                    }
                }
                std::hint::black_box(status);
            }
            before += started.elapsed();
            let started = std::time::Instant::now();
            for (id, _) in &members {
                refresh_member_status(&sessions, &store, id, now());
            }
            after += started.elapsed();
            for (id, _) in &members {
                assert_eq!(
                    member_cli_status(id).unwrap().context_tokens,
                    Some((round + 2) as u64)
                );
            }
        }
        println!("三名成員，每次各新增 {} bytes，平均 {} 次輪詢：改前 {:.3} ms，改後 {:.3} ms；改前每次約 {} bytes 檔尾，改後 {} bytes 新增紀錄（本解析器不補讀前文）", line(2).len(), rounds, before.as_secs_f64() * 1000.0 / rounds as f64, after.as_secs_f64() * 1000.0 / rounds as f64, transcript::WINDOW * 3, line(2).len() * 3);
        let mut cache = MEMBER_STATUS.lock().unwrap();
        for (id, _) in members {
            cache.remove(&id);
        }
    }

    #[test]
    fn agy_member_context_window_comes_from_statusline_and_keeps_same_model_window_when_stale() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        std::fs::create_dir_all(&app).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let native = Arc::new(
            crate::native::Native::new(
                directory.path().join("claude"),
                directory.path().join("codex"),
            )
            .with_agy_dir(directory.path().join("agy")),
        );
        let sessions = Manager::new(
            directory.path().join("replay"),
            store.clone(),
            native.clone(),
        );
        let sid = Uuid::new_v4().to_string();
        let conversation = Uuid::new_v4().to_string();
        let base_at = 2_000_000_000_000_u64;
        let mut info = session_info(&sid, None, base_at);
        info.agent = "agy".into();
        info.project_id = project.id.clone();
        info.agent_session_id = Some(conversation.clone());
        store.save_session(&info).unwrap();

        let record = directory
            .path()
            .join("agy/brain")
            .join(&conversation)
            .join(".system_generated/logs/transcript_full.jsonl");
        std::fs::create_dir_all(record.parent().unwrap()).unwrap();
        std::fs::write(
            &record,
            format!(
                "{}\n",
                json!({
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": "2026-12-03T09:00:00Z",
                    "model": "gemini-4-neon-high",
                    "input_tokens": 10_000,
                    "cache_read_tokens": 500,
                    "output_tokens": 200,
                    "content": "完成檢查。"
                })
            ),
        )
        .unwrap();

        let line_dir = sessions.statusline_dir().unwrap();
        std::fs::create_dir_all(&line_dir).unwrap();
        let line_path = line_dir.join(format!("{sid}.json"));
        let mut line = crate::harness::agy::statusline::pick(&json!({
            "product": "antigravity",
            "conversation_id": conversation,
            "agent_state": "idle",
            "cycle_mode": "auto",
            "model": {
                "id": "Gemini 4 Neon (High)",
                "display_name": "Gemini 4 Neon (High)",
                "effort": "high"
            },
            "context_window": {
                "total_input_tokens": 460_522,
                "context_window_size": 1_048_576,
                "current_usage": {
                    "input_tokens": 2_411,
                    "cache_read_input_tokens": 434_814,
                    "cache_creation_input_tokens": 0,
                    "output_tokens": 3_047
                }
            },
            "quota": {
                "gemini-5h": { "remaining_fraction": 0.75, "reset_in_seconds": 1800 }
            }
        }));
        line["at"] = json!(base_at);
        std::fs::write(&line_path, line.to_string()).unwrap();

        // 一小時內：模型、用量、視窗大小與額度都來自 statusLine。
        assert!(refresh_member_status(
            &sessions,
            &store,
            &sid,
            base_at + 10_000
        ));
        let fresh = member_cli_status(&sid).unwrap();
        assert_eq!(fresh.context_window, Some(1_048_576));
        assert_eq!(fresh.context_tokens, Some(460_522));
        assert_eq!(fresh.model.as_deref(), Some("Gemini 4 Neon (High)"));
        assert_eq!(fresh.model_name.as_deref(), Some("Gemini 4 Neon (High)"));
        assert_eq!(fresh.effort.as_deref(), Some("high"));
        assert_eq!(fresh.permission_mode.as_deref(), Some("auto"));
        assert_eq!(fresh.limits.as_ref().map(Vec::len), Some(1));

        // 超過一小時：同模型（slug 對標籤）仍沿用 1M 視窗，其餘用量與額度回到紀錄值。
        assert!(refresh_member_status(
            &sessions,
            &store,
            &sid,
            base_at + 3_600_001
        ));
        let stale_same = member_cli_status(&sid).unwrap();
        assert_eq!(stale_same.context_window, Some(1_048_576));
        assert_eq!(stale_same.context_tokens, Some(10_700));
        assert_eq!(stale_same.model.as_deref(), Some("gemini-4-neon-high"));
        assert!(stale_same.limits.is_none());

        // 過期 statusLine 是不同模型時不沿用視窗大小。
        line["model"]["id"] = json!("Gemini 4 Carbon (High)");
        line["model"]["display_name"] = json!("Gemini 4 Carbon (High)");
        std::fs::write(&line_path, line.to_string()).unwrap();
        assert!(refresh_member_status(
            &sessions,
            &store,
            &sid,
            base_at + 3_600_002
        ));
        let stale_other = member_cli_status(&sid).unwrap();
        assert_eq!(stale_other.context_window, None);
        assert_eq!(stale_other.context_tokens, Some(10_700));

        // 同模型比對規則：Claude Code 帶 `[1m]` 後綴也視為同一模型。
        assert!(same_status_model("claude-opus-5-5", "claude-opus-5-5[1m]"));
        assert!(same_status_model(
            "gemini-4-neon-high",
            "Gemini 4 Neon (High)"
        ));
        assert!(!same_status_model(
            "gemini-4-neon-high",
            "Gemini 4 Neon (Medium)"
        ));

        MEMBER_STATUS.lock().unwrap().remove(&sid);
    }

    #[test]
    fn codex_member_context_window_comes_from_rollout_records() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        std::fs::create_dir_all(&app).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let native = Arc::new(crate::native::Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        ));
        let sessions = Manager::new(
            directory.path().join("replay"),
            store.clone(),
            native.clone(),
        );
        let sid = Uuid::new_v4().to_string();
        let conversation = "01a23b4e-07f2-7e23-a522-4dc8663d56fd";
        let base_at = 2_000_000_000_000_u64;
        let mut info = session_info(&sid, None, base_at);
        info.agent = "codex".into();
        info.project_id = project.id.clone();
        info.agent_session_id = Some(conversation.into());
        store.save_session(&info).unwrap();

        let rollout = directory
            .path()
            .join("codex/sessions/2026/12/03")
            .join(format!("rollout-2026-12-03T09-48-19-{conversation}.jsonl"));
        std::fs::create_dir_all(rollout.parent().unwrap()).unwrap();
        let lines = [
            json!({
                "timestamp": "2026-12-03T09:48:19.000Z",
                "type": "turn_context",
                "payload": { "model": "gpt-5.4", "effort": "high" }
            }),
            json!({
                "timestamp": "2026-12-03T09:48:19.100Z",
                "type": "event_msg",
                "payload": { "type": "task_started", "model_context_window": 258_400 }
            }),
            json!({
                "timestamp": "2026-12-03T09:48:25.000Z",
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": { "input_tokens": 42_000, "output_tokens": 800 },
                        "last_token_usage": {
                            "input_tokens": 42_000,
                            "cached_input_tokens": 30_000,
                            "output_tokens": 800
                        },
                        "model_context_window": 997_500
                    }
                }
            }),
        ];
        std::fs::write(
            &rollout,
            lines
                .iter()
                .map(|line| format!("{line}\n"))
                .collect::<String>(),
        )
        .unwrap();

        assert!(refresh_member_status(
            &sessions,
            &store,
            &sid,
            base_at + 10_000
        ));
        let status = member_cli_status(&sid).unwrap();
        assert_eq!(status.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(status.context_window, Some(997_500));
        assert_eq!(status.context_tokens, Some(42_000));

        MEMBER_STATUS.lock().unwrap().remove(&sid);
    }

    #[test]
    fn a_replacing_session_takes_the_members_place_and_its_team_env() {
        let store = temp_store();
        insert_team(&store, &team("team-adopt")).unwrap();
        insert_member(
            &store,
            &sample_member("team-adopt", "s-old", "Leader", "leader", false, 0),
        )
        .unwrap();
        insert_task(&store, &task("team-adopt", "t-1", "s-old", "running")).unwrap();
        append_event(
            &store,
            "team-adopt",
            "member_update",
            Some("s-old"),
            Some("t-1"),
            json!({ "text": "进行中" }),
        )
        .unwrap();
        // 接替成員會話的新會話帶著團隊的環境變數；不是成員的會話沒有。
        assert_eq!(
            replacement_env(&store, "s-old"),
            vec![
                ("TAP_CODE_TEAM_ID".to_string(), "team-adopt".to_string()),
                ("TAP_CODE_TEAM_ROLE".to_string(), "leader".to_string()),
            ]
        );
        assert!(replacement_env(&store, "s-other").is_empty());
        let before = revision();
        adopt_replacement(&store, "s-old", "s-new");
        assert!(revision() > before);
        assert_eq!(
            load_members(&store, "team-adopt").unwrap()[0].session_id,
            "s-new"
        );
        assert_eq!(
            load_tasks(&store, "team-adopt").unwrap()[0]
                .assignee_session_id
                .as_deref(),
            Some("s-new")
        );
        assert_eq!(
            load_events(&store, "team-adopt", 0).unwrap()[0]
                .session_id
                .as_deref(),
            Some("s-new")
        );
        // 不是成員的會話被接替時什麼都不改。
        adopt_replacement(&store, "s-other", "s-other-2");
        assert_eq!(
            load_members(&store, "team-adopt").unwrap()[0].session_id,
            "s-new"
        );

        // 沿著 replaces 找到最新接替的會話（之前就恢復過幾次的舊資料）。
        store.save_session(&session_info("a", None, 1)).unwrap();
        store
            .save_session(&session_info("b", Some("a"), 2))
            .unwrap();
        store
            .save_session(&session_info("c", Some("b"), 3))
            .unwrap();
        assert_eq!(latest_replacement(&store, "a").unwrap().id, "c");
        assert_eq!(latest_replacement(&store, "b").unwrap().id, "c");
        assert!(latest_replacement(&store, "c").is_none());
    }

    #[test]
    fn detect_file_overlaps_identifies_shared_paths_across_members() {
        let entries = vec![
            (
                "s1".into(),
                "前端主力".into(),
                "tap/fe".into(),
                vec!["app/lib/a.dart".into(), "shared/schema.json".into()],
            ),
            (
                "s2".into(),
                "后端主力".into(),
                "tap/be".into(),
                vec!["server/src/teams.rs".into(), "shared/schema.json".into()],
            ),
        ];
        let conflicts = detect_file_overlaps(&entries);
        assert_eq!(conflicts.len(), 1);
        assert_eq!(conflicts[0].file, "shared/schema.json");
        assert_eq!(conflicts[0].members.len(), 2);
    }

    #[test]
    fn clip_turn_summary_trims_and_caps_long_output() {
        assert_eq!(
            clip_turn_summary("\n  第一行 \n\n  第二行  \n", 100),
            "第一行\n第二行"
        );
        assert_eq!(clip_turn_summary("abcdef", 4), "abcd…");
    }

    #[test]
    fn resolve_member_by_target_matches_name_or_session_id() {
        let members = vec![
            sample_member("t", "s-fe", "Frontend", "member", true, 1),
            sample_member("t", "s-be", "后端主力", "member", true, 2),
        ];
        let before = crate::lang_convert::test_engine_lookups();
        assert_eq!(
            resolve_member_by_target(&members, "frontend").map(|m| m.session_id.as_str()),
            Ok("s-fe")
        );
        assert_eq!(
            resolve_member_by_target(&members, "s-be").map(|m| m.display_name.as_str()),
            Ok("后端主力")
        );
        // 插件停用（未傳入轉換設定）時，即使打錯字或輸入繁體別寫也不會載入語言轉換引擎。
        assert_eq!(
            resolve_member_by_target(&members, "不存在"),
            Err(MemberLookupError::NotFound)
        );
        assert_eq!(
            resolve_member_by_target(&members, "後端主力"),
            Err(MemberLookupError::NotFound)
        );
        assert_eq!(
            crate::lang_convert::test_engine_lookups(),
            before,
            "插件停用時成員查找不得觸碰語言轉換引擎"
        );

        // 插件啟用時：精確命中仍不觸碰引擎，比不到時才走簡繁等價。
        let everyday = crate::lang_convert::LangConvertConfig::everyday();
        assert_eq!(
            resolve_member_by_target_with(&members, "后端主力", Some(&everyday))
                .map(|m| m.session_id.as_str()),
            Ok("s-be")
        );
        assert_eq!(crate::lang_convert::test_engine_lookups(), before);
        assert_eq!(
            resolve_member_by_target_with(&members, "後端主力", Some(&everyday))
                .map(|m| m.session_id.as_str()),
            Ok("s-be")
        );
        assert!(crate::lang_convert::test_engine_lookups() > before);
    }

    #[test]
    fn resolve_member_by_target_supports_formal_personal_and_rejects_ambiguity() {
        let members = vec![
            sample_member("t", "s-bg", "后台开发", "member", true, 1),
            sample_member("t", "s-srv", "服务器组", "member", true, 2),
            sample_member("t", "s-info", "信息组", "member", true, 3),
            sample_member("t", "s-news", "资讯组", "member", true, 4),
            sample_member("t", "s-qual1", "品质组", "member", true, 5),
            sample_member("t", "s-qual2", "质量组", "member", true, 6),
        ];
        let mut settings = crate::lang_convert::LangConvertSettings {
            style: crate::lang_convert::ZhTwStyle::Formal,
            ..Default::default()
        };
        settings
            .personal
            .insert("服务器".to_string(), "主機".to_string());
        let cfg = crate::lang_convert::LangConvertConfig::from_settings(&settings);

        // 精確比對永遠優先，即使另一位成員簡繁等價相同也不構成歧義。
        assert_eq!(
            resolve_member_by_target_with(&members, "信息组", Some(&cfg))
                .map(|m| m.session_id.as_str()),
            Ok("s-info")
        );
        // 正式寫法「後臺開發」與個人詞庫「主機組」皆可匹配，且日常繁體「後台開發」亦能退回命中。
        assert_eq!(
            resolve_member_by_target_with(&members, "後臺開發", Some(&cfg))
                .map(|m| m.session_id.as_str()),
            Ok("s-bg")
        );
        assert_eq!(
            resolve_member_by_target_with(&members, "後台開發", Some(&cfg))
                .map(|m| m.session_id.as_str()),
            Ok("s-bg")
        );
        assert_eq!(
            resolve_member_by_target_with(&members, "主機組", Some(&cfg))
                .map(|m| m.session_id.as_str()),
            Ok("s-srv")
        );
        // 簡繁等價命中兩位以上時回錯並列出候選，不默默取第一位。
        let info_err = resolve_member_by_target_with(&members, "資訊組", Some(&cfg)).unwrap_err();
        assert_eq!(
            info_err,
            MemberLookupError::Ambiguous(vec!["信息组".into(), "资讯组".into()])
        );
        let msg = info_err.into_error("資訊組", true).to_string();
        assert!(msg.contains("信息组") && msg.contains("资讯组"), "{msg}");

        let qual_err = resolve_member_by_target_with(&members, "品質組", Some(&cfg)).unwrap_err();
        assert_eq!(
            qual_err,
            MemberLookupError::Ambiguous(vec!["品质组".into(), "质量组".into()])
        );
    }

    #[test]
    fn stop_task_marks_blocked_and_records_recovery() {
        let store = temp_store();
        insert_team(
            &store,
            &TeamRecord {
                id: "team-stop".into(),
                name: "停止测试组".into(),
                project_id: "p1".into(),
                auto_worktree: false,
                idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
                notify_leader: true,
                require_plan_approval: false,
                rework_limit: DEFAULT_REWORK_LIMIT,
                watchdog_profile: Default::default(),
                status: "active".into(),
                created_at: 1000,
                updated_at: 1000,
            },
        )
        .unwrap();
        insert_task(
            &store,
            &TeamTask {
                delivered_at: None,
                finished_at: None,
                id: "tk-1".into(),
                team_id: "team-stop".into(),
                code: "T01".into(),
                assignee_session_id: Some("s-1".into()),
                title: "跑全量基准测试".into(),
                prompt: None,
                status: "running".into(),
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: 1001,
                updated_at: 1001,
            },
        )
        .unwrap();

        let stopped = mark_task_stopped(&store, "team-stop", "tk-1")
            .unwrap()
            .expect("應成功標記停止");
        assert_eq!(stopped.status, "blocked");
        let events = load_events(&store, "team-stop", 0).unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, "recovery");
        assert_eq!(events[0].task_id.as_deref(), Some("tk-1"));
    }

    #[test]
    fn member_session_name_uses_team_dash_role_format() {
        assert_eq!(
            member_session_name("HOH开发组", "Leader"),
            "HOH开发组-Leader"
        );
        assert_eq!(
            member_session_name("核心开发组", "后端主力"),
            "核心开发组-后端主力"
        );
    }

    #[test]
    fn lazy_launch_pending_replacement_and_sleep_roundtrip() {
        let store = temp_store();
        let team = TeamRecord {
            id: "team-lazy".into(),
            name: "懒加载组".into(),
            project_id: "p1".into(),
            auto_worktree: true,
            idle_sleep_minutes: 15,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 1000,
            updated_at: 1000,
        };
        insert_team(&store, &team).unwrap();
        let pending = new_pending_session_id();
        assert!(is_pending_session(&pending));
        let mut member = sample_member("team-lazy", &pending, "Leader", "leader", false, 0);
        member.agent = "codex".into();
        member.args = vec!["--model".into(), "o3".into()];
        member.profile = Some("fast".into());
        insert_member(&store, &member).unwrap();

        insert_task(
            &store,
            &TeamTask {
                delivered_at: None,
                finished_at: None,
                id: "tk-lazy".into(),
                team_id: "team-lazy".into(),
                code: "T01".into(),
                assignee_session_id: Some(pending.clone()),
                title: "首个需求".into(),
                prompt: None,
                status: "running".into(),
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: 1001,
                updated_at: 1001,
            },
        )
        .unwrap();
        append_event(
            &store,
            "team-lazy",
            "system",
            Some(&pending),
            Some("tk-lazy"),
            json!({"text": "待启动"}),
        )
        .unwrap();

        // 首次啟動後替換佔位 ID：成員、任務與事件皆同步切換為真實會話 ID。
        replace_member_session(&store, "team-lazy", &pending, "real-session-1").unwrap();
        let loaded = load_members(&store, "team-lazy").unwrap();
        assert_eq!(loaded[0].session_id, "real-session-1");
        assert_eq!(loaded[0].agent, "codex");
        assert_eq!(loaded[0].args, vec!["--model", "o3"]);
        assert_eq!(loaded[0].profile.as_deref(), Some("fast"));
        assert_eq!(loaded[0].sleeping_at, None);
        assert_eq!(
            load_tasks(&store, "team-lazy").unwrap()[0]
                .assignee_session_id
                .as_deref(),
            Some("real-session-1")
        );
        assert_eq!(
            load_events(&store, "team-lazy", 0).unwrap()[0]
                .session_id
                .as_deref(),
            Some("real-session-1")
        );

        // 休眠標記寫入與恢復清除。
        set_member_sleeping(&store, "team-lazy", "real-session-1", Some(5000)).unwrap();
        assert_eq!(
            load_members(&store, "team-lazy").unwrap()[0].sleeping_at,
            Some(5000)
        );
        replace_member_session(&store, "team-lazy", "real-session-1", "real-session-2").unwrap();
        let after_resume = load_members(&store, "team-lazy").unwrap();
        assert_eq!(after_resume[0].session_id, "real-session-2");
        assert_eq!(after_resume[0].sleeping_at, None);
    }

    #[test]
    fn approval_cards_carry_questions_the_drive_flag_and_the_detail_kind() {
        let store = temp_store();
        insert_team(&store, &team("team-ask")).unwrap();
        insert_member(
            &store,
            &sample_member("team-ask", "s-1", "后端", "member", false, 1),
        )
        .unwrap();
        // 一般的權限請求：帶詳情的寫法，不是在終端裡替你選的。
        let mut command = approval("ap-cmd");
        command.detail = Some("npm run build -- --prod".into());
        command.detail_kind = Some(crate::approvals::DetailKind::Command);
        let card = record_approval_arrived(&store, "s-1", &command)
            .unwrap()
            .unwrap()
            .payload;
        assert_eq!(card["detailKind"], "command");
        assert_eq!(card["drive"], false);
        assert_eq!(card["questions"], json!([]));
        assert_eq!(card["text"], "请求批准 Bash：npm run build");

        // 提問：照 `/sessions` 給的格式帶題目與選項；Codex 的提問要在終端裡替你選（drive）。
        let mut ask = approval("ap-ask");
        ask.tool = "request_user_input".into();
        ask.questions = vec![crate::approvals::Question {
            other: None,
            question: "先做哪一部分？".into(),
            header: "顺序".into(),
            multi_select: false,
            options: vec![
                crate::approvals::Choice {
                    label: "接口".into(),
                    description: Some("先补齐后端".into()),
                },
                crate::approvals::Choice {
                    label: "页面".into(),
                    description: None,
                },
            ],
        }];
        ask.drive = true;
        let card = record_approval_arrived(&store, "s-1", &ask)
            .unwrap()
            .unwrap()
            .payload;
        assert_eq!(card["drive"], true);
        assert!(card.get("detailKind").is_none());
        assert_eq!(card["text"], "提出问题：先做哪一部分？");
        assert_eq!(
            card["questions"],
            json!([{
                "question": "先做哪一部分？",
                "header": "顺序",
                "multiSelect": false,
                "options": [
                    { "label": "接口", "description": "先补齐后端" },
                    { "label": "页面" },
                ],
            }])
        );
        // 允許寫「已允许」，跟審批卡上的按鈕一樣。
        let allow = Outcome::Decided {
            decision: crate::approvals::Decision::Allow,
            message: None,
        };
        assert!(record_approval_resolved(&store, "ap-cmd", &allow).unwrap());
        let events = load_events(&store, "team-ask", 0).unwrap();
        assert_eq!(events.last().unwrap().payload["text"], "已允许");
    }

    #[test]
    fn errors_show_the_whole_cause_and_storage_failures_are_server_errors() {
        // with_context 的說明不蓋掉真正的原因。
        let error = Err::<(), _>(anyhow::anyhow!("会话进程已结束"))
            .context("恢复成员「后端」的会话失败")
            .unwrap_err();
        assert_eq!(
            describe(&error),
            "恢复成员「后端」的会话失败：会话进程已结束"
        );
        let reply = api_error(error);
        assert_eq!(reply.0, StatusCode::BAD_REQUEST);
        assert_eq!(reply.1, "恢复成员「后端」的会话失败：会话进程已结束");
        // 外層已經寫進原因的不重複。
        let inner = anyhow::anyhow!("队列已满");
        let error = Err::<(), _>(inner)
            .context("任务未能派发给成员：队列已满")
            .unwrap_err();
        assert_eq!(describe(&error), "任务未能派发给成员：队列已满");
        // 讀寫資料庫失敗是伺服器的問題：回 500（照 5xx 記進日誌）。
        let store = temp_store();
        let failed = store
            .0
            .lock()
            .unwrap()
            .execute("UPDATE no_such_table SET x = 1", [])
            .map_err(anyhow::Error::from)
            .context("读取团队失败")
            .unwrap_err();
        assert!(internal(&failed));
        let reply = api_error(failed);
        assert_eq!(reply.0, StatusCode::INTERNAL_SERVER_ERROR);
        assert!(
            reply.1.starts_with("团队数据读写失败：读取团队失败："),
            "{}",
            reply.1
        );
        assert!(!internal(&anyhow::anyhow!("成员不在团队中")));
    }

    #[test]
    fn the_created_line_reads_as_one_sentence() {
        assert_eq!(
            created_text("核心开发组", 3, false, 10),
            "已创建团队「核心开发组」，共 3 名成员；成员在收到消息或任务时启动；统筹以外的成员空闲 10 分钟后自动休眠"
        );
        assert_eq!(
            created_text("调研组", 2, true, 0),
            "已创建团队「调研组」，共 2 名成员；当前项目不是 Git 仓库或没有提交，成员共用项目目录；成员在收到消息或任务时启动"
        );
    }

    #[test]
    fn should_auto_sleep_respects_threshold_and_recent_activity() {
        let ten_min = 10 * 60_000;
        // 關閉（0）永不自動休眠
        assert!(!should_auto_sleep(0, 1_000_000, Some(0), 0, 0));
        // 尚未進入空閒態不休眠
        assert!(!should_auto_sleep(10, ten_min + 5000, None, 0, 0));
        // 空閒時間尚未滿 10 分鐘不休眠
        assert!(!should_auto_sleep(10, ten_min - 1, Some(0), 0, 0));
        // 剛有新輸入或輸出會延後休眠計時
        assert!(!should_auto_sleep(10, ten_min + 1000, Some(0), 5000, 0));
        assert!(!should_auto_sleep(10, ten_min + 1000, Some(0), 0, 5000));
        // 空閒與最後輸出皆滿 10 分鐘則觸發自動休眠
        assert!(should_auto_sleep(10, ten_min + 5000, Some(0), 1000, 4000));
        assert_eq!(clamp_idle_sleep(0), 0);
        assert_eq!(
            clamp_idle_sleep(DEFAULT_IDLE_SLEEP_MINUTES),
            DEFAULT_IDLE_SLEEP_MINUTES
        );
        assert_eq!(clamp_idle_sleep(9999), MAX_IDLE_SLEEP_MINUTES);
    }

    #[test]
    fn the_caller_is_found_through_its_parents_or_its_terminal_session() {
        let owners: HashMap<u32, String> =
            [(100, "leader".to_string()), (200, "member".to_string())].into();
        // 程序 → (父程序, 終端工作階段)
        let tree: HashMap<u32, (u32, u32)> = [
            (101, (100, 100)), // 統籌的殼層
            (102, (101, 100)), // 殼層開的 tap-code-server
            (301, (1, 200)),   // 成員在背景開、父程序已結束的程式
            (401, (400, 401)), // 不屬於任何會話
            (400, (1, 400)),
            (500, (500, 500)), // 自己是自己的父程序：不無限循環
        ]
        .into();
        let lookup = |pid: u32| tree.get(&pid).copied();
        assert_eq!(owner_of(102, &owners, lookup).as_deref(), Some("leader"));
        assert_eq!(owner_of(100, &owners, lookup).as_deref(), Some("leader"));
        assert_eq!(owner_of(301, &owners, lookup).as_deref(), Some("member"));
        assert_eq!(owner_of(401, &owners, lookup), None);
        assert_eq!(owner_of(500, &owners, lookup), None);
        // 讀不到的程序（已結束）不算任何會話。
        assert_eq!(owner_of(999, &owners, lookup), None);
    }

    #[test]
    fn only_members_of_an_active_team_may_coordinate_it() {
        let store = temp_store();
        insert_team(&store, &team("team-a")).unwrap();
        insert_team(&store, &team("team-b")).unwrap();
        insert_member(
            &store,
            &sample_member("team-a", "s-lead", "统筹", "leader", false, 0),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-a", "s-dev", "前端", "member", false, 1),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-b", "s-other", "统筹", "leader", false, 0),
        )
        .unwrap();

        let (found, me) = resolve_caller(&store, "s-dev", None).unwrap();
        assert_eq!((found.id.as_str(), me.role.as_str()), ("team-a", "member"));
        let (found, _) = resolve_caller(&store, "s-lead", Some("team-a")).unwrap();
        assert_eq!(found.id, "team-a");
        // 別的團隊的成員指定這個團隊：拒絕。
        let error = resolve_caller(&store, "s-other", Some("team-a")).unwrap_err();
        assert!(error.to_string().contains("不是该团队的成员"), "{error}");
        // 不在任何團隊的會話：拒絕。
        let error = resolve_caller(&store, "s-nobody", None).unwrap_err();
        assert!(error.to_string().contains("不是任何进行中团队"), "{error}");
        // 同時在兩個團隊：要指定。
        insert_member(
            &store,
            &sample_member("team-b", "s-dev", "前端", "member", false, 1),
        )
        .unwrap();
        let error = resolve_caller(&store, "s-dev", None).unwrap_err();
        assert!(error.to_string().contains("--team"), "{error}");
        assert_eq!(
            resolve_caller(&store, "s-dev", Some("team-b"))
                .unwrap()
                .0
                .id,
            "team-b"
        );
        // 已歸檔的團隊不能再協調。
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE teams SET status = 'archived' WHERE id = 'team-b'",
                [],
            )
            .unwrap();
        let error = resolve_caller(&store, "s-other", None).unwrap_err();
        assert!(error.to_string().contains("不是任何进行中团队"), "{error}");
    }

    #[test]
    fn members_report_only_their_own_tasks_and_the_leader_reviews_any() {
        let leader = sample_member("t", "s-lead", "统筹", "leader", false, 0);
        let dev = sample_member("t", "s-dev", "前端", "member", false, 1);
        let qa = sample_member("t", "s-qa", "测试", "member", false, 2);
        let mine = task("t", "t1", "s-dev", "running");
        assert!(may_report(&dev, &mine, false).is_ok());
        assert!(may_report(&leader, &mine, true).is_ok());
        let error = may_report(&qa, &mine, false).unwrap_err();
        assert!(error.to_string().contains("不是分派给你的"), "{error}");
    }

    #[test]
    fn a_repeated_assign_returns_the_task_it_already_created() {
        let store = temp_store();
        insert_team(&store, &team("team-r")).unwrap();
        let key = assign_key("前端", "写说明", Some("在末尾加一行"), false);
        assert_eq!(
            key,
            assign_key("前端", "写说明", Some("在末尾加一行"), false)
        );
        assert_ne!(
            key,
            assign_key("前端", "写说明", Some("在开头加一行"), false)
        );
        assert_ne!(
            key,
            assign_key("前端", "写说明", Some("在末尾加一行"), true)
        );
        assert_ne!(
            key,
            assign_key("后端", "写说明", Some("在末尾加一行"), false)
        );
        // 「前端」+「写说明x」與「前端写」+「说明x」不算同一個。
        assert_ne!(
            assign_key("前端", "写说明", None, false),
            assign_key("前端写", "说明", None, false)
        );

        assert_eq!(repeated_assign(&store, "team-r", &key, 5000).unwrap(), None);
        insert_task(&store, &task("team-r", "t1", "s-dev", "running")).unwrap();
        append_event(
            &store,
            "team-r",
            "dispatch",
            Some("s-lead"),
            Some("t1"),
            json!({ "text": "已将任务 T01 分派给「前端」", "requestKey": key }),
        )
        .unwrap();
        let found = repeated_assign(&store, "team-r", &key, now()).unwrap();
        assert_eq!(found.map(|t| t.id).as_deref(), Some("t1"));
        // 超過時間、或任務已經結束（完成、暫停）：再派一次是新的任務。
        assert_eq!(
            repeated_assign(&store, "team-r", &key, now() + ASSIGN_REPEAT_MS + 1000).unwrap(),
            None
        );
        for status in ["done", "blocked"] {
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_tasks SET status = ?1 WHERE id = 't1'",
                    params![status],
                )
                .unwrap();
            assert_eq!(
                repeated_assign(&store, "team-r", &key, now()).unwrap(),
                None
            );
        }
    }

    #[test]
    fn the_leader_briefing_lists_members_and_runnable_commands() {
        let command = "'/opt/tap/current/tap-code-server' --data-dir '/var/lib/tap-code'";
        let text = leader_briefing(
            "文档组",
            &[
                ("前端".into(), "Claude Code".into(), true, String::new()),
                ("后端 A".into(), "Codex".into(), false, String::new()),
            ],
            command,
            Shell::Posix,
            true,
        );
        assert!(
            text.contains("AskUserQuestion、request_user_input 或 ask_question")
                && text.contains("team assign --task <编号>")
        );
        assert!(text.starts_with("【团队说明】你是团队「文档组」的统筹"));
        assert!(text.contains("- 前端（Claude Code，独立 worktree）\n- 后端 A（Codex）"));
        for line in [
            format!("{command} team status"),
            format!("{command} team assign --to '前端' --title"),
            format!("{command} team role --to '前端' --prompt"),
            format!("{command} team report --summary"),
        ] {
            assert!(text.contains(&line), "{line}\n{text}");
        }
        assert!(text.contains("--worktree"));
        assert!(text.contains("没有说明时，按角色名称用 team role 写初稿，用户可在页面上修改"));
        assert!(text.ends_with("以下是用户的消息："));
        // 成員的結論會自動送來：收到後驗收或派下一個任務，不必一直查。
        assert!(text.contains("结论与改动的文件数会自动发给你（以【团队通知】开头）"));
        assert!(text.contains("team report --task <编号> --status done"));
        // 說明要短：不佔太多上下文。
        assert!(text.chars().count() < crate::queue::TEXT_LIMIT);
        // 關掉通知的團隊：照舊說結論寫在時間線上。
        let quiet = leader_briefing("文档组", &[], command, Shell::Posix, false);
        assert!(quiet.contains("结论自动写入团队时间线") && !quiet.contains("团队通知"));
        assert_eq!(
            shell_word(Shell::Posix, "frontend-1").unwrap(),
            "frontend-1"
        );
        assert_eq!(shell_word(Shell::Posix, "它's").unwrap(), "'它'\\''s'");

        // 還沒送過才送；送過之後不再送，新的對話（重新啟動）重新送。
        let store = temp_store();
        insert_team(&store, &team("team-b")).unwrap();
        insert_member(
            &store,
            &sample_member("team-b", "s-lead", "统筹", "leader", false, 0),
        )
        .unwrap();
        assert!(needs_briefing(&store, "team-b", "s-lead"));
        set_briefed(&store, "team-b", "s-lead", Some(5)).unwrap();
        assert!(!needs_briefing(&store, "team-b", "s-lead"));
        // 恢復、接替的會話接著原本的對話：改指之後也算送過。
        replace_member_session(&store, "team-b", "s-lead", "s-lead-2").unwrap();
        assert!(!needs_briefing(&store, "team-b", "s-lead-2"));
        set_briefed(&store, "team-b", "s-lead-2", None).unwrap();
        assert!(needs_briefing(&store, "team-b", "s-lead-2"));
        // 不是成員的不送。
        assert!(!needs_briefing(&store, "team-b", "s-nobody"));
    }

    #[test]
    fn files_edited_in_the_last_turn_are_counted_once_each() {
        use crate::transcript::Event;
        let user = |text: &str| Event::User {
            uuid: None,
            at: None,
            text: text.into(),
            images: None,
            origin: None,
        };
        let tool = |id: &str, summary: &str| Event::Tool {
            uuid: None,
            at: None,
            cwd: None,
            id: id.into(),
            name: "Edit".into(),
            summary: summary.into(),
            detail: None,
            description: None,
            reads: None,
        };
        let result = |id: &str, ok: bool, edited: bool| Event::Result {
            uuid: None,
            at: None,
            id: id.into(),
            ok,
            text: None,
            diff: None,
            added: edited.then_some(1),
            removed: edited.then_some(0),
            truncated: None,
            image: None,
            images: None,
        };
        let events = vec![
            user("上一轮"),
            tool("old", "a.rs"),
            result("old", true, true),
            user("这一轮"),
            tool("e1", "README.md"),
            result("e1", true, true),
            tool("e2", "README.md"),
            result("e2", true, true),
            tool("e3", "src/lib.rs"),
            result("e3", true, true),
            tool("bad", "c.rs"),
            result("bad", false, true),
            tool("run", "npm test"),
            result("run", true, false),
        ];
        assert_eq!(edited_in_turn(&events), 2);
        assert_eq!(edited_in_turn(&events[..4]), 0);
        // 讀到的檔尾沒有這一輪的開頭：算讀到的那一段。
        assert_eq!(edited_in_turn(&events[4..]), 2);
        assert_eq!(files_text(3, Some("branch")), "分支共改动 3 个文件");
        assert_eq!(files_text(1, Some("turn")), "本轮改动 1 个文件");
    }

    #[test]
    fn the_status_text_is_short_and_names_the_caller() {
        let member = |session: &str, name: &str, role: &str, state: &str| TeamMemberView {
            attention: None,
            color_index: None,
            latest_reply: None,
            quota: None,
            activity: None,
            vacation: None,
            reviews: Default::default(),
            session_id: session.into(),
            display_name: name.into(),
            role: role.into(),
            leadership_seat: (role == "leader").then_some("primary"),
            leadership_seat_archived: false,
            is_effective_leader: role == "leader",
            use_worktree: false,
            sort_order: 0,
            agent: "claude".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            cli_status: None,
            status: "running".into(),
            live_state: state.into(),
            pending_approvals: 0,
            queue_length: 0,
            branch: None,
            task_id: None,
            task_code: None,
            task_title: None,
        };
        let summary = TeamSummary {
            leadership: Default::default(),
            watchdog: Default::default(),
            id: "t".into(),
            name: "文档组".into(),
            project_id: "p".into(),
            auto_worktree: false,
            idle_sleep_minutes: 10,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 0,
            updated_at: 0,
            members: vec![
                member("s-lead", "统筹", "leader", "running"),
                member("s-dev", "前端", "member", "idle"),
            ],
            requirements: Vec::new(),
            batches: Vec::new(),
            stats: TeamStats {
                pending_items: 0,
                flow_pending_count: 0,
                attention_count: 0,
                attention_tasks: 0,
                verify_running: 0,
                verify_queued: 0,
                total_tasks: 1,
                done_tasks: 0,
                running_members: 1,
                waiting_approvals: 0,
                blocked_tasks: 0,
                unmerged_branches: 0,
            },
            last_seq: 0,
            verify_request_revision: 0,
            revision: 0,
            rules: None,
            effective_rules: rules::TeamRules::legacy(),
            rules_version: 0,
        };
        let mut first = task("t", "t1", "s-dev", "running");
        first.title = "写说明".into();
        let results: HashMap<String, Value> = [(
            "t1".to_string(),
            json!({ "text": "不应显示的完整正文", "summary": "已在末尾加一行\n说明", "filesChanged": 1, "filesScope": "turn" }),
        )]
        .into();
        let text = status_text(&summary, &[first], &results, "s-lead", |_| {
            "命令行工具".to_string()
        });
        assert_eq!(
            text,
            "团队「文档组」：2 名成员，0/1 项任务已完成\n\
             成员：\n\
             - 统筹（命令行工具，统筹，你）：工作中\n\
             - 前端（命令行工具）：空闲\n\
             任务：\n\
             - T01 写说明 → 前端：进行中\n  \
             最新结论：已在末尾加一行 说明（本轮改动 1 个文件）\n\
             待启动、休眠或已结束的成员收到任务时自动启动；休假中的成员不能分派。"
        );
    }

    #[test]
    fn task_text_is_the_same_for_both_ways_of_assigning() {
        assert_eq!(task_text("T01", "构建", None), "[团队任务 T01] 构建");
        assert_eq!(
            task_text("T02", "测试", Some("跑全部")),
            "[团队任务 T02] 测试\n\n跑全部"
        );
    }

    #[test]
    fn old_teams_get_the_notify_switch_turned_on() {
        let dir = tempdir().unwrap();
        {
            let conn = rusqlite::Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
            conn.execute_batch(
                "CREATE TABLE teams (id TEXT PRIMARY KEY, name TEXT NOT NULL, project_id TEXT NOT NULL, auto_worktree INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'active', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 INSERT INTO teams VALUES ('team-old', '旧团队', 'p1', 1, 'active', 1, 1);",
            )
            .unwrap();
        }
        let store = Store::open(dir.path()).unwrap();
        let old = load_team(&store, "team-old").unwrap().unwrap();
        assert!(old.notify_leader);
        assert_eq!(old.idle_sleep_minutes, DEFAULT_IDLE_SLEEP_MINUTES);
        // 存得進去、讀得回來。
        let mut quiet = team("team-quiet");
        quiet.notify_leader = false;
        insert_team(&store, &quiet).unwrap();
        assert!(
            !load_team(&store, "team-quiet")
                .unwrap()
                .unwrap()
                .notify_leader
        );
        let listed = load_teams(&store, false).unwrap();
        assert_eq!(
            listed
                .iter()
                .map(|t| (t.id.as_str(), t.notify_leader))
                .collect::<HashMap<_, _>>(),
            HashMap::from([("team-old", true), ("team-quiet", false)])
        );
    }

    #[test]
    fn full_replies_and_conclusions_keep_a_short_leader_notice() {
        let store = temp_store();
        let team = team("full-text");
        insert_team(&store, &team).unwrap();
        let member = sample_member(&team.id, "full-member", "前端", "member", false, 0);
        insert_member(&store, &member).unwrap();
        insert_task(
            &store,
            &task(&team.id, "full-task", &member.session_id, "running"),
        )
        .unwrap();
        let text = format!("完整结论\n{}\n保留末尾", "界".repeat(10_000));
        let reply = replies::Reply::new(Some("full".into()), Some(now() + 1), &text);
        assert!(replies::project(&store, &member.session_id, &[reply]).unwrap());
        assert!(record_turn(
            &store, &team, &member, &text, None, "full", false
        ));
        let events = load_events(&store, &team.id, 0).unwrap();
        assert_eq!(events[0].payload["text"], text);
        assert!(events[0].payload.get("truncated").is_none());
        assert_eq!(events[1].payload["text"], text);
        let summary = events[1].payload["summary"].as_str().unwrap();
        assert!(summary.chars().count() <= 300);
        let notices = notice::pending_notices(&team.id);
        assert_eq!(notices.len(), 1);
        assert!(notices[0].summary.chars().count() <= 300);
        assert!(!notices[0].summary.contains("保留末尾"));
        let huge = "界".repeat(200_001);
        let reply = replies::Reply::new(Some("huge".into()), Some(now() + 1), &huge);
        assert!(replies::project(&store, &member.session_id, &[reply]).unwrap());
        let events = load_events(&store, &team.id, 0).unwrap();
        assert_eq!(
            events[2].payload["text"].as_str().unwrap().chars().count(),
            200_000
        );
        assert_eq!(events[2].payload["truncated"], true);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn old_clipped_conclusions_are_marked_when_reading_every_event_window() {
        let store = temp_store();
        insert_team(&store, &team("old-clipped")).unwrap();
        let clipped = format!("{}…", "界".repeat(420));
        for (kind, payload) in [
            ("member_update", json!({"text":clipped})),
            ("member_update", json!({"text":clipped,"summary":"新摘要"})),
            ("reply", json!({"text":clipped})),
            ("member_update", json!({"text":"界".repeat(421)})),
            (
                "member_update",
                json!({"text":format!("{}…", "界".repeat(419))}),
            ),
        ] {
            append_event(&store, "old-clipped", kind, None, None, payload).unwrap();
        }
        for window in [
            EventWindow::Latest,
            EventWindow::After(0),
            EventWindow::Before(i64::MAX),
        ] {
            let page = load_event_page(&store, "old-clipped", window, 10).unwrap();
            assert_eq!(page.events[0].payload["clipped"], true);
            assert!(page.events[1..]
                .iter()
                .all(|event| event.payload.get("clipped").is_none()));
        }
        let conn = store.0.lock().unwrap();
        let raw: String = conn
            .query_row(
                "SELECT payload_json FROM team_events ORDER BY seq LIMIT 1",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert!(serde_json::from_str::<Value>(&raw)
            .unwrap()
            .get("clipped")
            .is_none());
    }

    #[test]
    fn a_members_finished_turn_or_ended_session_is_queued_for_the_leader_but_not_its_own() {
        let store = temp_store();
        let record = team("team-poll");
        insert_team(&store, &record).unwrap();
        let lead = sample_member("team-poll", "s-lead", "统筹", "leader", false, 0);
        let dev = sample_member("team-poll", "s-dev", "前端", "member", true, 1);
        let chat = sample_member("team-poll", "s-chat", "顾问", "member", false, 2);
        for member in [&lead, &dev, &chat] {
            insert_member(&store, member).unwrap();
        }
        insert_task(&store, &task("team-poll", "t-dev", "s-dev", "running")).unwrap();
        let mut lead_task = task("team-poll", "t-lead", "s-lead", "running");
        lead_task.code = "T02".into();
        insert_task(&store, &lead_task).unwrap();

        // 成員做完一輪：卡片寫進時間線，記下要通知統籌（帶結論與檔案數）。
        assert!(record_turn(
            &store,
            &record,
            &dev,
            "已完成构建",
            Some((2, "branch")),
            "reply-one",
            false,
        ));
        assert!(!record_turn(
            &store,
            &record,
            &dev,
            "已完成构建",
            Some((2, "branch")),
            "reply-one",
            false,
        ));
        // 統籌自己那一輪、沒有任務的成員（你直接跟它聊）：只寫卡片，不通知。
        assert!(record_turn(
            &store,
            &record,
            &lead,
            "已分派",
            None,
            "leader-one",
            false,
        ));
        assert!(record_turn(
            &store,
            &record,
            &chat,
            "回答了问题",
            None,
            "chat-one",
            false,
        ));
        let pending = notice::pending_notices("team-poll");
        assert_eq!(pending.len(), 1, "{pending:?}");
        assert_eq!(
            (
                pending[0].kind,
                pending[0].member.as_str(),
                pending[0].summary.as_str()
            ),
            (NoticeKind::Turn, "前端", "已完成构建")
        );
        assert_eq!(pending[0].files, Some((2, "branch")));
        let cards = load_events(&store, "team-poll", 0)
            .unwrap()
            .iter()
            .filter(|e| e.kind == "member_update")
            .count();
        assert_eq!(cards, 3);

        // 任務進行中會話結束：任務暫停、寫恢復事件、通知統籌；統籌自己的只暫停。
        assert!(pause_ended_member_task(&store, &record, &dev));
        assert!(pause_ended_member_task(&store, &record, &lead));
        assert!(!pause_ended_member_task(&store, &record, &dev));
        let kinds: Vec<NoticeKind> = notice::pending_notices("team-poll")
            .iter()
            .map(|n| n.kind)
            .collect();
        assert_eq!(kinds, [NoticeKind::Turn, NoticeKind::Ended]);
        let statuses: Vec<String> = load_tasks(&store, "team-poll")
            .unwrap()
            .into_iter()
            .map(|t| t.status)
            .collect();
        assert_eq!(statuses, ["blocked", "blocked"]);
        // 已暫停的任務再做完一輪：不再要統籌驗收。
        assert!(record_turn(
            &store,
            &record,
            &dev,
            "补充说明",
            None,
            "reply-two",
            false,
        ));
        assert_eq!(notice::pending_notices("team-poll").len(), 2);
        notice::clear_notice_memory("team-poll");
    }

    #[test]
    fn stopping_denying_or_deleting_lets_the_leader_know_without_its_own_turn() {
        let store = temp_store();
        let record = team("team-user");
        insert_team(&store, &record).unwrap();
        insert_member(
            &store,
            &sample_member("team-user", "s-lead", "统筹", "leader", false, 0),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("team-user", "s-dev", "前端", "member", true, 1),
        )
        .unwrap();
        insert_task(&store, &task("team-user", "t1", "s-dev", "running")).unwrap();
        let stopped = mark_task_stopped(&store, "team-user", "t1")
            .unwrap()
            .unwrap();
        notice_member_task(&store, "team-user", &stopped, NoticeKind::Stopped);
        let pending = notice::pending_notices("team-user");
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].kind, NoticeKind::Stopped);
        // 你拒絕了權限請求（沒附說明）：任務暫停，也記下。
        let mut t2 = task("team-user", "t2", "s-dev", "running");
        t2.code = "T02".into();
        insert_task(&store, &t2).unwrap();
        let approval = approval("ap-user");
        record_approval_arrived(&store, "s-dev", &approval).unwrap();
        record_approval_resolved(
            &store,
            "ap-user",
            &Outcome::Decided {
                decision: crate::approvals::Decision::Deny,
                message: None,
            },
        )
        .unwrap();
        let kinds: Vec<(NoticeKind, Option<String>)> = notice::pending_notices("team-user")
            .into_iter()
            .map(|n| (n.kind, n.task_code))
            .collect();
        assert_eq!(
            kinds,
            [
                (NoticeKind::Stopped, Some("T01".to_string())),
                (NoticeKind::Denied, Some("T02".to_string()))
            ]
        );
        notice::clear_notice_memory("team-user");
    }
}

/// 測試用：把一個已經在跑的會話加進一個新團隊（其他模組的測試看接替會話時團隊跟不跟著走）。
#[cfg(test)]
pub(crate) fn add_member_for_test(store: &Store, team_id: &str, session_id: &str, role: &str) {
    insert_team(
        store,
        &TeamRecord {
            id: team_id.into(),
            name: "测试组".into(),
            project_id: "p1".into(),
            auto_worktree: false,
            idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: now(),
            updated_at: now(),
        },
    )
    .unwrap();
    insert_member(
        store,
        &TeamMemberRecord {
            team_id: team_id.into(),
            session_id: session_id.into(),
            display_name: "Leader".into(),
            role: role.into(),
            use_worktree: false,
            sort_order: 0,
            agent: "claude".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            sleeping_at: None,
            vacation_since: None,
            vacation_until: None,
            color_index: None,
        },
    )
    .unwrap();
}

/// 真的開終端會話的成員（Linux）：喚醒、投遞、恢復與自動休眠。
#[cfg(all(test, target_os = "linux"))]
mod process_tests {
    use super::tests::test_member_done;
    use super::*;
    use crate::native::Native;

    struct Fixture {
        _directory: tempfile::TempDir,
        store: Arc<Store>,
        sessions: Manager,
        project: String,
    }

    /// 測試沒過、中途停下時也收掉開過的終端。
    impl Drop for Fixture {
        fn drop(&mut self) {
            self.sessions.shutdown();
        }
    }

    fn fixture() -> Fixture {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        std::fs::create_dir_all(&app).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let native = Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        )
        .with_agy_dir(directory.path().join("agy"))
        .with_search(None, std::env::var_os("PATH"));
        let sessions = Manager::new(
            directory.path().join("replay"),
            Arc::clone(&store),
            Arc::new(native),
        );
        Fixture {
            _directory: directory,
            store,
            sessions,
            project: project.id,
        }
    }

    /// 一個團隊，成員是還沒啟動的終端（Leader）。
    fn shell_team(
        fixture: &Fixture,
        id: &str,
        idle_sleep_minutes: u32,
    ) -> (TeamRecord, TeamMemberRecord) {
        let team = TeamRecord {
            id: id.into(),
            name: "终端组".into(),
            project_id: fixture.project.clone(),
            auto_worktree: false,
            idle_sleep_minutes,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: now(),
            updated_at: now(),
        };
        insert_team(&fixture.store, &team).unwrap();
        let member = TeamMemberRecord {
            team_id: id.into(),
            session_id: new_pending_session_id(),
            display_name: "Leader".into(),
            role: "leader".into(),
            use_worktree: false,
            sort_order: 0,
            agent: "shell".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            sleeping_at: None,
            vacation_since: None,
            vacation_until: None,
            color_index: None,
        };
        insert_member(&fixture.store, &member).unwrap();
        (team, member)
    }

    /// 輪詢到條件成立；整套測試平行跑時開殼層、收尾較慢，最多等 30 秒。
    fn wait_for(mut check: impl FnMut() -> bool) {
        let start = now();
        while now().saturating_sub(start) < 30_000 {
            if check() {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("等候超时");
    }

    /// 等終端回到提示字元、輸出安靜下來：剛啟動的殼層收到結束的訊號時偶爾不結束，整套平行跑時等不到它
    /// 結束（原因見 `Runtime::wait_shell_ready`）。
    fn wait_started(fixture: &Fixture, id: &str) {
        let runtime = fixture.sessions.live.lock().unwrap()[id].clone();
        runtime.wait_shell_ready();
    }

    fn wait_ended(fixture: &Fixture, id: &str) {
        let runtime = fixture.sessions.live.lock().unwrap()[id].clone();
        wait_for(|| runtime.info.lock().unwrap().status != "running");
    }

    fn queued(fixture: &Fixture, id: &str) -> Vec<String> {
        let runtime = fixture.sessions.live.lock().unwrap()[id].clone();
        let queue = runtime.queue.lock().unwrap();
        queue.items().iter().map(|item| item.text.clone()).collect()
    }

    fn member_session(fixture: &Fixture, team_id: &str) -> String {
        load_members(&fixture.store, team_id).unwrap()[0]
            .session_id
            .clone()
    }

    #[test]
    fn the_briefing_goes_in_front_of_the_first_message_or_before_a_long_one() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-brief", 0);
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert!(needs_briefing(&fixture.store, &team.id, &sid));
        deliver_briefed(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            Some("说明"),
            &sid,
            "第一条",
        )
        .unwrap();
        assert_eq!(queued(&fixture, &sid), ["说明\n第一条"]);
        assert!(!needs_briefing(&fixture.store, &team.id, &sid));

        // 接起來超過一則的上限：說明先送，訊息排在後面，兩則都完整。
        set_briefed(&fixture.store, &team.id, &sid, None).unwrap();
        let long = "长".repeat(crate::queue::TEXT_LIMIT - 2);
        deliver_briefed(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            Some("说明"),
            &sid,
            &long,
        )
        .unwrap();
        assert_eq!(queued(&fixture, &sid)[1..], ["说明".to_string(), long]);
        assert!(!needs_briefing(&fixture.store, &team.id, &sid));
    }

    #[test]
    fn a_preface_too_long_for_one_message_continues_with_the_tap_code_head() {
        // 拆開的附加內容第二則起也以「【Tap-Code 」開頭，統籌頁不畫成使用者的泡泡；每則都放得下，拼回去跟原文一樣。
        let long = format!("【团队说明】{}", "说".repeat(crate::queue::TEXT_LIMIT * 2));
        let parts = briefed_parts(Some(&long), "你的字");
        assert_eq!(parts.len(), 4);
        assert_eq!(parts.last().unwrap(), "你的字");
        assert!(parts[0].starts_with("【团队说明】"));
        for part in &parts[1..3] {
            assert!(part.starts_with(CONTINUED_HEAD), "{}", &part[..40]);
        }
        for part in &parts {
            assert!(part.chars().count() <= crate::queue::TEXT_LIMIT);
        }
        let joined: String = parts[..3]
            .iter()
            .map(|part| part.strip_prefix(CONTINUED_HEAD).unwrap_or(part))
            .collect();
        assert_eq!(joined, long);
        // 放得下一則時照舊接在一起。
        assert_eq!(briefed_parts(Some("说明"), "你的字"), ["说明\n你的字"]);
    }

    fn enqueue_test_task(
        fixture: &Fixture,
        team: &TeamRecord,
        task: &TeamTask,
        body: &str,
    ) -> Result<()> {
        let session = task.assignee_session_id.as_deref().unwrap();
        let briefing = task_briefing_meta(&fixture.sessions, &fixture.store, team, session)?;
        enqueue_task_attempt(
            &fixture.sessions,
            task,
            briefing.as_ref(),
            body,
            "assign",
            |db, queue| write_task(db, task, Some(queue)),
        )
    }

    #[test]
    fn role_briefings_follow_the_conversation_and_task_dispatch() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "role-life", 0);
        member.role = "member".into();
        member.role_prompt = Some("负责后端".into());
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_members SET role = 'member', role_prompt = ?1 WHERE team_id = ?2",
                params![member.role_prompt, team.id],
            )
            .unwrap();
        }
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        let dispatch = |id, body| {
            enqueue_test_task(
                &fixture,
                &team,
                &tests::task(&team.id, id, &sid, "pending"),
                body,
            )
        };
        dispatch("task-1", "任务一").unwrap();
        assert_eq!(
            queued(&fixture, &sid),
            ["【角色说明】\n负责后端\n\n以下是本次的消息：\n任务一"]
        );
        assert!(!needs_briefing(&fixture.store, &team.id, &sid));
        // 接替仍屬於原對話，不重送；新對話會清除首次附送標記。
        replace_member_session(&fixture.store, &team.id, &sid, "replacement").unwrap();
        member.session_id = "replacement".into();
        assert!(briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[member.clone()],
            &member
        )
        .is_none());
        set_briefed(&fixture.store, &team.id, &member.session_id, None).unwrap();
        assert!(briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[member.clone()],
            &member
        )
        .unwrap()
        .starts_with("【角色说明】"));
        replace_member_session(&fixture.store, &team.id, "replacement", &sid).unwrap();
        member.session_id = sid.clone();
        set_briefed(&fixture.store, &team.id, &sid, Some(now())).unwrap();
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute("UPDATE team_members SET role_prompt = NULL, role_prompt_version = role_prompt_version + 1 WHERE team_id = ?1", params![team.id]).unwrap();
        }
        member.role_prompt = None;
        let briefing = briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[member.clone()],
            &member,
        )
        .unwrap();
        assert!(briefing.contains("【角色说明已更新】\n角色说明已清除。"));
        // 容量不足時既不送出半組，也不記成已附送；之後仍能重試。
        let runtime = running_runtime(&fixture.sessions, &sid).unwrap();
        for _ in 0..8 {
            runtime.queue.lock().unwrap().push("排队", now()).unwrap();
        }
        let long = "长".repeat(crate::queue::TEXT_LIMIT);
        assert!(dispatch("too-full", &long).is_err());
        assert!(load_tasks(&fixture.store, &team.id)
            .unwrap()
            .iter()
            .all(|task| task.id != "too-full"));
        assert_eq!(queued(&fixture, &sid).len(), 9);
        assert!(briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[member.clone()],
            &member
        )
        .is_some());
        runtime.queue.lock().unwrap().take_unsent();
        dispatch("task-2", "任务二").unwrap();
        assert!(queued(&fixture, &sid)[0].starts_with("【角色说明已更新】"));
        assert!(briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[member.clone()],
            &member
        )
        .is_none());
        // 新對話的完整角色較長時先送說明，再送原始訊息，兩段都不截短。
        runtime.queue.lock().unwrap().take_unsent();
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_members SET role_prompt = ?1 WHERE team_id = ?2",
                params!["角".repeat(4000), team.id],
            )
            .unwrap();
        }
        set_briefed(&fixture.store, &team.id, &sid, None).unwrap();
        dispatch("task-3", &long).unwrap();
        let parts = queued(&fixture, &sid);
        assert_eq!(parts.len(), 2);
        assert!(parts[0].starts_with("【角色说明】\n"));
        assert!(parts[0].contains(&"角".repeat(4000)));
        assert_eq!(parts[1], long);
    }

    #[test]
    fn the_leader_gets_its_role_and_member_summaries_in_the_team_briefing() {
        let fixture = fixture();
        let (team, mut leader) = shell_team(&fixture, "leader-role", 0);
        leader.role_prompt = Some("负责拆分需求".into());
        let mut developer = crate::teams::tests::sample_member(
            &team.id,
            "pending:developer",
            "后端",
            "member",
            false,
            1,
        );
        developer.role_prompt = Some("负责接口\n验证服务".into());
        insert_member(&fixture.store, &developer).unwrap();
        let text = briefing_for(
            &fixture.sessions,
            &fixture.store,
            &team,
            &[leader.clone(), developer],
            &leader,
        )
        .unwrap();
        assert!(text.contains("【角色说明】\n负责拆分需求"));
        assert!(text.contains("角色：负责接口") && !text.contains("验证服务"));
        assert!(text.ends_with(notice::USER_LINE));
        assert!(text.chars().count() < crate::queue::TEXT_LIMIT);
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_members SET role_prompt = ?1 WHERE team_id = ?2 AND role = 'leader'",
                params![leader.role_prompt, team.id],
            )
            .unwrap();
        }
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut leader).unwrap();
        let developer = load_members(&fixture.store, &team.id).unwrap().remove(1);
        let task =
            crate::teams::tests::task(&team.id, "role-task", &developer.session_id, "running");
        insert_task(&fixture.store, &task).unwrap();
        queue_notice(
            &fixture.store,
            &team,
            &developer,
            Notice::new(NoticeKind::Blocked, &developer, Some(&task)),
        );
        assert!(notice::deliver_pending(&fixture.sessions, &fixture.store, &team.id).unwrap());
        let sent = queued(&fixture, &sid);
        assert!(sent[0].contains("【角色说明】\n负责拆分需求"));
        assert!(sent[0].contains("角色：负责接口") && !sent[0].contains(notice::USER_LINE));
        complete_queued_notice_delivery(&fixture, &sid);
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute("UPDATE team_members SET role_prompt = '负责最终验收', role_prompt_version = role_prompt_version + 1 WHERE team_id = ?1 AND role = 'leader'", params![team.id]).unwrap();
        }
        queue_notice(
            &fixture.store,
            &team,
            &developer,
            Notice::new(NoticeKind::Blocked, &developer, Some(&task)),
        );
        assert!(notice::deliver_pending(&fixture.sessions, &fixture.store, &team.id).unwrap());
        assert!(queued(&fixture, &sid)[0].starts_with("【角色说明已更新】\n负责最终验收"));
        notice::clear_notice_memory(&team.id);
    }

    /// 在 `dir` 跑 git，失敗時讓測試失敗；傳回標準輸出。
    fn git(dir: &std::path::Path, args: &[&str]) -> String {
        let output = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).into_owned()
    }

    /// 專案做成有一個提交的 git 倉庫（能建 worktree），作者寫在倉庫設定裡（替你提交、合併提交用得到）。
    fn git_project(fixture: &Fixture) -> std::path::PathBuf {
        let project = fixture
            .store
            .projects()
            .unwrap()
            .into_iter()
            .find(|project| project.id == fixture.project)
            .unwrap();
        let dir = std::path::PathBuf::from(project.path);
        git(&dir, &["init", "-q", "-b", "main"]);
        git(&dir, &["config", "user.name", "t"]);
        git(&dir, &["config", "user.email", "t@example.com"]);
        git(&dir, &["commit", "-q", "--allow-empty", "-m", "init"]);
        dir
    }

    #[test]
    fn merging_commits_only_when_asked_and_never_for_a_working_member() {
        let fixture = fixture();
        let project = git_project(&fixture);
        let team = TeamRecord {
            id: "team-merge".into(),
            name: "合并组".into(),
            project_id: fixture.project.clone(),
            auto_worktree: true,
            idle_sleep_minutes: 0,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: now(),
            updated_at: now(),
        };
        insert_team(&fixture.store, &team).unwrap();
        let mut member = TeamMemberRecord {
            team_id: team.id.clone(),
            session_id: new_pending_session_id(),
            display_name: "前端".into(),
            role: "member".into(),
            use_worktree: true,
            sort_order: 1,
            agent: "shell".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            sleeping_at: None,
            vacation_since: None,
            vacation_until: None,
            color_index: None,
        };
        insert_member(&fixture.store, &member).unwrap();
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        wait_started(&fixture, &sid);
        let worktree = fixture.store.session(&sid).unwrap().worktree.unwrap();
        let dir = std::path::PathBuf::from(&worktree.path);
        std::fs::write(dir.join("wip.txt"), "做到一半\n").unwrap();
        let head = || git(&dir, &["rev-parse", "HEAD"]);
        let before = head();
        let merge = |commit_dirty| {
            merge_members(
                &fixture.sessions,
                &fixture.store,
                &team.id,
                &MergeTeamRequest {
                    commit_dirty,
                    ..Default::default()
                },
            )
            .unwrap()
            .unwrap()
        };

        // 沒選「先提交」：只有沒提交的改動，不提交、不合併，說明原因。
        let outcome = merge(false);
        assert_eq!(outcome.len(), 1);
        assert!(
            !outcome[0].ok && outcome[0].error.as_deref().unwrap().contains("未提交"),
            "{outcome:?}"
        );
        assert_eq!(head(), before);

        // 選了「先提交」，但成員正在工作、等你處理：跳過，不提交。
        let runtime = fixture.sessions.live.lock().unwrap()[&sid].clone();
        for state in [CliState::Busy, CliState::Background, CliState::Waiting] {
            *runtime.cli.lock().unwrap() = Some((state, 0));
            let outcome = merge(true);
            assert!(
                outcome[0].skipped && !outcome[0].ok,
                "{state:?} {outcome:?}"
            );
            assert_eq!(head(), before);
            assert_eq!(
                std::fs::read_to_string(dir.join("wip.txt")).unwrap(),
                "做到一半\n"
            );
        }
        let report = changes_report(&fixture.sessions, &fixture.store, &team).unwrap();
        assert!(report.branches[0].working && report.branches[0].dirty_count == 1);

        // 空下來之後：提交再合併。
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        let outcome = merge(true);
        assert!(outcome[0].ok && outcome[0].auto_committed, "{outcome:?}");
        assert_eq!(
            std::fs::read_to_string(project.join("wip.txt")).unwrap(),
            "做到一半\n"
        );
        // 已合併、沒有改動：不再列出，摘要的「未合并分支数」是 0。
        assert!(merge(true).is_empty());
        assert_eq!(unmerged_of(&team.id), 0);
    }

    #[test]
    fn messages_to_an_ended_member_restore_it_and_reach_the_new_session() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-restore", 10);
        let (first, kind) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert_eq!(kind, WakeKind::Launched);
        assert!(!deliver_to_session(&fixture.sessions, &first, "第一条").unwrap());
        assert_eq!(queued(&fixture, &first), ["第一条"]);

        // 會話結束（休眠、使用者結束）之後還留在 live 裡，但不算在跑：訊息不再推進它的佇列卻回成功。
        wait_started(&fixture, &first);
        fixture.sessions.terminate(&first).unwrap();
        wait_ended(&fixture, &first);
        assert!(fixture.sessions.live.lock().unwrap().contains_key(&first));
        assert!(running_runtime(&fixture.sessions, &first).is_none());
        assert!(deliver_to_session(&fixture.sessions, &first, "第二条").is_err());

        // 再送一則：恢復成新的會話，訊息送到新的會話。
        let (second, kind) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert_eq!(kind, WakeKind::Resumed);
        assert_ne!(second, first);
        assert_eq!(member_session(&fixture, &team.id), second);
        deliver_to_session(&fixture.sessions, &second, "第二条").unwrap();
        assert_eq!(queued(&fixture, &second), ["第二条"]);

        // 使用者在成員自己的會話頁按「恢复」：新的會話帶著團隊的環境變數，團隊改指它。
        wait_started(&fixture, &second);
        fixture.sessions.terminate(&second).unwrap();
        wait_ended(&fixture, &second);
        let third = fixture
            .sessions
            .create(Launch {
                project_id: fixture.project.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: None,
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(second.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(member_session(&fixture, &team.id), third.id);
        // 新的程序帶著團隊的環境變數：讀 /proc 在整套平行跑時偶爾讀不到，改由
        // sessions/reconnect.rs 的 `a_reconnected_team_member_keeps_its_place_and_its_team_env` 照假的 CLI
        // 寫下的環境變數確認（恢復、重新連接都經 `create_in_env`）。這裡確認要帶的那一份。
        assert_eq!(
            replacement_env(&fixture.store, &third.id),
            team_env(&team.id, "leader")
        );
        let mut member = load_members(&fixture.store, &team.id).unwrap().remove(0);
        let (current, kind) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert_eq!(
            (current.as_str(), kind),
            (third.id.as_str(), WakeKind::AlreadyRunning)
        );

        // 舊資料：成員還指著最早的會話，接替它的會話正在跑：改指那一個，不另開。
        replace_member_session(&fixture.store, &team.id, &third.id, &first).unwrap();
        let mut member = load_members(&fixture.store, &team.id).unwrap().remove(0);
        let (current, kind) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert_eq!(
            (current.as_str(), kind),
            (third.id.as_str(), WakeKind::Adopted)
        );
        assert_eq!(member_session(&fixture, &team.id), third.id);
    }

    #[test]
    fn the_leader_does_not_auto_sleep_even_after_the_quiet_period() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-awake-leader", 1);
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        wait_started(&fixture, &sid);
        let runtime = fixture.sessions.live.lock().unwrap()[&sid].clone();
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        assert!(!try_auto_sleep(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &sid,
            Some(0),
            now() + 600_000
        ));
        assert!(!runtime.ending.load(Ordering::Relaxed));
        assert!(load_members(&fixture.store, &team.id).unwrap()[0]
            .sleeping_at
            .is_none());
    }

    #[test]
    fn private_review_lookback_stops_before_file_start_and_on_stalled_cursor() {
        let start = 100 * transcript::WINDOW;
        for advance in [transcript::WINDOW, 1, 0] {
            let mut offsets = Vec::new();
            let private = prior_review_turn(start, &mut HashMap::new(), |cursor| {
                offsets.push(cursor);
                Ok(transcript::Page {
                    start: cursor - advance,
                    cursor,
                    size: start,
                    more: true,
                    reset: false,
                    events: vec![],
                    offsets: vec![],
                    rounds_before: None,
                })
            })
            .unwrap();
            assert!(!private);
            assert_eq!(
                offsets.len(),
                if advance == 0 {
                    1
                } else {
                    REVIEW_LOOKBACK_PAGES
                }
            );
            assert!(offsets
                .iter()
                .all(|p| *p > 0 && start - *p < transcript::CATCH_UP));
        }
    }

    /// 單元測試同一程序會平行輪詢多份隔離資料庫。另一份資料庫的輪詢（沒有團隊、有團隊但沒有這位成員）不清掉
    /// 這份資料庫記著的成員狀態與回合追蹤；這份資料庫自己的輪詢照常放掉不再看的會話。
    #[test]
    fn polling_another_isolated_store_keeps_this_stores_member_status() {
        let mine = fixture();
        let other = fixture();
        let sid = Uuid::new_v4().to_string();
        mine.store
            .save_session(&super::tests::session_info(&sid, None, now()))
            .unwrap();
        MEMBER_STATUS
            .lock()
            .unwrap()
            .insert(sid.clone(), MemberStatus::default());
        let seen = Observed {
            cli: CliState::Idle,
            ended: false,
            approvals: 0,
            queue: 0,
        };
        observe_member(&sid, seen, now());
        let remembered = || {
            (
                MEMBER_STATUS.lock().unwrap().contains_key(&sid),
                TURN_TRACKER
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .contains_key(&sid),
            )
        };
        // 另一份資料庫沒有團隊：照正式環境的寫法會全部清空。
        poll_teams(&other.sessions, &other.store);
        assert_eq!(remembered(), (true, true));
        // 另一份資料庫有團隊：照正式環境的寫法只留它正在看的成員。
        shell_team(&other, &Uuid::new_v4().to_string(), 0);
        poll_teams(&other.sessions, &other.store);
        assert_eq!(remembered(), (true, true));
        // 這份資料庫自己的輪詢：這個會話不是任何團隊的成員，照常放掉。
        poll_teams(&mine.sessions, &mine.store);
        assert_eq!(remembered(), (false, false));
    }

    #[test]
    fn private_review_queued_input_keeps_tools_replies_and_conclusions_private() {
        use super::tests::{sample_member, task};
        use std::io::Write;
        let f = fixture();
        let (t, mut m) = shell_team(&f, &Uuid::new_v4().to_string(), 0);
        let (sid, _) = ensure_member_running(&f.sessions, &f.store, &t, &mut m).unwrap();
        wait_started(&f, &sid);
        f.store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_members SET role='member',private_review_turns=1 WHERE team_id=?1",
                [&t.id],
            )
            .unwrap();
        let lead = sample_member(&t.id, "pending:leader", "统筹", "leader", false, 2);
        insert_member(&f.store, &lead).unwrap();
        insert_task(&f.store, &task(&t.id, "assigned", &sid, "running")).unwrap();
        let rt = f.sessions.live.lock().unwrap()[&sid].clone();
        let conversation = Uuid::new_v4().to_string();
        {
            let mut info = rt.info.lock().unwrap();
            info.agent = "claude".into();
            info.agent_session_id = Some(conversation.clone());
            f.store.save_session(&info).unwrap();
        }
        // 程序實際是測試殼層。提供合成 Claude 的閒置登記，避免測試讀取真殼層畫面推斷 CLI 的啟動狀態。
        let registry = f._directory.path().join("claude/sessions");
        std::fs::create_dir_all(&registry).unwrap();
        std::fs::write(
            registry.join(format!("{}.json", rt.pid.unwrap())),
            json!({"sessionId":conversation,"status":"idle","startedAt":rt.info.lock().unwrap().created_at}).to_string(),
        ).unwrap();
        assert_eq!(f.sessions.cli_view(&rt).0, CliState::Idle);
        let cwd = f.store.projects().unwrap()[0].path.clone();
        let folder = f
            .sessions
            .native
            .projects_dir()
            .join(crate::native::encode_cwd(&cwd));
        std::fs::create_dir_all(&folder).unwrap();
        let mut file = std::fs::File::create(folder.join(format!("{conversation}.jsonl"))).unwrap();
        // 含秒以下、整秒與缺時間戳仍是三個個案；基準整秒須嚴格晚於成員 joined_at，
        // 避免 replies::project 依 `*at >= joined` 過濾掉測試寫入的原生回覆。
        let base = (now() / 1000 + 2) * 1000;
        let stamp_at = |offset: u64| {
            jiff::Timestamp::from_millisecond((base + offset) as i64)
                .unwrap()
                .to_string()
        };
        let user = |text: &str, offset| json!({"type":"user","uuid":Uuid::new_v4().to_string(),"timestamp":stamp_at(offset),"message":{"role":"user","content":text}});
        let assistant = |content: Value, offset| json!({"type":"assistant","uuid":Uuid::new_v4().to_string(),"timestamp":stamp_at(offset),"message":{"role":"assistant","content":content}});
        let blocked = || reviews::steer_blocked(&f.store, &sid, &rt.queue.lock().unwrap()).unwrap();
        let receipt = |id: i64, at| {
            notice_delivered(
                &f.store,
                &sid,
                "private-receipt",
                at,
                &crate::queue::TeamNoticeDelivery {
                    team_id: t.id.clone(),
                    payload: json!({"privateReview":true,"reviewReceipt":id}),
                },
            )
            .unwrap()
        };
        let input = |text: &str, stamp: Option<&str>| {
            let mut v = user(text, 0);
            if let Some(ts) = stamp {
                v["timestamp"] = json!(ts);
            } else {
                v.as_object_mut().unwrap().remove("timestamp");
            }
            v
        };
        let precise = stamp_at(1);
        let whole = stamp_at(0);
        for (i, stamp) in [Some(precise.as_str()), Some(whole.as_str()), None]
            .into_iter()
            .enumerate()
        {
            let marker = -10 - i as i64;
            let delivered = base + 1 + 10 * i as u64;
            receipt(marker, delivered);
            writeln!(file, "{}", input("较早的一般提示", stamp)).unwrap();
            refresh_member_status(&f.sessions, &f.store, &sid, delivered + 1);
            assert!(blocked()); // 這筆不是剛送達的私人輸入。
            writeln!(
                file,
                "{}",
                input(&format!("{} {marker}", reviews::PRIVATE_HEAD), stamp)
            )
            .unwrap();
            refresh_member_status(&f.sessions, &f.store, &sid, delivered + 2);
            assert!(blocked());
            writeln!(file, "{}", input("下一轮公开输入", stamp)).unwrap();
            refresh_member_status(&f.sessions, &f.store, &sid, delivered + 3);
            assert!(!blocked());
        }
        let secret = "私下评分及评语";
        // 原生紀錄先於送達回呼。相同毫秒的下一份收據仍必須獨立確認。
        writeln!(
            file,
            "{}",
            user(&format!("{} -99", reviews::PRIVATE_HEAD), 100)
        )
        .unwrap();
        refresh_member_status(&f.sessions, &f.store, &sid, base + 100);
        receipt(-99, base + 100);
        receipt(-100, base + 100);
        writeln!(file, "{}", input("普通输入", None)).unwrap();
        refresh_member_status(&f.sessions, &f.store, &sid, base + 101);
        assert!(blocked());
        writeln!(
            file,
            "{}",
            input(&format!("{} -100", reviews::PRIVATE_HEAD), None)
        )
        .unwrap();
        refresh_member_status(&f.sessions, &f.store, &sid, base + 102);
        assert!(blocked());
        writeln!(file,"{}",json!({"type":"attachment","attachment":{"type":"queued_command","prompt":"变更任务","commandMode":"prompt"}})).unwrap();
        writeln!(
            file,
            "{}",
            assistant(
                json!([{"type":"tool_use","id":"cmd","name":"Bash","input":{"command":secret}}]),
                103
            )
        )
        .unwrap();
        refresh_member_status(&f.sessions, &f.store, &sid, base + 103);
        assert!(MEMBER_STATUS.lock().unwrap()[&sid]
            .activity
            .current
            .is_none());
        writeln!(
            file,
            "{}",
            assistant(json!([{"type":"text","text":secret}]), 104)
        )
        .unwrap();
        rt.observe_cli(CliState::Idle, Default::default(), base + 105);
        poll_teams_with_returns(&f.sessions, &f.store, base + 105);
        assert!(
            !serde_json::to_string(&load_events(&f.store, &t.id, 0).unwrap())
                .unwrap()
                .contains(secret)
        );
        assert!(notice::pending_notices(&t.id).is_empty());
        writeln!(file, "{}", user("开始普通开发工作", 106)).unwrap();
        // 模擬重啟時一般開發輪次的提示已落在兩頁之前。
        let padding = format!("{{\"type\":\"padding\",\"data\":\"{}\"}}", "x".repeat(4096));
        for _ in 0..(3 * transcript::WINDOW as usize / padding.len() + 1) {
            writeln!(file, "{padding}").unwrap();
        }
        writeln!(
            file,
            "{}",
            assistant(json!([{"type":"text","text":"普通任务已完成"}]), 107)
        )
        .unwrap();
        MEMBER_STATUS.lock().unwrap().remove(&sid);
        poll_teams_with_returns(&f.sessions, &f.store, base + 108);
        assert!(!reviews::steer_blocked(&f.store, &sid, &rt.queue.lock().unwrap()).unwrap());
        let timeline = load_events(&f.store, &t.id, 0).unwrap();
        assert!(!serde_json::to_string(&timeline).unwrap().contains(secret));
        assert!(timeline
            .iter()
            .any(|e| e.kind == "member_update" && e.payload["text"] == "普通任务已完成"));
        assert!(notice::pending_notices(&t.id)
            .iter()
            .any(|n| n.summary == "普通任务已完成"));
        notice::clear_notice_memory(&t.id);
    }

    #[test]
    fn background_rounds_and_a_waiting_to_idle_transition_each_project_one_conclusion() {
        use std::io::Write;
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, &Uuid::new_v4().to_string(), 1);
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        wait_started(&fixture, &sid);
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_members SET role = 'member' WHERE team_id = ?1",
                params![team.id],
            )
            .unwrap();
        let runtime = fixture.sessions.live.lock().unwrap()[&sid].clone();
        runtime.registered.store(true, Ordering::Relaxed);
        let conversation = Uuid::new_v4().to_string();
        let info = {
            let mut info = runtime.info.lock().unwrap();
            info.agent = "agy".into();
            info.agent_session_id = Some(conversation.clone());
            info.clone()
        };
        fixture.store.save_session(&info).unwrap();
        insert_task(
            &fixture.store,
            &TeamTask {
                delivered_at: Some(now()),
                finished_at: None,
                id: "running-task".into(),
                team_id: team.id.clone(),
                code: "T01".into(),
                assignee_session_id: Some(sid.clone()),
                title: "执行测试".into(),
                prompt: None,
                status: "running".into(),
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: now(),
                updated_at: now(),
            },
        )
        .unwrap();
        let line_dir = fixture.sessions.statusline_dir().unwrap();
        std::fs::create_dir_all(&line_dir).unwrap();
        std::fs::write(line_dir.join(format!("{sid}.json")), json!({"product":"antigravity","at":now(),"agent_state":"idle","task_count":1,"conversation_id":conversation}).to_string()).unwrap();
        let path = fixture
            ._directory
            .path()
            .join("agy/brain")
            .join(&conversation)
            .join(".system_generated/logs/transcript_full.jsonl");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let state = fixture.sessions.cli_view(&runtime);
        assert_eq!(state.0, CliState::Background);
        runtime.observe_cli(state.0, state.1, now());
        assert!(!try_auto_sleep(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &sid,
            Some(0),
            now() + 600_000
        ));
        for index in 0..2 {
            let text = format!("第 {index} 轮结论");
            let stamp = jiff::Timestamp::now().to_string();
            writeln!(std::fs::OpenOptions::new().create(true).append(true).open(&path).unwrap(), "{}", json!({"step_index":index,"type":"PLANNER_RESPONSE","status":"DONE","source":"MODEL","created_at":stamp,"content":text})).unwrap();
            poll_teams(&fixture.sessions, &fixture.store);
            let cards: Vec<_> = load_events(&fixture.store, &team.id, 0)
                .unwrap()
                .into_iter()
                .filter(|event| event.payload["autoProjected"] == true)
                .collect();
            assert_eq!(cards.len(), index as usize + 1);
            assert_eq!(cards.last().unwrap().payload["text"], text);
            assert_eq!(
                cards.last().unwrap().task_id.as_deref(),
                Some("running-task")
            );
            poll_teams(&fixture.sessions, &fixture.store);
            assert_eq!(
                load_events(&fixture.store, &team.id, 0)
                    .unwrap()
                    .iter()
                    .filter(|event| event.payload["autoProjected"] == true)
                    .count(),
                index as usize + 1
            );
        }
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let (pending, mut receiver) =
            crate::approvals::pending_for_test("approval", json!({"tool_name":"Bash"}));
        runtime.approvals.lock().unwrap().push(pending);
        assert_eq!(member_pending_counts(&runtime).0, 1);
        writeln!(std::fs::OpenOptions::new().append(true).open(&path).unwrap(), "{}", json!({"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","source":"MODEL","created_at":jiff::Timestamp::now().to_string(),"content":"审批后的结论"})).unwrap();
        let conclusions = || {
            load_events(&fixture.store, &team.id, 0)
                .unwrap()
                .into_iter()
                .filter(|event| event.payload["autoProjected"] == true)
                .collect::<Vec<_>>()
        };
        poll_teams(&fixture.sessions, &fixture.store);
        assert_eq!(conclusions().len(), 2);
        crate::approvals::answer(
            &runtime,
            "approval",
            crate::approvals::Decision::Allow,
            None,
            None,
        )
        .unwrap();
        assert!(receiver.try_recv().unwrap().is_some());
        assert_eq!(member_pending_counts(&runtime).0, 0);
        runtime.observe_cli(CliState::Idle, Default::default(), now());
        poll_teams(&fixture.sessions, &fixture.store);
        poll_teams(&fixture.sessions, &fixture.store);
        let cards = conclusions();
        assert_eq!(cards.len(), 3);
        assert_eq!(cards[2].payload["text"], "审批后的结论");
        assert_eq!(cards[2].payload["replyKey"], "step-2");
        assert!(!runtime.ending.load(Ordering::Relaxed));
        clear_turn_tracker(&sid);
        MEMBER_STATUS.lock().unwrap().remove(&sid);
        notice::clear_notice_memory(&team.id);
    }

    /// 一位在做 T01 的 Claude Code 成員，殼層程序充當 CLI：紀錄照 Claude Code 的格式一行一行寫，程序登記
    /// （`sessions/<pid>.json`）的 status 是 CLI 這一刻的忙閒；佇列每秒更新的快取由測試直接指定，
    /// 不靠兩支計時器的時間差。
    struct ClaudeMember {
        f: Fixture,
        team: TeamRecord,
        sid: String,
        rt: Arc<Runtime>,
        conversation: String,
        file: std::fs::File,
    }

    impl ClaudeMember {
        fn start() -> Self {
            use super::tests::task;
            let f = fixture();
            let (team, mut member) = shell_team(&f, &Uuid::new_v4().to_string(), 0);
            let (sid, _) =
                ensure_member_running(&f.sessions, &f.store, &team, &mut member).unwrap();
            wait_started(&f, &sid);
            f.store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_members SET role='member' WHERE team_id=?1",
                    [&team.id],
                )
                .unwrap();
            insert_task(&f.store, &task(&team.id, "assigned", &sid, "running")).unwrap();
            let rt = f.sessions.live.lock().unwrap()[&sid].clone();
            rt.registered.store(true, Ordering::Relaxed);
            let conversation = Uuid::new_v4().to_string();
            {
                let mut info = rt.info.lock().unwrap();
                info.agent = "claude".into();
                info.agent_session_id = Some(conversation.clone());
                f.store.save_session(&info).unwrap();
            }
            let cwd = f.store.projects().unwrap()[0].path.clone();
            let folder = f
                .sessions
                .native
                .projects_dir()
                .join(crate::native::encode_cwd(&cwd));
            std::fs::create_dir_all(&folder).unwrap();
            std::fs::create_dir_all(f.sessions.native.claude_dir.join("sessions")).unwrap();
            let file = std::fs::File::create(folder.join(format!("{conversation}.jsonl"))).unwrap();
            Self {
                f,
                team,
                sid,
                rt,
                conversation,
                file,
            }
        }

        /// CLI 這一刻的忙閒（Claude Code 自己寫的程序登記）。
        fn registry(&self, status: &str) {
            let pid = self.rt.pid.unwrap();
            let started = self.rt.info.lock().unwrap().created_at;
            let path = self
                .f
                .sessions
                .native
                .claude_dir
                .join(format!("sessions/{pid}.json"));
            let value = json!({"pid":pid,"sessionId":self.conversation,"startedAt":started,"status":status,"statusUpdatedAt":now()});
            std::fs::write(path, value.to_string()).unwrap();
        }

        fn write(&mut self, at: u64, mut line: Value) {
            use std::io::Write;
            line["uuid"] = json!(Uuid::new_v4().to_string());
            line["timestamp"] = json!(jiff::Timestamp::from_millisecond(at as i64)
                .unwrap()
                .to_string());
            writeln!(self.file, "{line}").unwrap();
        }

        fn user(&mut self, at: u64, text: &str) {
            self.write(
                at,
                json!({"type":"user","message":{"role":"user","content":text}}),
            );
        }

        /// 一則訊息的一個區塊：Claude Code 每個區塊各寫一行，共用 message.id 與 stop_reason。
        fn block(&mut self, at: u64, message: &str, stop: Option<&str>, block: Value) {
            self.write(
                at,
                json!({"type":"assistant","message":{"role":"assistant","id":message,"stop_reason":stop,"content":[block]}}),
            );
        }

        fn result(&mut self, at: u64, tool: &str) {
            self.write(
                at,
                json!({"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":tool,"content":"ok"}]}}),
            );
        }

        /// 佇列的快取是 `cached` 時輪詢一次，回傳到目前為止自動投影的回合卡（原文、workKind）。
        fn poll(&self, cached: CliState) -> Vec<(String, String)> {
            self.rt.observe_cli(cached, Default::default(), now());
            poll_teams_with_returns(&self.f.sessions, &self.f.store, now());
            load_events(&self.f.store, &self.team.id, 0)
                .unwrap()
                .into_iter()
                .filter(|e| e.kind == "member_update" && e.payload["autoProjected"] == true)
                .map(|e| {
                    let field = |key: &str| e.payload[key].as_str().unwrap_or_default().to_string();
                    (field("text"), field("workKind"))
                })
                .collect()
        }

        fn concluded(&self, text: &str) -> Vec<(String, String)> {
            vec![(text.to_string(), "conclusion".to_string())]
        }
    }

    impl Drop for ClaudeMember {
        fn drop(&mut self) {
            clear_turn_tracker(&self.sid);
            MEMBER_STATUS.lock().unwrap().remove(&self.sid);
            notice::clear_notice_memory(&self.team.id);
        }
    }

    #[test]
    fn a_reply_read_before_the_cached_state_turns_busy_waits_for_the_live_cli() {
        let mut m = ClaudeMember::start();
        let start = now();
        // 派工送進去之後 CLI 登記為忙，佇列每秒更新的快取還是派工前的空閒。
        m.rt.entered.store(start, Ordering::Relaxed);
        m.registry("busy");
        m.user(start + 1, "开始做 T01");
        // 文字那一行先寫出來、還沒標 stop_reason（舊版的寫法），工具那一行還沒寫：紀錄看不出是旁白。
        m.block(
            start + 2,
            "msg_1",
            None,
            json!({"type":"text","text":"先看一下代码"}),
        );
        assert_eq!(m.poll(CliState::Idle), vec![]);
        m.block(
            start + 3,
            "msg_1",
            None,
            json!({"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}),
        );
        m.result(start + 4, "t1");
        m.block(
            start + 5,
            "msg_2",
            Some("end_turn"),
            json!({"type":"text","text":"T01 做完了"}),
        );
        // 最後的回覆寫出來了，CLI 還沒登記回空閒：等它。
        assert_eq!(m.poll(CliState::Idle), vec![]);
        m.registry("idle");
        assert_eq!(m.poll(CliState::Idle), m.concluded("T01 做完了"));
    }

    #[test]
    fn narration_before_a_tool_is_not_a_conclusion_even_while_the_cli_still_looks_idle() {
        let mut m = ClaudeMember::start();
        let start = now();
        m.rt.entered.store(start, Ordering::Relaxed);
        // 程序登記也還沒換成忙：只有紀錄看得出這一輪還在做。
        m.registry("idle");
        m.user(start + 1, "开始做 T01");
        m.block(
            start + 2,
            "msg_1",
            Some("tool_use"),
            json!({"type":"text","text":"开始执行长时间命令。"}),
        );
        assert_eq!(m.poll(CliState::Idle), vec![]);
        m.block(
            start + 3,
            "msg_1",
            Some("tool_use"),
            json!({"type":"tool_use","id":"forever","name":"Bash","input":{"command":"sleep 3600"}}),
        );
        assert_eq!(m.poll(CliState::Idle), vec![]);
        m.result(start + 4, "forever");
        m.block(
            start + 5,
            "msg_2",
            Some("end_turn"),
            json!({"type":"text","text":"命令跑完了"}),
        );
        assert_eq!(m.poll(CliState::Idle), m.concluded("命令跑完了"));
        assert_eq!(m.poll(CliState::Idle).len(), 1);
    }

    #[test]
    fn a_reply_only_turn_concludes_on_the_first_idle_poll() {
        let mut m = ClaudeMember::start();
        let start = now();
        m.rt.entered.store(start, Ordering::Relaxed);
        m.registry("idle");
        m.user(start + 1, "T01 的范围是什么");
        m.block(
            start + 2,
            "msg_1",
            Some("end_turn"),
            json!({"type":"text","text":"只改登录接口"}),
        );
        assert_eq!(m.poll(CliState::Idle), m.concluded("只改登录接口"));
    }

    #[test]
    fn the_last_reply_still_concludes_when_a_queued_message_starts_the_next_turn() {
        let mut m = ClaudeMember::start();
        let start = now();
        m.rt.entered.store(start, Ordering::Relaxed);
        m.registry("idle");
        m.user(start + 1, "开始做 T01");
        m.block(
            start + 2,
            "msg_1",
            Some("end_turn"),
            json!({"type":"text","text":"第一轮做完了"}),
        );
        // 佇列看到空閒就送出排著的下一則（照正式的路徑貼上、按回車）：CLI 已登記為忙，快取還是空閒，
        // 紀錄還沒寫出那一則。
        m.rt.submit("echo next").map_err(|f| f.message()).unwrap();
        m.registry("busy");
        assert_eq!(m.poll(CliState::Idle), m.concluded("第一轮做完了"));
        assert_eq!(m.poll(CliState::Busy).len(), 1);
    }

    #[test]
    fn the_last_reply_still_concludes_when_the_input_card_sends_right_after_it() {
        let mut m = ClaudeMember::start();
        let start = now();
        m.rt.entered.store(start, Ordering::Relaxed);
        m.registry("idle");
        m.user(start + 1, "开始做 T01");
        m.block(
            start + 2,
            "msg_1",
            Some("end_turn"),
            json!({"type":"text","text":"第一轮做完了"}),
        );
        // 對話頁的輸入卡在成員剛做完時立刻送出下一則（不經佇列的等候）：CLI 已登記為忙，快取還是空閒。
        *m.rt.controller.lock().unwrap() = Some("page".into());
        m.rt.submit_from("page", "echo next", true).unwrap();
        m.registry("busy");
        assert_eq!(m.poll(CliState::Idle), m.concluded("第一轮做完了"));
    }

    #[test]
    fn every_cli_keeps_narration_before_a_tool_open_until_the_tool_finishes() {
        let f = fixture();
        let open_after = |agent: &str, lines: &[Value]| -> Vec<bool> {
            let harness = f.sessions.native.harness(agent).unwrap();
            let mut parser = replies::ProjectionParser::new(harness.parser(None));
            let mut turn = replies::ReplyTurn::default();
            lines
                .iter()
                .map(|line| {
                    let mut out = Vec::new();
                    transcript::LineParser::parse_line(
                        &mut parser,
                        line.to_string().as_bytes(),
                        &mut out,
                    );
                    out.iter().for_each(|event| turn.observe(event));
                    turn.open()
                })
                .collect()
        };
        let stamp = "2026-12-17T08:00:00.000Z";
        // Claude Code：同一則訊息的文字與工具各寫一行，stop_reason 都是 tool_use。
        let claude = |kind: &str, message: Value| json!({"type":kind,"uuid":Uuid::new_v4().to_string(),"timestamp":stamp,"message":message});
        assert_eq!(
            open_after(
                "claude",
                &[
                    claude("user", json!({"role":"user","content":"开始做 T01"})),
                    claude(
                        "assistant",
                        json!({"role":"assistant","id":"m1","stop_reason":"tool_use","content":[{"type":"text","text":"我先跑测试。"}]})
                    ),
                    claude(
                        "assistant",
                        json!({"role":"assistant","id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"cargo test"}}]})
                    ),
                    claude(
                        "user",
                        json!({"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]})
                    ),
                    claude(
                        "assistant",
                        json!({"role":"assistant","id":"m2","stop_reason":"end_turn","content":[{"type":"text","text":"测试都通过了。"}]})
                    ),
                ]
            ),
            [false, true, true, false, false]
        );
        // Codex：旁白標 commentary，結論標 final_answer；工具的開始與結果各一行（OSC 7501 只管等確認）。
        let codex =
            |kind: &str, payload: Value| json!({"timestamp":stamp,"type":kind,"payload":payload});
        assert_eq!(
            open_after(
                "codex",
                &[
                    codex(
                        "event_msg",
                        json!({"type":"task_started","turn_id":"turn-1"})
                    ),
                    codex(
                        "event_msg",
                        json!({"type":"user_message","message":"开始做 T01"})
                    ),
                    codex(
                        "event_msg",
                        json!({"type":"agent_message","message":"我先跑测试。","phase":"commentary"})
                    ),
                    codex(
                        "response_item",
                        json!({"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"cargo test\"}"})
                    ),
                    codex(
                        "response_item",
                        json!({"type":"function_call_output","call_id":"c1","output":"ok"})
                    ),
                    codex(
                        "event_msg",
                        json!({"type":"agent_message","message":"测试都通过了。","phase":"final_answer"})
                    ),
                    codex(
                        "event_msg",
                        json!({"type":"task_complete","turn_id":"turn-1","duration_ms":1000})
                    ),
                ]
            ),
            [false, false, true, true, false, false, false]
        );
        // agy：帶工具呼叫的回覆是旁白，工具的結果在下一行；沒有工具的回覆是結論。
        assert_eq!(
            open_after(
                "agy",
                &[
                    json!({"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":stamp,"content":"<USER_REQUEST>\n开始做 T01\n</USER_REQUEST>"}),
                    json!({"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":stamp,"content":"我先跑测试。","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"cargo test\""}}]}),
                    json!({"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":stamp,"content":"ok"}),
                    json!({"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":stamp,"content":"测试都通过了。"}),
                ]
            ),
            [false, true, false, false]
        );
        // agy 的命令進入背景後，模型只寫出一段編的完成通知：旁白不是結論，等真的通知與之後的回覆。
        let task = "11111111-1111-4111-8111-111111111111/task-7";
        let ended = format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-17T08:01:00Z sender={task} priority=MESSAGE_PRIORITY_HIGH content=Task id \"{task}\" finished with result:\nCommand exited with code 0.\n</SYSTEM_MESSAGE>");
        assert_eq!(
            open_after(
                "agy",
                &[
                    json!({"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":stamp,"content":"<USER_REQUEST>\n开始做 T01\n</USER_REQUEST>"}),
                    json!({"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":stamp,"content":"我先跑测试。","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"cargo test\""}}]}),
                    json!({"step_index":3,"source":"MODEL","type":"GENERIC","status":"RUNNING","created_at":stamp,"content":format!("Tool is running as a background task with task id: {task}")}),
                    json!({"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":stamp,"content":format!("user\n{ended}")}),
                    json!({"step_index":5,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":stamp,"content":ended}),
                    json!({"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":stamp,"content":"测试都通过了。"}),
                ]
            ),
            [false, true, true, true, false, false]
        );
    }

    #[test]
    fn auto_sleep_checks_again_once_it_holds_the_team_lock() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-sleep", 1);
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_members SET role = 'member' WHERE team_id = ?1",
                params![team.id],
            )
            .unwrap();
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        wait_started(&fixture, &sid);
        let runtime = fixture.sessions.live.lock().unwrap()[&sid].clone();
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        let later = now() + 10 * 60_000;
        let sleep = || {
            try_auto_sleep(
                &fixture.sessions,
                &fixture.store,
                &team.id,
                &sid,
                Some(0),
                later,
            )
        };

        // 即使 CLI 的快取狀態暫時仍是 Idle，有背景命令或原生背景旗標時也不休眠。
        runtime
            .step
            .lock()
            .unwrap()
            .tasks
            .push(crate::transcript::Background {
                command: "background-test".into(),
                description: None,
                started_at: now(),
                output: None,
            });
        assert!(!sleep());
        runtime.step.lock().unwrap().tasks.clear();
        runtime.cli_extra.lock().unwrap().detail.shells = true;
        assert!(!sleep());
        runtime.cli_extra.lock().unwrap().detail.shells = false;
        *runtime.cli.lock().unwrap() = Some((CliState::Background, 0));
        assert!(!sleep());
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));

        // 剛排進一則訊息：不休眠（休眠會把它標成失敗）。
        let item = runtime
            .queue
            .lock()
            .unwrap()
            .push("新的需求", now())
            .unwrap();
        assert!(!sleep());
        runtime.queue.lock().unwrap().remove(&item.id).unwrap();
        // 輸入框裡打到一半的字：不休眠。
        runtime.typing.store(true, Ordering::Relaxed);
        assert!(!sleep());
        runtime.typing.store(false, Ordering::Relaxed);
        // 派發、喚醒正在進行（拿著 slow）：等下一秒。
        {
            let locks = team_locks(&team.id);
            let _slow = hold(&locks.slow);
            assert!(!sleep());
        }
        // 成員已改指別的會話：不結束這一個。
        replace_member_session(&fixture.store, &team.id, &sid, "other").unwrap();
        assert!(!sleep());
        replace_member_session(&fixture.store, &team.id, "other", &sid).unwrap();
        assert_eq!(runtime.info.lock().unwrap().status, "running");
        assert!(!runtime.ending.load(Ordering::Relaxed));

        // 都確認過才休眠。
        assert!(sleep());
        assert!(runtime.ending.load(Ordering::Relaxed));
        let mut member = load_members(&fixture.store, &team.id).unwrap().remove(0);
        assert!(member.sleeping_at.is_some());

        // 休眠後送訊息：喚醒並送到新的會話。
        let (next, kind) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        assert_eq!(kind, WakeKind::Resumed);
        assert_ne!(next, sid);
        deliver_to_session(&fixture.sessions, &next, "醒来继续").unwrap();
        assert_eq!(queued(&fixture, &next), ["醒来继续"]);
        assert!(load_members(&fixture.store, &team.id).unwrap()[0]
            .sleeping_at
            .is_none());
    }

    #[test]
    fn dispatching_to_a_full_queue_fails_instead_of_pretending() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-full", 10);
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        for n in 0..10 {
            deliver_to_session(&fixture.sessions, &sid, &format!("第 {n} 条")).unwrap();
        }
        let task = tests::task(&team.id, "full-task", &sid, "pending");
        let error = enqueue_test_task(&fixture, &team, &task, "[团队任务 T01] 构建").unwrap_err();
        assert!(load_tasks(&fixture.store, &team.id).unwrap().is_empty());
        assert_eq!(queued(&fixture, &sid).len(), 10);
        assert!(
            error.to_string().starts_with("任务未能派发给成员"),
            "{error}"
        );
    }

    #[test]
    fn interrupting_a_member_presses_its_key_only_mid_turn() {
        let fixture = fixture();
        let (team, mut member) = shell_team(&fixture, "team-stop-key", 10);
        // 還沒啟動的成員：不在跑，不按。
        assert_eq!(
            interrupt_member(
                &fixture.sessions,
                &fixture.store,
                &team.id,
                &member.session_id
            )
            .unwrap(),
            Some(false)
        );
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        wait_started(&fixture, &sid);
        let runtime = fixture.sessions.live.lock().unwrap()[&sid].clone();
        let pressed = || runtime.input_at.load(Ordering::Relaxed);
        let before = pressed();
        // 終端讀不出忙閒、也沒觀察到在做：不按（空著時連按兩次 Ctrl+C 會讓 CLI 退出）。
        let interrupt = || interrupt_member(&fixture.sessions, &fixture.store, &team.id, &sid);
        assert_eq!(interrupt().unwrap(), Some(false));
        for state in [CliState::Idle, CliState::Background] {
            *runtime.cli.lock().unwrap() = Some((state, 0));
            assert_eq!(interrupt().unwrap(), Some(false), "{state:?}");
        }
        assert_eq!(pressed(), before);
        // 正在做、停下來等你：照終端的中斷鍵（Ctrl+C）按一次。
        for state in [CliState::Busy, CliState::Waiting] {
            *runtime.cli.lock().unwrap() = Some((state, 0));
            std::thread::sleep(Duration::from_millis(2));
            let at = pressed();
            assert_eq!(interrupt().unwrap(), Some(true), "{state:?}");
            assert!(pressed() > at, "{state:?}");
        }
        // 不是這個團隊的成員：None（接口回 404）。
        assert_eq!(
            interrupt_member(&fixture.sessions, &fixture.store, &team.id, "s-nobody").unwrap(),
            None
        );
        // 會話結束之後：不在跑，不按。殼層剛收到 Ctrl+C、還在處理時收到結束的訊號偶爾不結束，先等它回到
        // 提示字元（見 `Runtime::wait_shell_ready`）。
        runtime.wait_shell_ready();
        *runtime.cli.lock().unwrap() = Some((CliState::Busy, 0));
        fixture.sessions.terminate(&sid).unwrap();
        wait_ended(&fixture, &sid);
        assert_eq!(interrupt().unwrap(), Some(false));
    }

    /// 統籌是在跑的終端（收過團隊說明）、另有兩位成員與分給他們的進行中任務（T01、T02）：測試通知統籌。成員只是資料，
    /// 不必啟動。
    fn notice_team(fixture: &Fixture, id: &str) -> (TeamRecord, String, Vec<TeamMemberRecord>) {
        let (team, mut leader) = shell_team(fixture, id, 0);
        let (sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut leader).unwrap();
        wait_started(fixture, &sid);
        set_briefed(&fixture.store, &team.id, &sid, Some(now())).unwrap();
        let mut members = Vec::new();
        for (index, name) in ["前端", "测试"].into_iter().enumerate() {
            let member = TeamMemberRecord {
                team_id: id.into(),
                session_id: format!("s-{id}-{index}"),
                display_name: name.into(),
                role: "member".into(),
                use_worktree: false,
                sort_order: index as i64 + 1,
                agent: "shell".into(),
                args: Vec::new(),
                profile: None,
                context_window: None,
                role_prompt: None,
                sleeping_at: None,
                vacation_since: None,
                vacation_until: None,
                color_index: None,
            };
            insert_member(&fixture.store, &member).unwrap();
            insert_task(
                &fixture.store,
                &TeamTask {
                    delivered_at: None,
                    finished_at: None,
                    id: format!("{id}-t{index}"),
                    team_id: id.into(),
                    code: format!("T{:02}", index + 1),
                    assignee_session_id: Some(member.session_id.clone()),
                    title: format!("任务{}", index + 1),
                    prompt: None,
                    status: "running".into(),
                    worktree_branch: None,
                    requirement_id: None,
                    batch_id: None,
                    rework_of: None,
                    notify_progress: false,
                    latest_review_result: None,
                    created_at: now(),
                    updated_at: now(),
                },
            )
            .unwrap();
            members.push(member);
        }
        (team, sid, members)
    }

    /// 時間線上跟通知有關的那幾句。
    fn notice_lines(fixture: &Fixture, team_id: &str) -> Vec<String> {
        load_events(&fixture.store, team_id, 0)
            .unwrap()
            .into_iter()
            .filter(|e| e.payload["notice"] == json!(true))
            .map(|e| e.payload["text"].as_str().unwrap_or_default().to_string())
            .collect()
    }

    /// 模擬 CLI 實際收到通知：記時間線後結束該佇列項目，順序與 `queue::deliver` 相同。
    fn complete_queued_notice_delivery(fixture: &Fixture, session: &str) {
        let runtime = running_runtime(&fixture.sessions, session).unwrap();
        let item = runtime
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .rev()
            .find(|item| item.team_notice.is_some())
            .unwrap()
            .clone();
        notice_delivered(
            &fixture.store,
            session,
            &item.id,
            now(),
            item.team_notice.as_ref().unwrap(),
        )
        .unwrap();
        runtime
            .queue
            .lock()
            .unwrap()
            .finish(&item.id, None)
            .unwrap();
    }

    fn turn_notice(member: &TeamMemberRecord, task: &TeamTask, summary: &str) -> Notice {
        Notice::new(NoticeKind::Turn, member, Some(task)).summary(summary)
    }

    #[test]
    fn role_notice_metadata_follows_the_continuation_that_contains_it() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "team-role-continued-notice");
        let member = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|member| member.session_id == leader)
            .unwrap();
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[0],
            Notice::role_updated(&members[0], "负责实现"),
        ));
        // 角色通知開頭落在續段，但位置仍小於 TEXT_LIMIT，不能用未扣續段標題的大小定位。
        let heading = "【团队说明】";
        let preface = format!(
            "{heading}{}{}",
            "說".repeat(chunk_chars() + 2 - heading.chars().count()),
            notice::USER_LINE,
        );
        deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &member,
            Some(&preface),
            "使用者的問題",
            None,
        )
        .unwrap();
        let runtime = running_runtime(&fixture.sessions, &leader).unwrap();
        let queue = runtime.queue.lock().unwrap();
        let parts = queue.items();
        assert_eq!(parts.len(), 3);
        assert!(parts[0].team_notice.is_none());
        assert!(parts[1].text.starts_with(CONTINUED_HEAD));
        assert!(parts[1].text.contains("【团队通知】"));
        let delivered = parts[1].team_notice.as_ref().unwrap();
        assert_eq!(delivered.payload["entries"][0]["kind"], "role_updated");
        assert_eq!(delivered.payload["withMessage"], true);
        assert_eq!(parts[2].text, "使用者的問題");
        assert!(parts[2].team_notice.is_none());
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn verification_poll_releases_an_inactive_member_even_when_the_lookup_fails() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "verify-no-runtime");
        let worker = &members[0];
        assert!(running_runtime(&fixture.sessions, &worker.session_id).is_none());
        let t = now();
        queue_notice(
            &fixture.store,
            &team,
            worker,
            Notice::verification(worker, "failed-lookup", "验证通过", Some(false)),
        );
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch("DROP TABLE team_verify")
            .unwrap();
        let step = |at| notice_step(&fixture.sessions, &fixture.store, &team, at);
        assert_eq!(step(t), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        assert_eq!(step(t + notice::NOTICE_SETTLE_MS), NoticeStep::Done);
        let queued = queued(&fixture, &leader);
        assert_eq!(queued.len(), 1, "{queued:?}");
        assert!(queued[0].contains("验证通过"));
        // 此測試移除了工作表，不能把通知真的交給送達回呼。
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn notices_reach_an_idle_leader_as_one_message_and_wait_while_it_works() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "team-notice");
        let tasks = load_tasks(&fixture.store, &team.id).unwrap();
        let runtime = fixture.sessions.live.lock().unwrap()[&leader].clone();
        *runtime.cli.lock().unwrap() = Some((CliState::Busy, 0));
        for (member, task) in members.iter().zip(&tasks) {
            assert!(queue_notice(
                &fixture.store,
                &team,
                member,
                turn_notice(member, task, "已完成")
            ));
        }
        let step = || notice_step(&fixture.sessions, &fixture.store, &team, now());
        // 剛做完：等一陣，看還有沒有人做完。
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        assert_eq!(step(), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        // 統籌正在工作、等你處理：不插進它這一輪。
        for state in [CliState::Busy, CliState::Waiting] {
            *runtime.cli.lock().unwrap() = Some((state, 0));
            assert_eq!(step(), NoticeStep::Done);
            assert!(queued(&fixture, &leader).is_empty(), "{state:?}");
        }
        // 統籌停在輸入框但仍有背景命令、背景工作或等待背景子代理（Background）：模型可接收輸入，兩位成員合成一則照常送進佇列。
        runtime.observe_cli(
            CliState::Background,
            crate::harness::CliDetail {
                agents: 1,
                workflows: 0,
                shells: true,
                prompt: None,
                wait_grace_since: None,
                ..Default::default()
            },
            now(),
        );
        assert_eq!(step(), NoticeStep::Done);
        let items = queued(&fixture, &leader);
        assert_eq!(items.len(), 1, "{items:?}");
        assert!(items[0].starts_with("【团队通知】"), "{}", items[0]);
        assert!(
            items[0].contains(
                "1. 「前端」完成了任务 T01「任务1」的一轮工作。\n\n   结论：\n\n   已完成"
            ) && items[0].contains("2. 「测试」完成了任务 T02「任务2」的一轮工作。"),
            "{}",
            items[0]
        );
        assert!(items[0].contains("team report --task T02 --status done"));
        assert!(notice_lines(&fixture, &team.id).is_empty());
        complete_queued_notice_delivery(&fixture, &leader);
        assert_eq!(
            notice_lines(&fixture, &team.id),
            ["已通知统筹 2 条成员进展：「前端」T01、「测试」T02"]
        );
        // Background 轉 Idle 後不會重複送出。
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, now()));
        notice::age_notices(&team.id, notice::NOTICE_MAX_WAIT_MS);
        assert_eq!(step(), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());

        // 統籌已經驗收的任務：還沒送出的那一輪不再送。
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[0],
            turn_notice(&members[0], &tasks[0], "第二轮")
        ));
        {
            let conn = fixture.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_tasks SET status = 'done' WHERE id = ?1",
                params![tasks[0].id],
            )
            .unwrap();
        }
        append_event(
            &fixture.store,
            &team.id,
            "task_done",
            Some(&leader),
            Some(&tasks[0].id),
            json!({ "text": "验收通过" }),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(step(), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        assert!(notice::pending_notices(&team.id).is_empty());

        // 統籌還沒收到團隊說明（從頁面喚醒的）：說明接在前面，通知不是你的訊息，不寫「以下是用户的消息」。
        set_briefed(&fixture.store, &team.id, &leader, None).unwrap();
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[1],
            turn_notice(&members[1], &tasks[1], "第二轮")
        ));
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(step(), NoticeStep::Done);
        let items = queued(&fixture, &leader);
        assert_eq!(items.len(), 1, "{items:?}");
        assert!(
            items[0].starts_with("【团队说明】")
                && items[0].contains("\n【团队通知】")
                && !items[0].contains(notice::USER_LINE),
            "{}",
            items[0]
        );
        assert!(!needs_briefing(&fixture.store, &team.id, &leader));
        complete_queued_notice_delivery(&fixture, &leader);

        // 統籌停在輸入框但仍有 step.tasks（等待背景子代理／背景工作，經 cli_view 升為 Background）：同樣照常接收自動通知。
        {
            let conv = Uuid::new_v4().to_string();
            let mut info = runtime.info.lock().unwrap();
            info.agent = "agy".into();
            info.agent_session_id = Some(conv.clone());
            let saved = info.clone();
            drop(info);
            fixture.store.save_session(&saved).unwrap();
            let line_dir = fixture.sessions.statusline_dir().unwrap();
            std::fs::create_dir_all(&line_dir).unwrap();
            std::fs::write(
                line_dir.join(format!("{leader}.json")),
                json!({
                    "product": "antigravity",
                    "at": now(),
                    "agent_state": "idle",
                    "conversation_id": conv,
                })
                .to_string(),
            )
            .unwrap();
        }
        runtime
            .step
            .lock()
            .unwrap()
            .tasks
            .push(crate::transcript::Background {
                command: "subagent-research".into(),
                description: None,
                started_at: now(),
                output: None,
            });
        let (cli, detail) = fixture.sessions.cli_view(&runtime);
        assert_eq!(cli, CliState::Background);
        runtime.observe_cli(cli, detail, now());
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[1],
            turn_notice(&members[1], &tasks[1], "子代理期间送达")
        ));
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(step(), NoticeStep::Done);
        let items = queued(&fixture, &leader);
        assert_eq!(items.len(), 1, "{items:?}");
        assert!(items[0].contains("子代理期间送达"));
        complete_queued_notice_delivery(&fixture, &leader);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn a_sleeping_leader_is_woken_but_an_ended_one_waits_for_your_next_message() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "team-wake");
        let tasks = load_tasks(&fixture.store, &team.id).unwrap();
        // 團隊自動休眠的統籌：在背景喚醒再送。
        fixture.sessions.terminate(&leader).unwrap();
        wait_ended(&fixture, &leader);
        set_member_sleeping(&fixture.store, &team.id, &leader, Some(now())).unwrap();
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[0],
            turn_notice(&members[0], &tasks[0], "已完成")
        ));
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        // 對合批門檻使用明確的測試時點，和真實 shell 的排程、毫秒讀值分開。
        let step = || {
            notice_step(
                &fixture.sessions,
                &fixture.store,
                &team,
                now().saturating_add(notice::NOTICE_SETTLE_MS),
            )
        };
        assert_eq!(step(), NoticeStep::Wake);
        // 正在喚醒：不再叫一次。
        assert_eq!(step(), NoticeStep::Done);
        wake_and_notify(&fixture.sessions, &fixture.store, &team.id);
        let woken = member_session(&fixture, &team.id);
        assert_ne!(woken, leader);
        let items = queued(&fixture, &woken);
        assert!(
            items
                .iter()
                .any(|item| item.starts_with("【团队通知】") && item.contains("「前端」")),
            "{items:?}"
        );
        complete_queued_notice_delivery(&fixture, &woken);
        let texts: Vec<String> = load_events(&fixture.store, &team.id, 0)
            .unwrap()
            .iter()
            .map(|e| e.payload["text"].as_str().unwrap_or_default().to_string())
            .collect();
        assert!(
            texts.contains(&"已自动恢复成员「Leader」的休眠会话".to_string()),
            "{texts:?}"
        );
        assert!(texts.contains(&"已通知统筹：「前端」完成了 T01 的一轮工作".to_string()));

        // 你結束的統籌（不是休眠）：不替你啟動，暫存，時間線只寫一次。
        wait_started(&fixture, &woken);
        fixture.sessions.terminate(&woken).unwrap();
        wait_ended(&fixture, &woken);
        assert!(queue_notice(
            &fixture.store,
            &team,
            &members[1],
            turn_notice(&members[1], &tasks[1], "已完成")
        ));
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(step(), NoticeStep::Done);
        assert_eq!(step(), NoticeStep::Done);
        let held = notice_lines(&fixture, &team.id)
            .iter()
            .filter(|line| line.as_str() == "统筹未在运行，成员的进展已暂存，统筹恢复后将另行通知")
            .count();
        assert_eq!(held, 1);
        assert_eq!(member_session(&fixture, &team.id), woken);
        // 恢復後，使用者訊息先排入；答覆後進展才另送。
        let mut member = load_members(&fixture.store, &team.id).unwrap().remove(0);
        let (resumed, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut member).unwrap();
        deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &member,
            None,
            "继续",
            None,
        )
        .unwrap();
        assert_eq!(step(), NoticeStep::Done);
        assert_eq!(queued(&fixture, &resumed), ["继续"]);
        assert_eq!(notice::pending_notices(&team.id).len(), 1);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn after_ten_automatic_notices_in_a_row_the_leader_is_left_alone_until_you_act() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "team-loop");
        let tasks = load_tasks(&fixture.store, &team.id).unwrap();
        let runtime = fixture.sessions.live.lock().unwrap()[&leader].clone();
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        let step = || notice_step(&fixture.sessions, &fixture.store, &team, now());

        // 連續自動通知無 10 則上限：第 1 至第 20 則（含第 11、第 20 則）全部照常送出，不產生暫停提示。
        for round in 1..=20 {
            let mut work = tests::task(
                &team.id,
                &format!("round-task-{round}"),
                &members[0].session_id,
                "running",
            );
            work.code = format!("T{round:02}");
            insert_task(&fixture.store, &work).unwrap();
            assert!(queue_notice(
                &fixture.store,
                &team,
                &members[0],
                turn_notice(&members[0], &work, &format!("第 {round} 轮完成")),
            ));
            notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
            assert_eq!(step(), NoticeStep::Done);
            let items = queued(&fixture, &leader);
            assert_eq!(items.len(), 1, "第 {round} 则自动通知应照常排入队列");
            assert!(items[0].contains(&format!("第 {round} 轮完成")));
            complete_queued_notice_delivery(&fixture, &leader);
        }
        let lines = notice_lines(&fixture, &team.id);
        assert_eq!(lines.len(), 20);
        assert!(
            lines
                .iter()
                .all(|line| !line.contains("已连续 10 次自动通知统筹")),
            "{lines:?}"
        );

        // 使用者發訊息期間：舊 Idle／Background 讀數不趁空檔搶送，Busy／Waiting 暫存；
        // 本輪結束進到新 Background（或 Idle）時立即獨立補送，之後轉 Idle 不重送。
        for n in [
            turn_notice(&members[0], &tasks[0], "又做完一轮"),
            Notice::new(NoticeKind::Blocked, &members[1], Some(&tasks[1])).summary("等待测试资料"),
            Notice::new(NoticeKind::Verify, &members[1], None).summary("验证通过"),
            Notice::new(NoticeKind::Deleted, &members[1], None),
        ] {
            assert!(queue_notice(&fixture.store, &team, &members[1], n));
        }
        let member = load_members(&fixture.store, &team.id).unwrap().remove(0);
        let question = "请先答复我的问题";
        deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &member,
            None,
            question,
            None,
        )
        .unwrap();
        let at = now() + notice::NOTICE_SETTLE_MS;
        let step_at = |at| notice_step(&fixture.sessions, &fixture.store, &team, at);
        assert_eq!(step_at(at), NoticeStep::Done);
        assert_eq!(queued(&fixture, &leader), [question]);
        let input = {
            let mut queue = runtime.queue.lock().unwrap();
            assert!(queue.next(CliState::Idle, at).is_none());
            let sent = queue.next(CliState::Idle, at).unwrap();
            assert_eq!(sent.text, question);
            assert!(sent.team_notice.is_none());
            queue.finish(&sent.id, None).unwrap();
            sent
        };
        assert!(runtime
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .all(|item| item.id != input.id));
        runtime.entered.store(at, Ordering::Relaxed);
        // CLI 仍是 entered 之前的舊 Idle／Background 讀數時不能趁空檔送；接手後 Busy／Waiting 也要等這輪結束。
        for stale in [CliState::Idle, CliState::Background] {
            *runtime.cli.lock().unwrap() = Some((stale, at));
            assert_eq!(step_at(at + 1), NoticeStep::Done);
            assert!(queued(&fixture, &leader).is_empty(), "{stale:?}");
        }
        for cli in [CliState::Busy, CliState::Waiting] {
            *runtime.cli.lock().unwrap() = Some((cli, at + 1));
            assert_eq!(step_at(at + 2), NoticeStep::Done);
            assert!(queued(&fixture, &leader).is_empty());
        }
        assert_eq!(notice::pending_notices(&team.id).len(), 4);
        // 統籌完成這一輪但仍有背景命令（新 Background，since > entered）：立即送進佇列。
        *runtime.cli.lock().unwrap() = Some((CliState::Background, at + 3));
        assert_eq!(step_at(at + 3), NoticeStep::Done);
        let items = queued(&fixture, &leader);
        assert_eq!(items.len(), 1);
        assert!(items[0].starts_with("【团队通知】"));
        for text in ["又做完一轮", "等待测试资料", "验证通过", "用户已删除"] {
            assert!(items[0].contains(text), "{items:?}");
        }
        assert!(!items[0].contains(question) && !items[0].contains(notice::USER_LINE));
        complete_queued_notice_delivery(&fixture, &leader);
        assert!(notice::pending_notices(&team.id).is_empty());
        // 背景命令結束轉 Idle 不重送。
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, at + 4));
        assert_eq!(step_at(at + 4), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn a_user_followup_is_delivered_before_the_next_automatic_notice_batch() {
        let fixture = fixture();
        let (team, leader, members) = notice_team(&fixture, "team-notice-followup");
        let runtime = running_runtime(&fixture.sessions, &leader).unwrap();
        let lead = load_members(&fixture.store, &team.id).unwrap().remove(0);
        let worker = &members[0];
        for number in 0..11 {
            let task = tests::task(
                &team.id,
                &format!("blocked-{number}"),
                &worker.session_id,
                "blocked",
            );
            assert!(queue_notice(
                &fixture.store,
                &team,
                worker,
                Notice::new(NoticeKind::Blocked, worker, Some(&task)),
            ));
        }
        notice::leader_user_message_queued(&team.id);
        let step = |at| notice_step(&fixture.sessions, &fixture.store, &team, at);
        let at = now() + notice::NOTICE_SETTLE_MS;
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, 0));
        assert_eq!(step(at), NoticeStep::Done);
        assert_eq!(queued(&fixture, &leader).len(), 1);
        assert_eq!(notice::pending_notices(&team.id).len(), 1);
        // 即使統籌仍顯示空閒，第一批待送與傳送中都不能再排下一批。
        assert_eq!(step(at + 1), NoticeStep::Done);
        assert_eq!(queued(&fixture, &leader).len(), 1);
        let next = |cli, at| runtime.queue.lock().unwrap().next(cli, at);
        assert!(next(CliState::Idle, at + 2).is_none());
        let first = next(CliState::Idle, at + 3).unwrap();
        assert_eq!(
            first.team_notice.unwrap().payload["entries"]
                .as_array()
                .unwrap()
                .len(),
            10
        );
        assert_eq!(step(at + 4), NoticeStep::Done);
        assert_eq!(queued(&fixture, &leader).len(), 1);

        let question = "请先回答我的追问";
        deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &lead,
            None,
            question,
            None,
        )
        .unwrap();
        complete_queued_notice_delivery(&fixture, &leader);
        assert!(next(CliState::Busy, at + 5).is_none());
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, at + 6));
        assert_eq!(step(at + 6), NoticeStep::Done);
        assert_eq!(queued(&fixture, &leader), [question]);
        assert!(next(CliState::Idle, at + 6).is_none());
        let answered = next(CliState::Idle, at + 7).unwrap();
        assert_eq!(answered.text, question);
        assert!(answered.team_notice.is_none());
        runtime
            .queue
            .lock()
            .unwrap()
            .finish(&answered.id, None)
            .unwrap();
        runtime.entered.store(at + 7, Ordering::Relaxed);
        assert_eq!(step(at + 8), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        *runtime.cli.lock().unwrap() = Some((CliState::Busy, at + 9));
        assert_eq!(step(at + 9), NoticeStep::Done);
        assert!(queued(&fixture, &leader).is_empty());
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, at + 10));
        assert_eq!(step(at + 10), NoticeStep::Done);
        let queue = runtime.queue.lock().unwrap();
        assert_eq!(queue.items().len(), 1);
        let last = queue.items()[0].team_notice.as_ref().unwrap();
        assert_eq!(last.payload["entries"].as_array().unwrap().len(), 1);
        assert!(notice::pending_notices(&team.id).is_empty());
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn member_vacation_handles_sleep_parked_tasks_reassign_manual_and_restart_expiry() {
        let fixture = fixture();
        let (team, mut leader) = shell_team(&fixture, "team-vac-life", 0);
        let mut worker = TeamMemberRecord {
            team_id: team.id.clone(),
            session_id: new_pending_session_id(),
            display_name: "开发".into(),
            role: "member".into(),
            use_worktree: false,
            sort_order: 1,
            agent: "shell".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            sleeping_at: None,
            vacation_since: None,
            vacation_until: None,
            color_index: None,
        };
        let mut peer = TeamMemberRecord {
            team_id: team.id.clone(),
            session_id: new_pending_session_id(),
            display_name: "替补".into(),
            role: "member".into(),
            use_worktree: false,
            sort_order: 2,
            agent: "shell".into(),
            args: Vec::new(),
            profile: None,
            context_window: None,
            role_prompt: None,
            sleeping_at: None,
            vacation_since: None,
            vacation_until: None,
            color_index: None,
        };
        insert_member(&fixture.store, &worker).unwrap();
        insert_member(&fixture.store, &peer).unwrap();
        let (leader_sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut leader).unwrap();
        let (worker_sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut worker).unwrap();
        let (peer_sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut peer).unwrap();
        wait_started(&fixture, &leader_sid);
        wait_started(&fixture, &worker_sid);
        wait_started(&fixture, &peer_sid);

        // 1. 統籌不能休假，過去時間被拒。
        let t0 = now();
        assert!(set_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &leader_sid,
            None,
            t0
        )
        .is_err());
        assert!(set_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &worker_sid,
            Some(t0),
            t0
        )
        .is_err());

        // 2. 閒置時開始休假 -> 立即休眠。
        let rt = running_runtime(&fixture.sessions, &worker_sid).unwrap();
        *rt.cli.lock().unwrap() = Some((CliState::Idle, t0));
        set_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &worker_sid,
            None,
            t0,
        )
        .unwrap();
        let member = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        assert!(member.on_vacation());
        assert!(member.sleeping_at.is_some());
        assert!(running_runtime(&fixture.sessions, &member.session_id).is_none());

        // 休假中不允許自動流程喚醒，且手動銷假（無擱置任務）不會多餘啟動會話。
        assert_eq!(
            resume_parked_tasks(
                &fixture.sessions,
                &fixture.store,
                &team.id,
                &member.session_id
            )
            .unwrap(),
            0
        );
        clear_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &member.session_id,
            t0 + 1_000,
        )
        .unwrap();
        assert!(running_runtime(&fixture.sessions, &member.session_id).is_none());

        // 3. 工作中開始休假：不打斷本輪，但排隊中的 T02、T03 被擱置移出即時佇列；本輪結束後自動休眠。
        let mut worker = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        let (worker_sid, _) =
            ensure_member_running(&fixture.sessions, &fixture.store, &team, &mut worker).unwrap();
        wait_started(&fixture, &worker_sid);
        let rt = running_runtime(&fixture.sessions, &worker_sid).unwrap();
        *rt.cli.lock().unwrap() = Some((CliState::Busy, t0 + 2_000));
        let add_pending_task = |code: &str, title: &str| {
            let prompt = task_text(code, title, Some("具体内容"));
            let task = TeamTask {
                delivered_at: None,
                finished_at: None,
                id: format!("tk-{code}"),
                team_id: team.id.clone(),
                code: code.into(),
                assignee_session_id: Some(worker_sid.clone()),
                title: title.into(),
                prompt: Some("具体内容".into()),
                status: "pending".into(),
                worktree_branch: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                notify_progress: false,
                latest_review_result: None,
                created_at: t0 + 2_000,
                updated_at: t0 + 2_000,
            };
            enqueue_test_task(&fixture, &team, &task, &prompt).unwrap();
            task
        };
        let t02 = add_pending_task("T02", "可转派任务");
        let t03 = add_pending_task("T03", "回归后送达");
        let initial =
            attempts::status(&fixture.store, &team.id, std::slice::from_ref(&t03)).unwrap();
        assert_eq!(queued(&fixture, &worker_sid).len(), 2);

        let until = t0 + 300_000;
        set_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &worker_sid,
            Some(until),
            t0 + 3_000,
        )
        .unwrap();
        // 正在工作不打斷，但排隊中的 T02、T03 已移出即時佇列（擱置於 team_tasks）。
        assert!(running_runtime(&fixture.sessions, &worker_sid).is_some());
        assert!(queued(&fixture, &worker_sid).is_empty());
        assert_eq!(
            parked_pending_tasks(&fixture.store, &team.id, &worker_sid)
                .unwrap()
                .len(),
            2
        );
        // 通知統籌列出被擱置的 T02、T03。
        let pending_notices = notice::pending_notices(&team.id);
        assert!(
            pending_notices
                .iter()
                .any(|n| n.kind == NoticeKind::VacationStarted
                    && n.summary.contains("T02「可转派任务」")
                    && n.summary.contains("T03「回归后送达」")),
            "{pending_notices:?}"
        );

        // 本輪結束（切回 Idle）：poll_teams 自動讓該成員休眠（即便 idle_sleep_minutes == 0）。
        *rt.cli.lock().unwrap() = Some((CliState::Idle, t0 + 4_000));
        let _ = poll_teams_with_returns(&fixture.sessions, &fixture.store, t0 + 5_000);
        assert!(running_runtime(&fixture.sessions, &worker_sid).is_none());
        let sleeping_worker = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        assert!(sleeping_worker.sleeping_at.is_some());

        // 轉派走 T02 後，T02 不再留在原成員的擱置清單；手動銷假後只喚醒送達 T03。
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET assignee_session_id = ?1 WHERE id = ?2",
                params![peer_sid, t02.id],
            )
            .unwrap();
        clear_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &worker_sid,
            t0 + 6_000,
        )
        .unwrap();
        let resumed_worker = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        assert!(!resumed_worker.on_vacation());
        assert!(running_runtime(&fixture.sessions, &resumed_worker.session_id).is_some());
        let sent = queued(&fixture, &resumed_worker.session_id);
        assert_eq!(sent.len(), 1, "{sent:?}");
        assert!(sent[0].contains(&t03.code), "{sent:?}");
        assert!(!sent[0].contains(&t02.code), "{sent:?}");
        let resumed =
            attempts::status(&fixture.store, &team.id, std::slice::from_ref(&t03)).unwrap();
        assert_eq!(resumed[0]["attempt"]["kind"], "resume");
        assert_eq!(
            resumed[0]["attempt"]["parentAttemptId"],
            initial[0]["attempt"]["attemptId"]
        );
        assert_eq!(
            resumed[0]["attempt"]["queueId"],
            running_runtime(&fixture.sessions, &resumed_worker.session_id)
                .unwrap()
                .queue
                .lock()
                .unwrap()
                .items()[0]
                .id
        );

        // 4. 到期自動回歸在後端重啟（重新打開同一個資料庫）後依然有效。銷假時恢復的殼層等它回到提示字元
        // 再讓它休眠：剛啟動時收到結束的訊號偶爾不結束，之後恢復送達 T04 會一直等它收尾。
        let worker_after_resume = resumed_worker.session_id.clone();
        wait_started(&fixture, &worker_after_resume);
        let t04_prompt = task_text("T04", "重启后回归送达", None);
        let t04 = TeamTask {
            delivered_at: None,
            finished_at: None,
            id: "tk-T04".into(),
            team_id: team.id.clone(),
            code: "T04".into(),
            assignee_session_id: Some(worker_after_resume.clone()),
            title: "重启后回归送达".into(),
            prompt: None,
            status: "pending".into(),
            worktree_branch: None,
            requirement_id: None,
            batch_id: None,
            rework_of: None,
            notify_progress: false,
            latest_review_result: None,
            created_at: t0 + 7_000,
            updated_at: t0 + 7_000,
        };
        enqueue_test_task(&fixture, &team, &t04, &t04_prompt).unwrap();
        // 先清掉剛才 T03 的佇列與狀態，設成閒置後進入有到期時間的休假（立即休眠並擱置 T04）。
        let rt2 = running_runtime(&fixture.sessions, &worker_after_resume).unwrap();
        let q3_id: Option<String> = fixture
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT queue_id FROM team_tasks WHERE id = ?1",
                params![t03.id],
                |row| row.get(0),
            )
            .unwrap();
        if let Some(qid) = q3_id {
            let _ = rt2.queue.lock().unwrap().remove(&qid);
        }
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET status = 'done', queue_id = NULL WHERE id = ?1",
                params![t03.id],
            )
            .unwrap();
        *rt2.cli.lock().unwrap() = Some((CliState::Idle, t0 + 8_000));
        let expire_at = t0 + 120_000;
        set_member_vacation_at(
            &fixture.sessions,
            &fixture.store,
            &team.id,
            &worker_after_resume,
            Some(expire_at),
            t0 + 8_000,
        )
        .unwrap();
        assert!(running_runtime(&fixture.sessions, &worker_after_resume).is_none());

        // 模擬後端重啟：重新打開同一份 SQLite 資料庫，清掉記憶體通知與追蹤狀態。
        let reopened_store =
            Arc::new(Store::open(&fixture._directory.path().join("data")).unwrap());
        notice::clear_notice_memory(&team.id);
        clear_turn_tracker(&worker_after_resume);

        // 到期前輪詢：不回歸、不喚醒。
        let (_, early_returns) =
            poll_teams_with_returns(&fixture.sessions, &reopened_store, expire_at - 1_000);
        assert!(early_returns.is_empty());
        let still_vac = load_members(&reopened_store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        assert!(still_vac.on_vacation());

        // 到期後輪詢：自動銷假、寫入到期回歸事件與通知、回傳需恢復送達 T04 的成員。
        let (_, due_returns) =
            poll_teams_with_returns(&fixture.sessions, &reopened_store, expire_at);
        assert_eq!(
            due_returns,
            vec![(team.id.clone(), worker_after_resume.clone())]
        );
        let returned = load_members(&reopened_store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        assert!(!returned.on_vacation());
        let events = load_events(&reopened_store, &team.id, 0).unwrap();
        assert!(
            events.iter().any(|ev| {
                ev.payload["vacationAction"] == "end"
                    && ev.payload["reason"] == "expired"
                    && ev.payload["text"]
                        .as_str()
                        .is_some_and(|t| t.contains("已销假") && t.contains("到期回归"))
            }),
            "{events:?}"
        );
        let resumed_count = resume_parked_tasks(
            &fixture.sessions,
            &reopened_store,
            &team.id,
            &worker_after_resume,
        )
        .unwrap();
        assert_eq!(resumed_count, 1);
        let back_member = load_members(&reopened_store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "开发")
            .unwrap();
        let after_restart_queued = queued(&fixture, &back_member.session_id);
        assert_eq!(after_restart_queued.len(), 1, "{after_restart_queued:?}");
        assert!(after_restart_queued[0].contains("T04"));

        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn leader_takeover_between_precheck_and_delivery_rejects_enqueue() {
        let fixture = fixture();
        let (team, sid, _) = notice_team(&fixture, "leader-atomic");
        let leader = load_members(&fixture.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.role == "leader")
            .unwrap();
        let runtime = running_runtime(&fixture.sessions, &sid).unwrap();
        runtime.attend(crate::sessions::Attendee {
            id: "att-a".into(),
            device: "cred-a".into(),
            name: "设备A".into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: Some("page-a".into()),
            owner_key: Some("owner-a".into()),
        });
        runtime.attend(crate::sessions::Attendee {
            id: "att-b".into(),
            device: "cred-b".into(),
            name: "设备B".into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: Some("page-b".into()),
            owner_key: Some("owner-b".into()),
        });
        runtime.claim_control("att-a", true);

        // A 先通過 `send_message` 的初查，隨後 B 在投遞入列前接管統籌輸入權：最終入列必須拒絕 A，佇列保持為空。
        verify_leader_input_permission(
            &fixture.sessions,
            &fixture.store,
            &leader,
            "cred-a",
            Some("page-a"),
            Some("owner-a"),
        )
        .unwrap();
        runtime.claim_control("att-b", true);

        let err = deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &leader,
            None,
            "旧持有者在被接管后不应入列",
            Some(LeaderInputAuth {
                credential_id: "cred-a",
                page: Some("page-a"),
                owner_key: Some("owner-a"),
                freshly_woken: false,
            }),
        )
        .unwrap_err();
        assert_eq!(
            err.downcast_ref::<LeaderControlDenial>(),
            Some(&LeaderControlDenial::Occupied)
        );
        assert!(queued(&fixture, &sid).is_empty());

        deliver_team_user_message_guarded(
            &fixture.sessions,
            &fixture.store,
            &team,
            &leader,
            None,
            "接管后的新持有者消息",
            Some(LeaderInputAuth {
                credential_id: "cred-b",
                page: Some("page-b"),
                owner_key: Some("owner-b"),
                freshly_woken: false,
            }),
        )
        .unwrap();
        assert_eq!(queued(&fixture, &sid), ["接管后的新持有者消息"]);
        notice::clear_notice_memory(&team.id);
        fixture.sessions.terminate(&sid).unwrap();
        wait_ended(&fixture, &sid);
    }

    #[tokio::test]
    async fn task_reaches_three_notice_limit_pauses_for_user_and_resumes_on_report_retry_or_assign()
    {
        struct StateFixture {
            _dir: tempfile::TempDir,
            state: Arc<AppState>,
            project_id: String,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let app_dir = dir.path().join("app");
        std::fs::create_dir_all(&app_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let project = state
            .store
            .add_project("应用", app_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            _dir: dir,
            state: Arc::clone(&state),
            project_id: project.id,
        };

        let mut team = tests::team("team-cap-pause");
        team.project_id = sf.project_id.clone();
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "前端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        let mut qa = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}qa"),
            "测试",
            "member",
            false,
            2,
        );
        qa.agent = "shell".into();
        for m in [&lead, &dev, &qa] {
            insert_member(&state.store, m).unwrap();
        }
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        let (qa_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut qa).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

        // 統籌透過 ipc_assign 派發 T01 給前端、T02 給測試，並模擬送達 CLI。
        let deliver_all = |sid: &str| {
            let rt = running_runtime(&state.sessions, sid).unwrap();
            let ids: Vec<String> = rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in ids {
                task_delivered(&state.store, sid, &qid).unwrap();
                rt.queue.lock().unwrap().finish(&qid, None).unwrap();
            }
        };
        let r1 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "前端", "title": "重構狀態列"}),
        )
        .unwrap();
        let t1_id = r1["task"]["id"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        let r2 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "测试", "title": "補齊單元測試"}),
        )
        .unwrap();
        let _t2_id = r2["task"]["id"].as_str().unwrap().to_string();
        deliver_all(&qa_sid);

        let complete_leader_notice = || {
            notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
            assert_eq!(
                notice_step(&state.sessions, &state.store, &team, now()),
                NoticeStep::Done
            );
            let item = lead_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .rev()
                .find(|i| i.team_notice.is_some())
                .expect("统筹队列应收到自动通知")
                .clone();
            notice_delivered(
                &state.store,
                &lead_sid,
                &item.id,
                now(),
                item.team_notice.as_ref().unwrap(),
            )
            .unwrap();
            lead_rt
                .queue
                .lock()
                .unwrap()
                .finish(&item.id, None)
                .unwrap();
        };

        // 0. 成員連續 3 輪在 Background 寫出中間回報（「正在跑測試」）：預設只記時間線、不通知統籌，
        //    也不扣輪數或觸發暫停；第 4 次在 Idle 寫出真正結論時照常送達統籌並記為第 1 輪。
        for n in 1..=3 {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                &format!("正在远端执行第 {n} 项测试"),
                None,
                &format!("rk-bg-{n}"),
                true,
            ));
            drop(_w);
            assert!(notice::pending_notices(&team.id).is_empty());
            assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        }
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "T01 第 1 轮可验收结论",
                None,
                "rk-a-1",
                false,
            ));
        }
        complete_leader_notice();
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (1, false));
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            0
        );

        // 成員自己執行 `team report --status running` 不會把已累積的輪數歸零。
        ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T01", "status": "running", "summary": "成员自行回报进行中"}),
        )
        .unwrap();
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (1, false));

        // 1. 接著再完成第 2、第 3 輪可驗收結論送達統籌（累計 3 輪）；此時尚未暫停。
        for n in 2..=notice::TASK_NOTICE_LIMIT {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                &format!("T01 第 {n} 轮汇报"),
                None,
                &format!("rk-a-{n}"),
                false,
            ));
            drop(_w);
            complete_leader_notice();
        }
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (3, false));
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            0
        );

        // 2. 第 4 輪可驗收結論完成仍未驗收：T01 自動標成 blocked，進入使用者待處理（stats.blocked_tasks == 1 且有 task_blocked 卡）。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "T01 第 4 轮汇报",
                None,
                "rk-a-4",
                false,
            ));
        }
        assert!(notice::pending_notices(&team.id).is_empty());
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (3, true));
        let t1_after = load_tasks(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|t| t.id == t1_id)
            .unwrap();
        assert_eq!(t1_after.status, "blocked");
        let summary = build_summary(&state, team.clone()).unwrap();
        assert_eq!(summary.stats.blocked_tasks, 1);
        let events = load_events(&state.store, &team.id, 0).unwrap();
        let blocked_card = events
            .iter()
            .find(|e| e.kind == "task_blocked" && e.task_id.as_deref() == Some(t1_id.as_str()))
            .expect("时间线应写入 task_blocked 待处理卡片");
        assert_eq!(blocked_card.session_id.as_deref(), Some(dev_sid.as_str()));
        assert_eq!(
            blocked_card.payload["text"],
            "任务 T01 已连续 3 轮自动通知统筹仍未完成，已暂停这项任务的自动通知，请查看"
        );

        // 3. 其他任務（T02）照常自動進行，不被 T01 暫停影響。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &qa,
                "T02 完成第一轮",
                None,
                "rk-qa-1",
                false,
            ));
        }
        complete_leader_notice();

        // 3b. 統籌對同一成員執行 `team assign` 分派新任務 T03：恢復 T01 並開新週期；T03 仍獨立計數。
        let r3 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "前端", "title": "獨立修正按鈕間距"}),
        )
        .unwrap();
        let t3_id = r3["task"]["id"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            0
        );
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        assert_eq!(notice::task_notice_state(&team.id, &t3_id), (0, false));
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "T03 完成一轮",
                None,
                "rk-t3-1",
                false,
            ));
        }
        complete_leader_notice();
        assert_eq!(notice::task_notice_state(&team.id, &t3_id), (1, false));
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        // 先由統籌把 T03 驗收完成，後續讓 T01 繼續成為前端的當前任務。
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": "T03", "status": "done", "summary": "T03 验收通过"}),
        )
        .unwrap();

        // 4. 恢復路徑 A：統籌執行 `team report --task T01 --status running` → 只將 T01 解除待處理、計數歸零（T03 計數保持 1）。
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": "T01", "status": "running", "summary": "继续完成 T01"}),
        )
        .unwrap();
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        assert_eq!(notice::task_notice_state(&team.id, &t3_id), (1, false));
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            0
        );
        for n in 1..=notice::TASK_NOTICE_LIMIT {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                &format!("恢复后第 {n} 轮"),
                None,
                &format!("rk-b-{n}"),
                false,
            ));
            drop(_w);
            complete_leader_notice();
        }
        // 再次第 4 輪又會觸發暫停。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "恢复后第 4 轮",
                None,
                "rk-b-4",
                false,
            ));
        }
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (3, true));
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            1
        );

        // 5. 恢復路徑 B：使用者在頁面按「重试此任务」（retry_task）→ 精準將 T01 計數歸零並恢復自動通知。
        let _ = retry_task(
            State(Arc::clone(&state)),
            Path((team.id.clone(), t1_id.clone())),
        )
        .await
        .ok()
        .expect("重试任务应成功");
        deliver_all(&dev_sid);
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        assert_eq!(
            build_summary(&state, team.clone())
                .unwrap()
                .stats
                .blocked_tasks,
            0
        );
        for n in 1..=notice::TASK_NOTICE_LIMIT {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                &format!("重试后第 {n} 轮"),
                None,
                &format!("rk-c-{n}"),
                false,
            ));
            drop(_w);
            complete_leader_notice();
        }
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "重试后第 4 轮",
                None,
                "rk-c-4",
                false,
            ));
        }
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (3, true));

        // 6. 恢復路徑 C：使用者在頁面按「转派给其他成员」（reassign_task）→ 精準將 T01 計數歸零並恢復自動通知。
        let _ = reassign_task(
            State(Arc::clone(&state)),
            Path((team.id.clone(), t1_id.clone())),
            Json(ReassignTaskRequest {
                assignee_session_id: qa_sid.clone(),
                note: Some("改由测试接手".into()),
            }),
        )
        .await
        .ok()
        .expect("转派任务应成功");
        deliver_all(&qa_sid);
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (0, false));
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &qa,
                "转派后完成一轮",
                None,
                "rk-d-1",
                false,
            ));
        }
        complete_leader_notice();
        assert_eq!(notice::task_notice_state(&team.id, &t1_id), (1, false));
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn done_report_and_turn_end_deduplicate_into_one_complete_notice() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = tests::team("team-dedupe-done");
        team.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

        let deliver_all = |sid: &str| {
            let rt = running_runtime(&state.sessions, sid).unwrap();
            let ids: Vec<String> = rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in ids {
                task_delivered(&state.store, sid, &qid).unwrap();
                rt.queue.lock().unwrap().finish(&qid, None).unwrap();
            }
        };
        let drain_leader_notices = || -> Vec<String> {
            let items: Vec<_> = lead_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .filter(|i| i.team_notice.is_some())
                .cloned()
                .collect();
            let mut texts = Vec::new();
            for item in items {
                texts.push(item.text.clone());
                notice_delivered(
                    &state.store,
                    &lead_sid,
                    &item.id,
                    now(),
                    item.team_notice.as_ref().unwrap(),
                )
                .unwrap();
                lead_rt
                    .queue
                    .lock()
                    .unwrap()
                    .finish(&item.id, None)
                    .unwrap();
            }
            texts
        };

        let receipt_count = |task_id: &str| -> u32 {
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM team_notice_round_receipts WHERE team_id = ?1 AND task_id = ?2",
                    params![team.id, task_id],
                    |r| r.get(0),
                )
                .unwrap()
        };

        // === 情境 1：60 秒內回報完成後同一輪結束 → 合併成唯一 1 則，含驗收命令、完成狀態與超過 300 字完整結論 ===
        let r1 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "修复重复通知"}),
        )
        .unwrap();
        let t1_code = r1["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);

        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t1_code), "已完成修复并提交 1234abcd"),
        )
        .unwrap();
        // 回報完成後還在 60 秒等待窗口內：5 秒 settle 時不提前送出。
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(
            drain_leader_notices().is_empty(),
            "等待本轮结束前不应提前发出"
        );

        // 同一輪結束，CLI 輸出超過 300 字的完整結論並附帶改動檔案數。
        let full_conclusion = format!(
            "已完成修复并提交 1234abcd。\n\n详细说明：{}\n\n尾段关键验证结论：全部 193 项 teams 测试通过。",
            "改动内容说明。".repeat(45)
        );
        assert!(full_conclusion.chars().count() > 350);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                &full_conclusion,
                Some((2, "turn")),
                "rk-t1-end",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent = drain_leader_notices();
        assert_eq!(sent.len(), 1, "同轮完成回报与回合结束应合成 1 则：{sent:?}");
        assert!(sent[0].contains("已回报完成，待验收"), "{}", sent[0]);
        assert!(sent[0].contains("本轮改动 2 个文件"), "{}", sent[0]);
        assert!(
            sent[0].contains(&format!("team report --task {t1_code} --status done")),
            "{}",
            sent[0]
        );
        assert!(
            sent[0].contains("尾段关键验证结论：全部 193 项 teams 测试通过。"),
            "合成通知应保留超过 300 字的完整结论：{}",
            sent[0]
        );
        // 再推進時間也不應再送出第二則。
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(drain_leader_notices().is_empty());

        // 統籌自己驗收 T01，不通知自己。
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t1_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(drain_leader_notices().is_empty());

        // 情境 1b：60 秒內合併時，回報完成後本輪最後回覆給出短反轉結論 → 合併成 1 則且兩邊皆保留。
        let r1b = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "合并保留反查结果"}),
        )
        .unwrap();
        let t1b_code = r1b["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t1b_code), "已完成补丁提交 abcd5678"),
        )
        .unwrap();
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "Tests FAILED; do not merge.",
                None,
                "rk-t1b-fail",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_1b = drain_leader_notices();
        assert_eq!(sent_1b.len(), 1);
        assert!(
            sent_1b[0].contains("已完成补丁提交 abcd5678"),
            "{}",
            sent_1b[0]
        );
        assert!(
            sent_1b[0].contains("Tests FAILED; do not merge."),
            "{}",
            sent_1b[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t1b_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === 情境 2：延後超過 60 秒上限照常送出；之後純客套不重送、實質內容改送「补充」且不計輪數、後續 @成员 追問照常送 ===
        let r2 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "超时保底验证"}),
        )
        .unwrap();
        let t2_code = r2["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);

        let long_done = format!(
            "已完成超时保底验证，提交 deadbeef。\n{}\n完整末尾说明保留。",
            "技术细节描述。".repeat(45)
        );
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t2_code), &long_done),
        )
        .unwrap();
        // 推進超過 60 秒上限：即使尚未收到本輪回覆，也必須照常送出，絕不卡住。
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent2 = drain_leader_notices();
        assert_eq!(sent2.len(), 1, "超过延后上限应照常送出：{sent2:?}");
        assert!(sent2[0].contains("完整末尾说明保留。"), "{}", sent2[0]);
        assert!(
            sent2[0].contains(&format!("team report --task {t2_code} --status done")),
            "{}",
            sent2[0]
        );

        // 情境 2a：超過 60 秒送達後，本輪結束僅輸出純客套 → 不再送出第二則。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "已完成并向统筹汇报。",
                None,
                "rk-t2-trivial",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(
            drain_leader_notices().is_empty(),
            "已送达后的纯客套收尾不应再送第二则"
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t2_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // 情境 2b：延後期滿送達後，同輪最後回覆有實質內容（如短撤回結論）→ 另送一則「补充」，不帶驗收命令、不計輪數。
        let r2b = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "补充通知验证"}),
        )
        .unwrap();
        let t2b_id = r2b["task"]["id"].as_str().unwrap().to_string();
        let t2b_code = r2b["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t2b_code), "已提交修复 99887766"),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert_eq!(drain_leader_notices().len(), 1);
        assert_eq!(receipt_count(&t2b_id), 1);

        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "回归测试失败，撤回完成。",
                None,
                "rk-t2b-supplement",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_supp = drain_leader_notices();
        assert_eq!(
            sent_supp.len(),
            1,
            "实质最后回复应以补充送出：{sent_supp:?}"
        );
        assert!(
            sent_supp[0].contains(&format!("对任务 {t2b_code}「补充通知验证」完成回报的补充")),
            "{}",
            sent_supp[0]
        );
        assert!(
            sent_supp[0].contains("回归测试失败，撤回完成。"),
            "{}",
            sent_supp[0]
        );
        assert!(
            !sent_supp[0].contains(&format!("team report --task {t2b_code} --status done")),
            "补充通知不得带验收通过命令：{}",
            sent_supp[0]
        );
        assert_eq!(
            receipt_count(&t2b_id),
            1,
            "补充通知不得额外扣轮数或写第二张收据"
        );

        // 情境 2c：之後使用者 @成员 追問一輪（回報後第二個有結論回合）→ 不受第一輪收據影響，照常通知統籌。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "关于你刚追问的边界条件，已核对日志并确认无数据损坏。",
                None,
                "rk-t2b-followup-turn2",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_turn2 = drain_leader_notices();
        assert_eq!(
            sent_turn2.len(),
            1,
            "后续 @成员 追问回合必须照常送达：{sent_turn2:?}"
        );
        assert!(
            sent_turn2[0].contains("关于你刚追问的边界条件"),
            "{}",
            sent_turn2[0]
        );
        assert!(
            !sent_turn2[0].contains("完成回报的补充"),
            "第二回合不应再套用第一轮补充格式：{}",
            sent_turn2[0]
        );

        // 統籌驗收 T2b。
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t2b_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === 情境 3：同一輪回報兩項不同任務（T3、T4）→ 兩項各恰好 1 條且無重複 ===
        let r3 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "任务三"}),
        )
        .unwrap();
        let t3_code = r3["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        let r4 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "任务四"}),
        )
        .unwrap();
        let t4_code = r4["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);

        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t3_code), "任务三全部完成"),
        )
        .unwrap();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t4_code), "任务四全部完成"),
        )
        .unwrap();
        // 同一輪回報第二項不同任務時，第一項已立即解除延後；本輪結束回覆合併至最新任務。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "任务四全部完成，已补齐回归测试并验证通过。",
                None,
                "rk-t4-end",
                false,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_both = drain_leader_notices();
        assert_eq!(sent_both.len(), 1, "两项不同任务应合并在同一批通知送出");
        let combined = &sent_both[0];
        assert_eq!(
            combined
                .matches(&format!("任务 {t3_code}「任务三」"))
                .count(),
            1,
            "任务三应恰好出现 1 条：{combined}"
        );
        assert_eq!(
            combined
                .matches(&format!("任务 {t4_code}「任务四」"))
                .count(),
            1,
            "任务四应恰好出现 1 条：{combined}"
        );
        assert!(combined.contains("任务三全部完成"), "{combined}");
        assert!(combined.contains("已补齐回归测试并验证通过"), "{combined}");
        for code in [&t3_code, &t4_code] {
            ipc_report(
                &state,
                &team,
                &lead,
                &json!({"task": code, "status": "done", "summary": "验收通过"}),
            )
            .unwrap();
        }

        // === 情境 4：成員回報 blocked 照常立即送出，不受延後影響 ===
        let r5 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "需要凭证"}),
        )
        .unwrap();
        let t5_code = r5["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": t5_code, "status": "blocked", "summary": "缺少测试环境密钥，请确认"}),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_blk = drain_leader_notices();
        assert_eq!(
            sent_blk.len(),
            1,
            "blocked 通知应照常 5 秒送达：{sent_blk:?}"
        );
        assert!(
            sent_blk[0].contains("受阻") && sent_blk[0].contains("缺少测试环境密钥"),
            "{}",
            sent_blk[0]
        );

        // === 情境 5：預設任務中途進度（unfinished=true）只記時間線不送統籌；開啟 notifyProgress 時恢復送出且不覆蓋延後中的 task_done；延後中被統籌驗收則自動清除 ===
        let r6_quiet = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "常规静默任务"}),
        )
        .unwrap();
        let t6_quiet_code = r6_quiet["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "常规任务后台编译中。",
                None,
                "rk-t6-quiet-prog",
                true,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(
            drain_leader_notices().is_empty(),
            "默认任务的中途进度不应唤醒统筹"
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t6_quiet_code, "status": "cancelled", "summary": "收尾常规静默测试任务"}),
        )
        .unwrap();

        let r6 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "长耗时紧盯任务", "notifyProgress": true}),
        )
        .unwrap();
        let t6_code = r6["task"]["code"].as_str().unwrap().to_string();
        deliver_all(&dev_sid);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "已同步代码到 build-01，正在等待编译结果。",
                None,
                "rk-t6-prog",
                true,
            ));
        }
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let sent_prog = drain_leader_notices();
        assert_eq!(
            sent_prog.len(),
            1,
            "开启 notifyProgress 时中途进度应照常送出 1 则：{sent_prog:?}"
        );
        assert!(
            sent_prog[0].contains("正在等待编译结果"),
            "{}",
            sent_prog[0]
        );
        assert!(
            !sent_prog[0].contains(&format!("team report --task {t6_code} --status done")),
            "中途进度不应带验收通过命令：{}",
            sent_prog[0]
        );

        // 成員完成回報後處於延後中，中途進度不可覆蓋它；若統籌在延後期間直接驗收，該延後通知自動清除。
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t6_code), "长耗时任务已完成"),
        )
        .unwrap();
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "后台清理日志中。",
                None,
                "rk-t6-late-prog",
                true,
            ));
        }
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t6_code, "status": "done", "summary": "提前验收通过"}),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(
            drain_leader_notices().is_empty(),
            "延后期间已被统筹验收的任务不应再发送过时通知"
        );
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn done_notice_inflight_queue_restart_and_handover() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = tests::team("team-done-inflight");
        team.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

        let deliver_dev = || {
            let rt = running_runtime(&state.sessions, &dev_sid).unwrap();
            let ids: Vec<String> = rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in ids {
                task_delivered(&state.store, &dev_sid, &qid).unwrap();
                rt.queue.lock().unwrap().finish(&qid, None).unwrap();
            }
        };
        let leader_queue_items = || -> Vec<crate::queue::Queued> {
            lead_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .filter(|i| i.team_notice.is_some())
                .cloned()
                .collect()
        };
        let deliver_leader = || -> Vec<String> {
            let items = leader_queue_items();
            let mut texts = Vec::new();
            for item in items {
                texts.push(item.text.clone());
                notice_delivered(
                    &state.store,
                    &lead_sid,
                    &item.id,
                    now(),
                    item.team_notice.as_ref().unwrap(),
                )
                .unwrap();
                lead_rt
                    .queue
                    .lock()
                    .unwrap()
                    .finish(&item.id, None)
                    .unwrap();
            }
            texts
        };
        let buffer_count = || -> u32 {
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM team_leader_notice_buffer WHERE team_id = ?1",
                    [&team.id],
                    |r| r.get(0),
                )
                .unwrap()
        };

        // === A. 回報在統籌佇列中尚未送達（in-flight）時回合結束（有實質內容）→ 送達後轉「补充」 ===
        let ra = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "在途送达转补充"}),
        )
        .unwrap();
        let ta_code = ra["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&ta_code), "已完成初版提交"),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        // 此時 `task_done` 已在統籌佇列中但尚未送達（in-flight）。
        assert_eq!(leader_queue_items().len(), 1);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "Tests FAILED; do not merge.",
                None,
                "rk-inflight-supp",
                false,
            ));
        }
        // 在途期間不重複排入第二條佇列項目。
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert_eq!(leader_queue_items().len(), 1);
        // 佇列中的完成通知送達並寫入收據。
        assert_eq!(deliver_leader().len(), 1);
        // 下一輪輪詢時，pending 中的本輪回覆見收據已存在且有實質內容，自動轉成「补充」送出。
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let supp = deliver_leader();
        assert_eq!(supp.len(), 1, "在途送达后实质回复应转为补充送出：{supp:?}");
        assert!(supp[0].contains("完成回报的补充"), "{}", supp[0]);
        assert!(
            supp[0].contains("Tests FAILED; do not merge."),
            "{}",
            supp[0]
        );
        assert!(
            !supp[0].contains(&format!("team report --task {ta_code} --status done")),
            "{}",
            supp[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": ta_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === B. 在途時回合結束僅為純客套 → 佇列送達後自動移除，不再多送 ===
        let rb = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "在途送达去客套"}),
        )
        .unwrap();
        let tb_code = rb["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&tb_code), "已完成并提交 2222"),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert_eq!(leader_queue_items().len(), 1);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "已完成并汇报。",
                None,
                "rk-inflight-trivial",
                false,
            ));
        }
        assert_eq!(deliver_leader().len(), 1);
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert!(
            deliver_leader().is_empty(),
            "在途送达后的纯客套应自动移除不再送出"
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": tb_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === C. 在途佇列被撤回（未送達、無收據）→ 本輪回覆以可驗收結論補送，不漏通知 ===
        let rc = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "在途撤回补送"}),
        )
        .unwrap();
        let tc_code = rc["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&tc_code), "已完成提交 3333"),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let queued_c = leader_queue_items();
        assert_eq!(queued_c.len(), 1);
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "已完成提交 3333，附带完整验证记录。",
                None,
                "rk-inflight-cancel",
                false,
            ));
        }
        // 撤回尚未送達的統籌佇列項目（不寫收據）。
        lead_rt
            .queue
            .lock()
            .unwrap()
            .remove(&queued_c[0].id)
            .unwrap();
        notice::age_notices(&team.id, notice::NOTICE_SETTLE_MS);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        let fallback = deliver_leader();
        assert_eq!(
            fallback.len(),
            1,
            "队列撤回后应补送可验收结论：{fallback:?}"
        );
        assert!(
            fallback[0].contains(&format!("team report --task {tc_code} --status done")),
            "补送应包含验收通过命令：{}",
            fallback[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": tc_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === D. 延後 60 秒內重啟（清空記憶體）→ 從 team_leader_notice_buffer 恢復，不遺失 ===
        let rd = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "重启恢复延后通知"}),
        )
        .unwrap();
        let td_code = rd["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&td_code), "重启前已回报完成 4444"),
        )
        .unwrap();
        assert_eq!(
            buffer_count(),
            1,
            "延后中的完成通知应同步持久化至 team_leader_notice_buffer"
        );
        // 模擬後端重啟清空記憶體。
        notice::clear_notice_memory(&team.id);
        // 重啟後推進到超過 60 秒到期，從磁碟恢復並送出。
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let recovered = deliver_leader();
        assert_eq!(
            recovered.len(),
            1,
            "重启后应恢复并送出完成通知：{recovered:?}"
        );
        assert!(
            recovered[0].contains("已回报完成，待验收"),
            "{}",
            recovered[0]
        );
        assert!(
            recovered[0].contains("重启前已回报完成 4444"),
            "{}",
            recovered[0]
        );
        assert_eq!(buffer_count(), 0, "送出后持久暂存列应自动清除");
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": td_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === E. 交接凍結期間先 task_done 再同輪結束 → 在磁碟合併成 1 筆，解除凍結後送出完整通知 ===
        let re = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "交接冻结期合并"}),
        )
        .unwrap();
        let te_code = re["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO team_leader_transfers
                 (id,team_id,term_id,direction,source_session_id,epoch,revision,checkpoint_seq,request_id,fingerprint,state,handoff_revision)
                 VALUES (?1,?2,?3,?4,?5,0,0,0,'req-1','fp-1','frozen',0)",
                params![
                    "tr-freeze-1",
                    team.id,
                    "term-1",
                    handoff::HandoffDirection::Outbound.as_str(),
                    lead_sid
                ],
            )
            .unwrap();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&te_code), "交接期间完成提交 5555"),
        )
        .unwrap();
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "补充检查：边界用例全部通过。",
                None,
                "rk-handover-merge",
                false,
            ));
        }
        assert_eq!(
            buffer_count(),
            1,
            "交接冻结期间 task_done 与同轮回复应在缓冲表合成 1 笔"
        );
        // 解除凍結並推進 settle 時間送出。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "DELETE FROM team_leader_transfers WHERE id = 'tr-freeze-1'",
                [],
            )
            .unwrap();
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::NOTICE_SETTLE_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let merged = deliver_leader();
        assert_eq!(
            merged.len(),
            1,
            "解冻后应一次送出合并后的完整通知：{merged:?}"
        );
        assert!(merged[0].contains("已回报完成，待验收"), "{}", merged[0]);
        assert!(merged[0].contains("交接期间完成提交 5555"), "{}", merged[0]);
        assert!(merged[0].contains("边界用例全部通过"), "{}", merged[0]);
        assert!(
            merged[0].contains(&format!("team report --task {te_code} --status done")),
            "{}",
            merged[0]
        );
        assert_eq!(buffer_count(), 0);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn done_notice_reopen_nohint_recent_done_and_window() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = tests::team("team-done-t384");
        team.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

        let deliver_dev = || {
            let rt = running_runtime(&state.sessions, &dev_sid).unwrap();
            let ids: Vec<String> = rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in ids {
                task_delivered(&state.store, &dev_sid, &qid).unwrap();
                rt.queue.lock().unwrap().finish(&qid, None).unwrap();
            }
        };
        let drain_leader = || -> Vec<String> {
            let items: Vec<_> = lead_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .filter(|i| i.team_notice.is_some())
                .cloned()
                .collect();
            let mut texts = Vec::new();
            for item in items {
                texts.push(item.text.clone());
                notice_delivered(
                    &state.store,
                    &lead_sid,
                    &item.id,
                    now(),
                    item.team_notice.as_ref().unwrap(),
                )
                .unwrap();
                lead_rt
                    .queue
                    .lock()
                    .unwrap()
                    .finish(&item.id, None)
                    .unwrap();
            }
            texts
        };
        let buffer_count = || -> u32 {
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM team_leader_notice_buffer WHERE team_id = ?1",
                    [&team.id],
                    |r| r.get(0),
                )
                .unwrap()
        };
        let dev_turn = |text: &str, key: &str| {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                text,
                None,
                key,
                false,
            ));
        };

        // === M1a：延後中退回 → 清掉記憶體與暫存表舊完成通知，成員下一輪照常送出且不帶「已回报完成，待验收」 ===
        let r1 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "延后中退回"}),
        )
        .unwrap();
        let t1_code = r1["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t1_code), "已完成初版 1111"),
        )
        .unwrap();
        assert_eq!(buffer_count(), 1);
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t1_code, "status": "running", "summary": "测试未过，请返工"}),
        )
        .unwrap();
        assert_eq!(buffer_count(), 0, "退回时应清除暂存表中的旧完成通知");
        dev_turn("返工完成：已修复失败的测试，提交 2222。", "rk-reopen-hold");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let sent1 = drain_leader();
        assert_eq!(sent1.len(), 1, "退回后成员下一轮必须照常送出：{sent1:?}");
        assert!(sent1[0].contains("返工完成"), "{}", sent1[0]);
        assert!(
            !sent1[0].contains("已回报完成，待验收"),
            "退回后的普通回合不应沿用旧的已回报完成标记：{}",
            sent1[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t1_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === M1b：統籌忙碌時退回 → 統籌空下來後成員下一輪照常送出且不帶「已回报完成，待验收」 ===
        let r2 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "忙碌退回"}),
        )
        .unwrap();
        let t2_code = r2["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Busy, now()));
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&t2_code), "已完成初版 3333"),
        )
        .unwrap();
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 1_000,
            ),
            NoticeStep::Done
        );
        assert!(drain_leader().is_empty());
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t2_code, "status": "running", "summary": "请返工"}),
        )
        .unwrap();
        assert_eq!(buffer_count(), 0);
        dev_turn("返工完成：已补测试，提交 4444。", "rk-reopen-busy");
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 10_000,
            ),
            NoticeStep::Done
        );
        let sent2 = drain_leader();
        assert_eq!(
            sent2.len(),
            1,
            "统筹忙碌时退回后的下一轮必须送出：{sent2:?}"
        );
        assert!(sent2[0].contains("返工完成"), "{}", sent2[0]);
        assert!(!sent2[0].contains("已回报完成，待验收"), "{}", sent2[0]);
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t2_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === 先無狀態結論回報（寫收據），再不帶 --task 的 --status done → 保留验收命令，不誤轉「补充」 ===
        let r3 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "无编号回报"}),
        )
        .unwrap();
        let t3_code = r3["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": t3_code, "summary": "进度：接口已完成一半"}),
        )
        .unwrap();
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::NOTICE_SETTLE_MS + 1_000,
            ),
            NoticeStep::Done
        );
        assert_eq!(drain_leader().len(), 1);
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(None, "全部完成，提交 5555"),
        )
        .unwrap();
        dev_turn("全部完成，提交 5555，测试已通过。", "rk-nohint-end");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let sent3 = drain_leader();
        assert_eq!(sent3.len(), 1, "{sent3:?}");
        assert!(
            sent3[0].contains(&format!("team report --task {t3_code} --status done")),
            "不带 --task 的完成回报后回合应带验收命令：{}",
            sent3[0]
        );
        assert!(
            !sent3[0].contains("完成回报的补充"),
            "不应误沿用早先结论键转成补充：{}",
            sent3[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": t3_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === 成員手上有另一項在 A 完成前已送達且仍在進行的任務 B，回報 A 完成後回合結束 → 只收到 A 的 1 則 ===
        let ra = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "原任务A"}),
        )
        .unwrap();
        let ta_id = ra["task"]["id"].as_str().unwrap().to_string();
        let ta_code = ra["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        let rb = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "另一项进行中任务B"}),
        )
        .unwrap();
        let tb_id = rb["task"]["id"].as_str().unwrap().to_string();
        let tb_code = rb["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        // 模擬真實時序：A 先送達、B 稍後送達，且兩者皆早於 A 回報完成的時間，讓 turn_task 偏好選中 B。
        let before_done = now();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET delivered_at = ?2 WHERE id = ?1",
                params![ta_id, (before_done - 10_000) as i64],
            )
            .unwrap();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET delivered_at = ?2 WHERE id = ?1",
                params![tb_id, (before_done - 5_000) as i64],
            )
            .unwrap();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&ta_code), "原任务 A 已完成 6666"),
        )
        .unwrap();
        dev_turn("原任务 A 全部检查完毕，结果已汇报。", "rk-s2-a-end");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::NOTICE_SETTLE_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let sent_s2 = drain_leader();
        assert_eq!(sent_s2.len(), 1, "只应送出任务 A 一则：{sent_s2:?}");
        assert!(sent_s2[0].contains(&ta_code), "{}", sent_s2[0]);
        assert!(
            sent_s2[0].contains("原任务 A 已完成 6666"),
            "{}",
            sent_s2[0]
        );
        assert!(
            sent_s2[0].contains("原任务 A 全部检查完毕"),
            "{}",
            sent_s2[0]
        );
        assert!(
            !sent_s2[0].contains(&tb_code),
            "不应错归到另一项进行中任务 B：{}",
            sent_s2[0]
        );
        for code in [&ta_code, &tb_code] {
            ipc_report(
                &state,
                &team,
                &lead,
                &json!({"task": code, "status": "done", "summary": "验收通过"}),
            )
            .unwrap();
        }

        // === 成員回報 A 完成後，同一輪才送達 B → 不套用優先歸屬，B 有自己的通知且 A 不混進 B 的內容 ===
        let ra2 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "先完成的任务A2"}),
        )
        .unwrap();
        let ta2_code = ra2["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&ta2_code), "A2 完成 6006"),
        )
        .unwrap();
        let rb2 = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "回报后才派送的B2"}),
        )
        .unwrap();
        let tb2_code = rb2["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        dev_turn("B2 已处理完毕：新增接口 7007。", "rk-r2-s1-b2");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::NOTICE_SETTLE_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let sent_r2 = drain_leader();
        assert_eq!(
            sent_r2.len(),
            1,
            "A2 与 B2 应在同一批中分别列出：{sent_r2:?}"
        );
        let body_r2 = &sent_r2[0];
        assert!(
            body_r2.contains(&format!("team report --task {ta2_code} --status done")),
            "应包含 A2 验收命令：{body_r2}"
        );
        assert!(
            body_r2.contains(&format!("team report --task {tb2_code} --status done")),
            "B2 应有自己的通知与验收命令：{body_r2}"
        );
        assert!(body_r2.contains("A2 完成 6006"), "{body_r2}");
        assert!(body_r2.contains("新增接口 7007"), "{body_r2}");
        assert!(
            !body_r2.contains("本轮最后回复："),
            "A2 的完成通知不应把 B2 的回复合并进去：{body_r2}"
        );
        for code in [&ta2_code, &tb2_code] {
            ipc_report(
                &state,
                &team,
                &lead,
                &json!({"task": code, "status": "done", "summary": "验收通过"}),
            )
            .unwrap();
        }

        // === 回報完成超過 10 分鐘後才出現的回合，不沿用回報鍵（照 conclude_current 處理、不標「补充」） ===
        let ro = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "十分钟窗口上限"}),
        )
        .unwrap();
        let to_id = ro["task"]["id"].as_str().unwrap().to_string();
        let to_code = ro["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&to_code), "初版已完成 7777"),
        )
        .unwrap();
        notice::age_notices(&team.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &team, now()),
            NoticeStep::Done
        );
        assert_eq!(drain_leader().len(), 1);
        // 把這筆 task_done 的 created_at 調早超過 10 分鐘，模擬先前漏記回合結束後很久的 @成员 對話。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_events SET created_at = created_at - ?2
                 WHERE team_id = ?1 AND task_id = ?3 AND kind = 'task_done'",
                params![
                    team.id,
                    (watchdog::REPORTED_TURN_WINDOW_MS + 60_000) as i64,
                    to_id
                ],
            )
            .unwrap();
        dev_turn("稍早漏看你的问题，现在补回答细节。", "rk-o4-late-turn");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::NOTICE_SETTLE_MS + 1_000,
            ),
            NoticeStep::Done
        );
        let sent_o4 = drain_leader();
        assert_eq!(sent_o4.len(), 1, "{sent_o4:?}");
        assert!(sent_o4[0].contains("现在补回答细节"), "{}", sent_o4[0]);
        assert!(
            !sent_o4[0].contains("完成回报的补充"),
            "超过 10 分钟后不应再标成完成回报的补充：{}",
            sent_o4[0]
        );
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": to_code, "status": "done", "summary": "验收通过"}),
        )
        .unwrap();

        // === 審查測試 4：回報完成未凍結 → 進入凍結 → 回合結束 → 解凍後只送 1 則且保留兩邊文字 ===
        let rf = ipc_assign(
            &state,
            &team,
            &lead,
            &json!({"to": "后端", "title": "冻结夹在中间"}),
        )
        .unwrap();
        let tf_code = rf["task"]["code"].as_str().unwrap().to_string();
        deliver_dev();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some(&tf_code), "回报正文 8888"),
        )
        .unwrap();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO team_leader_transfers
                 (id,team_id,term_id,direction,source_session_id,epoch,revision,checkpoint_seq,request_id,fingerprint,state,handoff_revision)
                 VALUES (?1,?2,?3,?4,?5,0,0,0,'req-2','fp-2','frozen',0)",
                params![
                    "tr-freeze-mid",
                    team.id,
                    "term-2",
                    handoff::HandoffDirection::Outbound.as_str(),
                    lead_sid
                ],
            )
            .unwrap();
        dev_turn("本轮结尾：边界用例 9999 全部通过。", "rk-freeze-mid");
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 1_000,
            ),
            NoticeStep::Done
        );
        assert!(drain_leader().is_empty(), "冻结期间不应送出");
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "DELETE FROM team_leader_transfers WHERE id = 'tr-freeze-mid'",
                [],
            )
            .unwrap();
        assert_eq!(
            notice_step(
                &state.sessions,
                &state.store,
                &team,
                now() + notice::DONE_TURN_WAIT_MS + 10_000,
            ),
            NoticeStep::Done
        );
        let sent_f = drain_leader();
        assert_eq!(sent_f.len(), 1, "解冻后应只送 1 则：{sent_f:?}");
        assert!(sent_f[0].contains("回报正文 8888"), "{}", sent_f[0]);
        assert!(sent_f[0].contains("边界用例 9999"), "{}", sent_f[0]);
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn old_database_upgrades_session_team_fields_with_strict_unidirectional_lineage() {
        let dir = tempfile::tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            let mut active = tests::team("team-active");
            active.name = "发布组".into();
            insert_team(&store, &active).unwrap();
            insert_member(
                &store,
                &tests::sample_member("team-active", "s-lead", "统筹", "leader", false, 0),
            )
            .unwrap();
            insert_member(
                &store,
                &tests::sample_member("team-active", "s-dev-2", "后端开发", "member", true, 1),
            )
            .unwrap();

            let mut archived = tests::team("team-archived");
            archived.name = "旧归档组".into();
            archived.status = "archived".into();
            insert_team(&store, &archived).unwrap();
            insert_member(
                &store,
                &tests::sample_member("team-archived", "s-arch", "旧成员", "member", false, 0),
            )
            .unwrap();

            // 寫入不含團隊欄位的舊格式會話紀錄（含單向祖先與旁支一般會話）。
            for info in [
                tests::session_info("s-lead-old", None, 100),
                tests::session_info("s-lead", Some("s-lead-old"), 200),
                tests::session_info("s-dev-1", None, 110),
                tests::session_info("s-dev-2", Some("s-dev-1"), 210),
                tests::session_info("s-branch", Some("s-dev-1"), 220),
                tests::session_info("s-normal", None, 150),
                tests::session_info("s-arch", None, 120),
            ] {
                store.save_session(&info).unwrap();
            }
        }

        let reopened = Store::open(dir.path()).unwrap();
        let team_of = |id: &str| {
            let s = reopened.session(id).unwrap();
            (s.team_id, s.team_name, s.member_name)
        };
        assert_eq!(
            team_of("s-lead"),
            (
                Some("team-active".into()),
                Some("发布组".into()),
                Some("统筹".into())
            )
        );
        assert_eq!(
            team_of("s-lead-old"),
            (
                Some("team-active".into()),
                Some("发布组".into()),
                Some("统筹".into())
            )
        );
        assert_eq!(
            team_of("s-dev-2"),
            (
                Some("team-active".into()),
                Some("发布组".into()),
                Some("后端开发".into())
            )
        );
        assert_eq!(
            team_of("s-dev-1"),
            (
                Some("team-active".into()),
                Some("发布组".into()),
                Some("后端开发".into())
            )
        );
        assert_eq!(team_of("s-branch"), (None, None, None));
        assert_eq!(team_of("s-normal"), (None, None, None));
        assert_eq!(team_of("s-arch"), (None, None, None));
    }

    #[tokio::test]
    async fn session_team_fields_stay_in_sync_across_launch_replace_upgrade_rename_remove_and_archive(
    ) {
        struct StateFixture {
            _dir: tempfile::TempDir,
            state: Arc<AppState>,
            project_id: String,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let app_dir = dir.path().join("app");
        std::fs::create_dir_all(&app_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let project = state
            .store
            .add_project("应用", app_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            _dir: dir,
            state: Arc::clone(&state),
            project_id: project.id,
        };

        let mut team = tests::team("team-sync-fields");
        team.name = "初版团队".into();
        team.project_id = sf.project_id.clone();
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }

        // 1. 按需啟動：出生即寫入團隊欄位，執行期快照與資料庫皆帶齊。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid_1, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        let snap = state.sessions.live_runtime(&dev_sid_1).unwrap().snapshot();
        assert_eq!(snap["teamId"], json!(team.id));
        assert_eq!(snap["teamName"], json!("初版团队"));
        assert_eq!(snap["memberName"], json!("后端"));

        // 2. 接替現任成員：新會話帶團隊欄位，再次恢復同一筆時沿用新會話。
        state.sessions.find(&dev_sid_1).unwrap().wait_shell_ready();
        state.sessions.terminate(&dev_sid_1).unwrap();
        assert!(super::wait_ended(
            &state.sessions,
            &dev_sid_1,
            now() + 30_000
        ));
        let dev_next = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("接替后端".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(dev_sid_1.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(dev_next.team_id.as_deref(), Some(team.id.as_str()));
        assert_eq!(dev_next.team_name.as_deref(), Some("初版团队"));
        assert_eq!(dev_next.member_name.as_deref(), Some("后端"));

        let resumed = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("重复恢复".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(dev_sid_1.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(resumed.id, dev_next.id);
        assert_eq!(resumed.team_id, dev_next.team_id);
        assert_eq!(resumed.team_name, dev_next.team_name);
        assert_eq!(resumed.member_name, dev_next.member_name);

        // 3. 團隊改名：執行期快照與已結束祖先的 teamName 同步更新。
        let _ = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(UpdateTeamRequest {
                name: Some("正式团队".into()),
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: None,
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .unwrap();
        let lead_snap = state.sessions.live_runtime(&lead_sid).unwrap().snapshot();
        assert_eq!(lead_snap["teamName"], json!("正式团队"));
        assert_eq!(
            state
                .store
                .session(&dev_sid_1)
                .unwrap()
                .team_name
                .as_deref(),
            Some("正式团队")
        );

        // 4. 移出成員：被移出成員及其祖先鏈全部清除團隊欄位（回到專案資料夾），統籌仍保留。
        let _ = remove_member(
            State(Arc::clone(&state)),
            Path((team.id.clone(), dev_next.id.clone())),
        )
        .await
        .unwrap();
        let dev_next_snap = state
            .sessions
            .live_runtime(&dev_next.id)
            .unwrap()
            .snapshot();
        assert!(dev_next_snap.get("teamId").is_none());
        assert!(state.store.session(&dev_next.id).unwrap().team_id.is_none());
        assert!(state.store.session(&dev_sid_1).unwrap().team_id.is_none());
        assert_eq!(
            state.store.session(&lead_sid).unwrap().team_id.as_deref(),
            Some(team.id.as_str())
        );

        // 5. 歸檔與取消歸檔：歸檔後清除欄位，取消歸檔後恢復現任席位欄位。
        let _ = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(UpdateTeamRequest {
                name: None,
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: Some(true),
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .unwrap();
        assert!(state.store.session(&lead_sid).unwrap().team_id.is_none());
        assert!(state
            .sessions
            .live_runtime(&lead_sid)
            .unwrap()
            .snapshot()
            .get("teamId")
            .is_none());

        let _ = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(UpdateTeamRequest {
                name: None,
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: Some(false),
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .unwrap();
        assert_eq!(
            state.store.session(&lead_sid).unwrap().team_name.as_deref(),
            Some("正式团队")
        );

        // 6. 既有一般父子會話升級為團隊（from_session）：父與子會話同步標上新團隊歸屬。
        let parent_normal = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("主会话".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        let child_normal = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("子工单".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: Some(parent_normal.id.clone()),
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        let _ = from_session(
            State(Arc::clone(&state)),
            Path(parent_normal.id.clone()),
            Json(FromSessionRequest {
                name: Some("升级组".into()),
            }),
        )
        .await
        .unwrap();
        assert_eq!(
            state
                .store
                .session(&parent_normal.id)
                .unwrap()
                .team_name
                .as_deref(),
            Some("升级组")
        );
        assert_eq!(
            state
                .store
                .session(&parent_normal.id)
                .unwrap()
                .member_name
                .as_deref(),
            Some("统筹")
        );
        assert_eq!(
            state
                .store
                .session(&child_normal.id)
                .unwrap()
                .team_name
                .as_deref(),
            Some("升级组")
        );
        assert_eq!(
            state
                .store
                .session(&child_normal.id)
                .unwrap()
                .member_name
                .as_deref(),
            Some("子工单")
        );
    }

    #[tokio::test]
    async fn single_delete_concurrent_replace_failed_adopt_and_withdrawn_handoffs_clear_team_fields(
    ) {
        struct StateFixture {
            _dir: tempfile::TempDir,
            state: Arc<AppState>,
            project_id: String,
            app_dir: std::path::PathBuf,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let app_dir = dir.path().join("app");
        std::fs::create_dir_all(&app_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let project = state
            .store
            .add_project("应用", app_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            _dir: dir,
            state: Arc::clone(&state),
            project_id: project.id,
            app_dir,
        };

        let mut team = tests::team("team-s1-edge");
        team.name = "严格一致性组".into();
        team.project_id = sf.project_id.clone();
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端开发",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        // 模擬團隊中曾有卸任封存的同名「临时统筹」成員，確保撤回的出境候任不會因同名殘留標記。
        let prev_deputy_sid = Uuid::new_v4().to_string();
        state
            .store
            .save_session(&tests::session_info(&prev_deputy_sid, None, 90))
            .unwrap();
        let mut prev_deputy = tests::sample_member(
            &team.id,
            &prev_deputy_sid,
            "临时统筹",
            "acting_leader",
            false,
            2,
        );
        prev_deputy.agent = "shell".into();
        for m in [&lead, &dev, &prev_deputy] {
            insert_member(&state.store, m).unwrap();
        }
        migrate_session_teams(&state.store).unwrap();

        // 1) 成員現任會話 m2 接替祖先 m1，之後單筆刪除現任 m2：成員改回 pending:，留下的祖先 m1 立即清除標記回到專案資料夾。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        state.sessions.terminate(&m1_sid).unwrap();
        let m2 = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("后端第二轮".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(m1_sid.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(m2.team_id.as_deref(), Some(team.id.as_str()));
        assert_eq!(
            state.store.session(&m1_sid).unwrap().team_id.as_deref(),
            Some(team.id.as_str())
        );

        state.sessions.delete(&m2.id).unwrap();
        assert!(state.store.session(&m2.id).is_err());
        let m1_after_delete = state.store.session(&m1_sid).unwrap();
        assert!(m1_after_delete.team_id.is_none());
        assert!(m1_after_delete.team_name.is_none());
        assert!(m1_after_delete.member_name.is_none());

        // 2) 重新啟動成員得到 m3；模擬兩台裝置同時在 adopt_replacement 前恢復 m3，以及 adopt_replacement 收編失敗：
        let mut dev_reloaded = load_members(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "后端开发")
            .unwrap();
        let (m3_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev_reloaded).unwrap();
        state.sessions.terminate(&m3_sid).unwrap();

        // 掛上阻擋 team_members 更新的觸發器：模擬第二台裝置在 spawn 時讀到 m3 仍為現任、但隨後收編失敗（或已被另一台搶先改指）。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER fail_adopt_member BEFORE UPDATE OF session_id ON team_members
                 WHEN OLD.session_id != NEW.session_id
                 BEGIN
                     SELECT RAISE(ABORT, 'simulated concurrent or failed adopt');
                 END;",
            )
            .unwrap();
        let unaccepted = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("未收编的恢复会话".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(m3_sid.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch("DROP TRIGGER fail_adopt_member;")
            .unwrap();
        // 收編寫入失敗但現任成員仍是 m3_sid：沿接替者血緣保留標記並記警告，不先清掉再被後續同步標回。
        assert_eq!(unaccepted.team_id.as_deref(), Some(team.id.as_str()));
        try_sync_session_teams(&state.sessions, &state.store);
        assert_eq!(
            state
                .store
                .session(&unaccepted.id)
                .unwrap()
                .team_id
                .as_deref(),
            Some(team.id.as_str())
        );

        // 接替者仍在執行時會依 replaces 沿用。先結束它，再測啟動與採用之間團隊已改指的情況。
        state
            .sessions
            .find(&unaccepted.id)
            .unwrap()
            .wait_shell_ready();
        state.sessions.terminate(&unaccepted.id).unwrap();
        assert!(super::wait_ended(
            &state.sessions,
            &unaccepted.id,
            now() + 30_000
        ));
        // 成員在 spawn 與 adopt_replacement 之間被改指 n1_pre；n2 未被採用且清除標記。
        let n1_pre = Uuid::new_v4().to_string();
        state
            .store
            .save_session(&tests::session_info(&n1_pre, Some(&m3_sid), 500))
            .unwrap();
        try_sync_session_teams(&state.sessions, &state.store);
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(&format!(
                "CREATE TRIGGER race_other_device AFTER INSERT ON sessions
                 WHEN NEW.id != '{n1_pre}'
                 BEGIN
                     UPDATE team_members SET session_id = '{n1_pre}' WHERE team_id = '{}' AND session_id = '{m3_sid}';
                 END;",
                team.id
            ))
            .unwrap();
        let n2 = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("并发后到的恢复会话".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(m3_sid.clone()),
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch("DROP TRIGGER race_other_device;")
            .unwrap();
        try_sync_session_teams(&state.sessions, &state.store);
        assert!(n2.team_id.is_none());
        assert!(state.store.session(&n2.id).unwrap().team_id.is_none());
        assert!(state
            .sessions
            .live_runtime(&n2.id)
            .unwrap()
            .snapshot()
            .get("teamId")
            .is_none());
        assert_eq!(
            state.store.session(&n1_pre).unwrap().team_id.as_deref(),
            Some(team.id.as_str())
        );

        // 3) 撤回的出境臨時統籌候任（出生帶「临时统筹」，未進 team_members 即撤回）與撤回的回程接替候任皆清除標記。
        let deputy_candidate_id = Uuid::new_v4().to_string();
        let deputy_candidate = state
            .sessions
            .create_handoff_candidate(
                Launch {
                    project_id: sf.project_id.clone(),
                    agent: "shell".into(),
                    args: Vec::new(),
                    title: Some("临时统筹候任".into()),
                    cols: None,
                    rows: None,
                    initial_prompt: None,
                    replaces: None,
                    worktree: None,
                    fork_of: None,
                    parent: None,
                    compare: None,
                    profile: None,
                    origin: None,
                    review_of: None,
                    automation: None,
                    aside: false,
                    ..Default::default()
                },
                sf.app_dir.clone(),
                team_env(&team.id, "acting_leader"),
                deputy_candidate_id.clone(),
                Some(SessionTeam {
                    team_id: team.id.clone(),
                    team_name: team.name.clone(),
                    member_name: "临时统筹".into(),
                }),
            )
            .unwrap();
        assert_eq!(deputy_candidate.member_name.as_deref(), Some("临时统筹"));
        // 交接撤回未進 team_members：即使團隊裡已有上一任同名「临时统筹」，此候任標記仍被清除。
        try_sync_session_teams(&state.sessions, &state.store);
        assert!(state
            .store
            .session(&deputy_candidate_id)
            .unwrap()
            .team_id
            .is_none());

        state.sessions.terminate(&lead_sid).unwrap();
        let inbound_candidate_id = Uuid::new_v4().to_string();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(&format!(
                "INSERT INTO team_leader_terms (term_id, team_id, primary_session_id, deputy_session_id, phase, effective_holder_id, epoch, start_request_id, created_at)
                 VALUES ('term-in', '{tid}', '{lead_sid}', '{prev_deputy_sid}', 'returning', NULL, 2, 'req-1', 1000);
                 INSERT INTO team_leader_transfers VALUES ('op-in', '{tid}', 'term-in', 'inbound', '{prev_deputy_sid}', 2, 2, 0, 'req-2', 'fp-2', 'frozen', 1);
                 INSERT INTO team_leader_leave_work (operation_id, team_id, target_session_id, started_at, target_owned)
                 VALUES ('op-in', '{tid}', '{inbound_candidate_id}', 1000, 1);",
                tid = team.id
            ))
            .unwrap();
        let inbound_candidate = state
            .sessions
            .create_handoff_candidate(
                Launch {
                    project_id: sf.project_id.clone(),
                    agent: "shell".into(),
                    args: Vec::new(),
                    title: Some("回程统筹候任".into()),
                    cols: None,
                    rows: None,
                    initial_prompt: None,
                    replaces: Some(lead_sid.clone()),
                    worktree: None,
                    fork_of: None,
                    parent: None,
                    compare: None,
                    profile: None,
                    origin: None,
                    review_of: None,
                    automation: None,
                    aside: false,
                    ..Default::default()
                },
                sf.app_dir.clone(),
                team_env(&team.id, "leader"),
                inbound_candidate_id.clone(),
                None,
            )
            .unwrap();
        assert_eq!(inbound_candidate.team_id.as_deref(), Some(team.id.as_str()));
        // 候任剛啟動時互動 shell 可能漏接 SIGHUP；確認提示符就緒才模擬撤回。
        state
            .sessions
            .find(&inbound_candidate_id)
            .unwrap()
            .wait_shell_ready();
        state.sessions.terminate(&inbound_candidate_id).unwrap();
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                "UPDATE team_leader_transfers SET state = 'rolledBack' WHERE id = 'op-in';
                 UPDATE team_leader_terms SET phase = 'active', effective_holder_id = deputy_session_id WHERE term_id = 'term-in';",
            )
            .unwrap();
        assert!(super::wait_ended(
            &state.sessions,
            &inbound_candidate_id,
            now() + 30_000
        ));
        assert!(state
            .sessions
            .detach_unadopted_handoff_replacement(&inbound_candidate_id)
            .unwrap());
        let detached = state.store.session(&inbound_candidate_id).unwrap();
        assert!(detached.replaces.is_none());
        assert!(detached.team_id.is_none());
    }

    #[tokio::test]
    async fn long_running_sessions_beyond_thousand_limit_still_sync_and_clear_on_remove_or_archive()
    {
        struct StateFixture {
            _dir: tempfile::TempDir,
            state: Arc<AppState>,
            project_id: String,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let app_dir = dir.path().join("app");
        std::fs::create_dir_all(&app_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let project = state
            .store
            .add_project("应用", app_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            _dir: dir,
            state: Arc::clone(&state),
            project_id: project.id,
        };

        let mut team = tests::team("team-over-1000");
        team.name = "长跑团队".into();
        team.project_id = sf.project_id.clone();
        insert_team(&state.store, &team).unwrap();
        let mut lead = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev = tests::sample_member(
            &team.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            1,
        );
        dev.agent = "shell".into();
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }

        // 先啟動統籌與成員（rowid 為 1 與 2），隨後插入 1050 筆新會話讓它們掉出 Store::sessions() 的 LIMIT 1000 之外。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut lead).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut dev).unwrap();
        {
            let mut conn = state.store.0.lock().unwrap();
            let tx = conn.transaction().unwrap();
            for idx in 0..1050 {
                let id = format!("filler-{idx:04}");
                let raw =
                    serde_json::to_string(&tests::session_info(&id, None, 10_000 + idx)).unwrap();
                tx.execute(
                    "INSERT INTO sessions (id, data) VALUES (?1, ?2)",
                    params![id, raw],
                )
                .unwrap();
            }
            tx.commit().unwrap();
        }
        assert!(
            !state
                .store
                .sessions()
                .unwrap()
                .iter()
                .any(|s| s.id == lead_sid || s.id == dev_sid),
            "早期會話應已落在 LIMIT 1000 之外"
        );

        // 移出成員：即使在 1000 筆之外且仍在執行，記憶體快照與資料庫標記皆立即清除。
        let _ = remove_member(
            State(Arc::clone(&state)),
            Path((team.id.clone(), dev_sid.clone())),
        )
        .await
        .unwrap();
        assert!(state.store.session(&dev_sid).unwrap().team_id.is_none());
        assert!(state
            .sessions
            .live_runtime(&dev_sid)
            .unwrap()
            .snapshot()
            .get("teamId")
            .is_none());

        // 歸檔團隊（不結束會話）：1000 筆之外仍在執行的統籌會話標記同樣立即清除。
        let _ = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(UpdateTeamRequest {
                name: None,
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: Some(true),
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .unwrap();
        assert!(state.store.session(&lead_sid).unwrap().team_id.is_none());
        assert!(state
            .sessions
            .live_runtime(&lead_sid)
            .unwrap()
            .snapshot()
            .get("teamId")
            .is_none());
    }

    #[tokio::test]
    async fn backfill_and_sync_failures_only_warn_without_blocking_open_or_team_endpoints() {
        struct StateFixture {
            dir: tempfile::TempDir,
            state: Arc<AppState>,
            project_id: String,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let app_dir = dir.path().join("app");
        std::fs::create_dir_all(&app_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let project = state
            .store
            .add_project("应用", app_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            dir,
            state: Arc::clone(&state),
            project_id: project.id,
        };

        // 先建立父子會話與一筆待加入團隊的成員會話。
        let parent = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("父会话".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();
        let _child = state
            .sessions
            .create(Launch {
                project_id: sf.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: Some("子会话".into()),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: None,
                origin: Some(parent.id.clone()),
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            })
            .unwrap();

        // 加上阻擋 sessions 表 UPDATE 的觸發器，讓所有同步寫入會話團隊欄位必然失敗。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                "CREATE TRIGGER block_session_team_update BEFORE UPDATE ON sessions
                 BEGIN
                     SELECT RAISE(ABORT, 'simulated session update failure');
                 END;",
            )
            .unwrap();

        // 1) 建立團隊照常成功。
        let resp = create_team(
            State(Arc::clone(&state)),
            Json(CreateTeamRequest {
                name: "容错组".into(),
                project_id: sf.project_id.clone(),
                auto_worktree: false,
                idle_sleep_minutes: Some(30),
                notify_leader: true,
                require_plan_approval: false,
                rework_limit: None,
                watchdog_profile: None,
                members: vec![
                    CreateMemberSpec {
                        display_name: "统筹".into(),
                        role: Some("leader".into()),
                        agent: "shell".into(),
                        args: Vec::new(),
                        profile: None,
                        context_window: None,
                        role_prompt: None,
                        use_worktree: false,
                    },
                    CreateMemberSpec {
                        display_name: "成员甲".into(),
                        role: Some("member".into()),
                        agent: "shell".into(),
                        args: Vec::new(),
                        profile: None,
                        context_window: None,
                        role_prompt: None,
                        use_worktree: false,
                    },
                ],
            }),
        )
        .await
        .ok()
        .expect("同步失敗不應阻斷 create_team")
        .into_response();
        assert_eq!(resp.status(), StatusCode::CREATED);

        // 2) 由會話升級為團隊（from_session）照常成功並推進 revision。
        let rev_before = revision();
        let resp = from_session(
            State(Arc::clone(&state)),
            Path(parent.id.clone()),
            Json(FromSessionRequest {
                name: Some("容错升级组".into()),
            }),
        )
        .await
        .ok()
        .expect("同步失敗不應阻斷 from_session")
        .into_response();
        assert_eq!(resp.status(), StatusCode::CREATED);
        assert!(revision() > rev_before);
        let upgraded_id: String = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT id FROM teams WHERE name = '容错升级组'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let child_member_sid = load_members(&state.store, &upgraded_id)
            .unwrap()
            .into_iter()
            .find(|m| m.role != "leader")
            .unwrap()
            .session_id;

        // 3) 改名、移出成員與歸檔（update_team / remove_member）均照常成功並推進 revision。
        let rev_before = revision();
        let Json(renamed) = update_team(
            State(Arc::clone(&state)),
            Path(upgraded_id.clone()),
            Json(UpdateTeamRequest {
                name: Some("容错改名组".into()),
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: None,
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .expect("同步失敗不應阻斷 update_team 改名");
        assert_eq!(renamed.summary.name, "容错改名组");
        assert!(revision() > rev_before);

        let rev_before = revision();
        let Json(after_remove) = remove_member(
            State(Arc::clone(&state)),
            Path((upgraded_id.clone(), child_member_sid)),
        )
        .await
        .expect("同步失敗不應阻斷 remove_member");
        assert_eq!(after_remove.members.len(), 1);
        assert!(revision() > rev_before);

        let rev_before = revision();
        let Json(archived) = update_team(
            State(Arc::clone(&state)),
            Path(upgraded_id.clone()),
            Json(UpdateTeamRequest {
                name: None,
                auto_worktree: None,
                idle_sleep_minutes: None,
                notify_leader: None,
                require_plan_approval: None,
                rework_limit: None,
                watchdog_profile: None,
                archived: Some(true),
                terminate_sessions: false,
                cleanup_merged_worktrees: false,
                rules: None,
            }),
        )
        .await
        .expect("同步失敗不應阻斷 update_team 歸檔");
        assert_eq!(archived.summary.status, "archived");
        assert!(revision() > rev_before);

        // 4) 即使資料庫存在壞掉的 JSON 列與失敗的 UPDATE 觸發器，重新 Store::open 開庫仍成功不中斷啟動。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO sessions (id, data) VALUES ('corrupt-row', '{not-json')",
                [],
            )
            .unwrap();
        let reopened =
            Store::open(&sf.dir.path().join("data")).expect("開庫回填失敗時應只記警告並正常啟動");
        assert_eq!(reopened.projects().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn deleting_plain_sessions_skips_sync_and_batch_or_project_removal_syncs_at_most_once() {
        struct StateFixture {
            _dir: tempfile::TempDir,
            state: Arc<AppState>,
            team_project_id: String,
            plain_project_id: String,
        }
        impl Drop for StateFixture {
            fn drop(&mut self) {
                self.state.sessions.shutdown();
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let team_dir = dir.path().join("team-app");
        let plain_dir = dir.path().join("plain-app");
        std::fs::create_dir_all(&team_dir).unwrap();
        std::fs::create_dir_all(&plain_dir).unwrap();
        let state = crate::AppState::for_test(dir.path());
        let team_project = state
            .store
            .add_project("团队项目", team_dir.to_str().unwrap())
            .unwrap();
        let plain_project = state
            .store
            .add_project("普通项目", plain_dir.to_str().unwrap())
            .unwrap();
        let sf = StateFixture {
            _dir: dir,
            state: Arc::clone(&state),
            team_project_id: team_project.id,
            plain_project_id: plain_project.id,
        };

        // 先建立一個已歸檔團隊與一個活躍團隊，確保資料庫恆有團隊紀錄（舊版每次刪除都會觸發全量掃描）。
        let mut archived_team = tests::team("team-archived-history");
        archived_team.project_id = sf.team_project_id.clone();
        archived_team.status = "archived".into();
        insert_team(&state.store, &archived_team).unwrap();

        let mut active_team = tests::team("team-active-sync-count");
        active_team.name = "同步计数团队".into();
        active_team.project_id = sf.team_project_id.clone();
        insert_team(&state.store, &active_team).unwrap();

        let mut lead = tests::sample_member(
            &active_team.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut dev1 = tests::sample_member(
            &active_team.id,
            &format!("{PENDING_PREFIX}dev1"),
            "后端",
            "member",
            false,
            1,
        );
        dev1.agent = "shell".into();
        let mut dev2 = tests::sample_member(
            &active_team.id,
            &format!("{PENDING_PREFIX}dev2"),
            "前端",
            "member",
            false,
            2,
        );
        dev2.agent = "shell".into();
        for member in [&lead, &dev1, &dev2] {
            insert_member(&state.store, member).unwrap();
        }

        let make_plain = |project_id: &str, title: &str, parent: Option<String>| {
            state
                .sessions
                .create(Launch {
                    project_id: project_id.into(),
                    agent: "shell".into(),
                    args: Vec::new(),
                    title: Some(title.into()),
                    cols: None,
                    rows: None,
                    initial_prompt: None,
                    replaces: None,
                    worktree: None,
                    fork_of: None,
                    parent,
                    compare: None,
                    profile: None,
                    origin: None,
                    review_of: None,
                    automation: None,
                    aside: false,
                    ..Default::default()
                })
                .unwrap()
        };

        // 1) 刪除一般會話（含附屬終端）、批次隱藏一般會話（連帶刪除附屬終端）、批次刪除多筆一般會話：同步掃描次數皆為 0。
        let plain_with_shells = make_plain(&sf.team_project_id, "带终端普通会话", None);
        let _sh1 = make_plain(
            &sf.team_project_id,
            "终端一",
            Some(plain_with_shells.id.clone()),
        );
        let _sh2 = make_plain(
            &sf.team_project_id,
            "终端二",
            Some(plain_with_shells.id.clone()),
        );

        let plain_to_hide = make_plain(&sf.team_project_id, "待隐藏普通会话", None);
        let _sh3 = make_plain(
            &sf.team_project_id,
            "终端三",
            Some(plain_to_hide.id.clone()),
        );

        let batch_plains: Vec<String> = (0..5)
            .map(|i| make_plain(&sf.team_project_id, &format!("批次普通-{i}"), None).id)
            .collect();

        let plain_proj_sessions: Vec<String> = (0..4)
            .map(|i| make_plain(&sf.plain_project_id, &format!("普通项目会话-{i}"), None).id)
            .collect();
        assert_eq!(plain_proj_sessions.len(), 4);

        let before_plain = state.store.team_sync_scans();
        state.sessions.delete(&plain_with_shells.id).unwrap();
        assert_eq!(
            state.store.team_sync_scans() - before_plain,
            0,
            "單筆刪除含附屬終端的一般會話不應觸發團隊同步掃描"
        );

        let hide_outcome = state.sessions.batch(
            crate::sessions::BatchAction::Hide,
            std::slice::from_ref(&plain_to_hide.id),
        );
        assert_eq!(hide_outcome.done.len(), 1);
        assert_eq!(
            state.store.team_sync_scans() - before_plain,
            0,
            "批次隱藏一般會話並清理附屬終端不應觸發團隊同步掃描"
        );

        let batch_plain_outcome = state
            .sessions
            .batch(crate::sessions::BatchAction::Delete, &batch_plains);
        assert_eq!(batch_plain_outcome.done.len(), 5);
        assert_eq!(
            state.store.team_sync_scans() - before_plain,
            0,
            "批次刪除多筆一般會話不應觸發團隊同步掃描"
        );

        // 移除僅含一般會話的專案：同步掃描次數同樣為 0。
        let removed_plain_count = state.sessions.remove_project(&sf.plain_project_id).unwrap();
        assert_eq!(removed_plain_count, 4);
        assert_eq!(
            state.store.team_sync_scans() - before_plain,
            0,
            "移除無團隊與無團隊欄位會話的專案不應觸發團隊同步掃描"
        );

        // 2) 單筆刪除團隊成員現任會話：精確觸發 1 次同步，並清除留存祖先的團隊欄位。
        let anc1 = Uuid::new_v4().to_string();
        let mut anc1_info = tests::session_info(&anc1, None, 100);
        anc1_info.project_id = sf.team_project_id.clone();
        state.store.save_session(&anc1_info).unwrap();

        let cur1 = Uuid::new_v4().to_string();
        let mut cur1_info = tests::session_info(&cur1, Some(&anc1), 200);
        cur1_info.project_id = sf.team_project_id.clone();
        state.store.save_session(&cur1_info).unwrap();
        replace_member_session(&state.store, &active_team.id, &dev1.session_id, &cur1).unwrap();
        dev1.session_id = cur1.clone();
        try_sync_session_teams(&state.sessions, &state.store);
        assert_eq!(
            state.store.session(&anc1).unwrap().team_id.as_deref(),
            Some(active_team.id.as_str())
        );

        let before_single_team = state.store.team_sync_scans();
        state.sessions.delete(&cur1).unwrap();
        assert_eq!(
            state.store.team_sync_scans() - before_single_team,
            1,
            "單筆刪除團隊成員會話應精確觸發 1 次同步"
        );
        assert!(state.store.session(&anc1).unwrap().team_id.is_none());

        // 3) 批次刪除多筆含團隊成員與帶團隊欄位的會話：整批刪完只統一觸發 1 次同步。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &active_team, &mut lead).unwrap();
        let (dev2_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &active_team, &mut dev2).unwrap();
        let _lead_shell = make_plain(&sf.team_project_id, "统筹终端", Some(lead_sid.clone()));
        let extra_plain = make_plain(&sf.team_project_id, "混入批次的普通会话", None);

        let before_batch_team = state.store.team_sync_scans();
        let batch_mix = vec![lead_sid.clone(), extra_plain.id.clone(), dev2_sid.clone()];
        let mix_outcome = state
            .sessions
            .batch(crate::sessions::BatchAction::Delete, &batch_mix);
        assert_eq!(mix_outcome.done.len(), 3);
        assert_eq!(
            state.store.team_sync_scans() - before_batch_team,
            1,
            "批次刪除多筆團隊成員與一般會話應只在最後統一同步 1 次"
        );

        // 4) 移除包含多個團隊與團隊會話的專案：全部刪完後最多只統一觸發 1 次同步。
        let mut refreshed_lead = load_members(&state.store, &active_team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.role == "leader")
            .unwrap();
        let mut refreshed_dev = load_members(&state.store, &active_team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "前端")
            .unwrap();
        let (_restarted_lead, _) = ensure_member_running(
            &state.sessions,
            &state.store,
            &active_team,
            &mut refreshed_lead,
        )
        .unwrap();
        let (_restarted_dev, _) = ensure_member_running(
            &state.sessions,
            &state.store,
            &active_team,
            &mut refreshed_dev,
        )
        .unwrap();
        let _more_plain = make_plain(&sf.team_project_id, "项目内普通会话", None);

        let before_remove_proj = state.store.team_sync_scans();
        let removed_team_proj = state.sessions.remove_project(&sf.team_project_id).unwrap();
        assert!(removed_team_proj >= 3);
        assert_eq!(
            state.store.team_sync_scans() - before_remove_proj,
            1,
            "移除含多個團隊會話的專案在全部刪完後最多只應同步 1 次"
        );
    }

    #[test]
    fn session_team_updates_tolerates_and_cleans_non_string_json_fields() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("data")).unwrap();
        let mut team = tests::team("team-malformed");
        team.name = "类型容错组".into();
        insert_team(&store, &team).unwrap();
        let lead = tests::sample_member(&team.id, "s-good-lead", "统筹", "leader", false, 0);
        insert_member(&store, &lead).unwrap();
        store
            .save_session(&tests::session_info("s-good-lead", None, 100))
            .unwrap();

        // 插入 replaces 與 teamId 等欄位為整數／陣列／物件的異常舊資料列。
        store
            .0
            .lock()
            .unwrap()
            .execute_batch(
                r#"INSERT INTO sessions (id, data) VALUES
                   ('s-bad-types', '{"id":"s-bad-types","projectId":"p1","title":"旧记录","agent":"claude","executable":"claude","args":[],"createdAt":100,"status":"exited","replaces":12345,"teamId":999,"teamName":["数组"],"memberName":{"bad":true}}');"#,
            )
            .unwrap();

        migrate_session_teams(&store).expect("非字串 JSON 欄位不應讓團隊歸屬同步失敗");
        assert_eq!(
            store.session("s-good-lead").unwrap().team_id.as_deref(),
            Some("team-malformed")
        );
        // 異常的非字串團隊欄位也已被一併清理。
        assert!(!store.session_has_team("s-bad-types").unwrap());
    }

    #[test]
    fn member_done_report_requires_structured_fields_and_validates_git_commits() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project_dir = dir.path().join("repo");
        std::fs::create_dir(&project_dir).unwrap();
        let run_git = |cwd: &std::path::Path, args: &[&str]| -> String {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(cwd)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        run_git(&project_dir, &["init", "-q", "-b", "main"]);
        run_git(&project_dir, &["config", "user.name", "tester"]);
        run_git(&project_dir, &["config", "user.email", "t@example.com"]);
        std::fs::write(project_dir.join("README.md"), "base\n").unwrap();
        run_git(&project_dir, &["add", "."]);
        run_git(&project_dir, &["commit", "-q", "-m", "base"]);
        let c1 = run_git(&project_dir, &["rev-parse", "--short", "HEAD"]);
        let blob_hash = run_git(&project_dir, &["hash-object", "README.md"]);

        // 模擬成員的獨立 worktree 並在其上建立第二筆提交。
        let wt_dir = dir.path().join("wt-dev");
        run_git(
            &project_dir,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "team/dev-work",
                wt_dir.to_str().unwrap(),
            ],
        );
        std::fs::write(wt_dir.join("README.md"), "base\ndev\n").unwrap();
        run_git(&wt_dir, &["commit", "-qam", "dev work"]);
        let c2 = run_git(&wt_dir, &["rev-parse", "--short", "HEAD"]);

        let project = state
            .store
            .add_project("报告项目", project_dir.to_str().unwrap())
            .unwrap();
        let mut team = tests::team("team-structured-report");
        team.project_id = project.id.clone();
        insert_team(&state.store, &team).unwrap();

        let lead = tests::sample_member(&team.id, "s-lead", "统筹", "leader", false, 0);
        let dev = tests::sample_member(&team.id, "s-dev", "后端", "member", true, 1);
        let other = tests::sample_member(&team.id, "s-other", "测试", "member", false, 2);
        for m in [&lead, &dev, &other] {
            insert_member(&state.store, m).unwrap();
        }
        // 登記成員會話與其 worktree 路徑，確認提交查核取到成員工作目錄。
        let mut dev_info = tests::session_info(&dev.session_id, Some(&team.id), 100);
        dev_info.project_id = project.id.clone();
        dev_info.worktree = Some(crate::worktree::Worktree {
            name: "wt-dev".into(),
            path: wt_dir.to_string_lossy().into_owned(),
            branch: "team/dev-work".into(),
            base: "main".into(),
            base_commit: c1.clone(),
            prefix: String::new(),
            removed_at: None,
            ..Default::default()
        });
        state.store.save_session(&dev_info).unwrap();

        let add_task = |id: &str, code: &str, title: &str, assignee: &str| {
            let now_ms = now();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks
                 (id, team_id, code, title, prompt, assignee_session_id, status, created_at, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'running', ?7, ?7)",
                params![id, team.id, code, title, title, assignee, now_ms as i64],
            )
            .unwrap();
        };
        add_task("task-1", "T01", "完成任务一", &dev.session_id);
        add_task("task-2", "T02", "文档任务二", &dev.session_id);
        add_task("task-3", "T03", "统筹验收三", &other.session_id);

        // 1) 成員回報別人的任務時優先被權限檢查拒絕。
        let err = ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T03", "status": "done", "summary": "越权"}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("不是分派给你的"), "{err}");

        // 2) 成員 --status done 只傳 --summary（等同舊版 CLI）時拒絕，且訊息列出四個必填參數。
        let err = ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T01", "status": "done", "summary": "旧格式完成"}),
        )
        .unwrap_err()
        .to_string();
        for flag in ["--commit", "--changes", "--verification", "--notes"] {
            assert!(err.contains(flag), "缺少提示 {flag}：{err}");
        }

        // 3) 缺少任一固定欄位亦拒絕並指出缺失項。
        let err = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T01",
                "status": "done",
                "commits": [c1],
                "changes": "改动 A",
                "verification": "cargo test 通过",
            }),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("--notes"), "{err}");

        // 4) 查不到的提交編號、非 commit 物件（blob）、無效格式與「无」混用皆應拒絕並寫明提交編號。
        for (bad_commits, expect) in [
            (vec!["deadbeef1234"], "deadbeef1234"),
            (vec![blob_hash.as_str()], blob_hash.as_str()),
            (vec!["--batch"], "--batch"),
            (vec!["无", c1.as_str()], "不能与其他提交编号同时使用"),
        ] {
            let err = ipc_report(
                &state,
                &team,
                &dev,
                &json!({
                    "task": "T01",
                    "status": "done",
                    "commits": bad_commits,
                    "changes": "改动 A",
                    "verification": "cargo test 通过",
                    "notes": "无",
                }),
            )
            .unwrap_err()
            .to_string();
            assert!(err.contains(expect), "预期包含 {expect}，实际：{err}");
        }

        // 5) running、blocked、無 status 的階段回報照舊只用 --summary 成功。
        for st in [None, Some("running"), Some("blocked")] {
            let res = ipc_report(
                &state,
                &team,
                &dev,
                &json!({"task": "T01", "status": st, "summary": "阶段进展"}),
            )
            .unwrap();
            assert_eq!(res["ok"], true);
        }

        // 6) 成員以真實多筆提交完成 T01，後端照固定順序組裝四段結論寫入時間線。
        let res = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T01",
                "status": "done",
                "commits": [c1, c2],
                "changes": "- server/src/teams.rs: 新增固定字段校验",
                "verification": "cargo test --lib teams::（通过）",
                "notes": "需注意整合时同步更新文档",
            }),
        )
        .unwrap();
        assert_eq!(res["ok"], true);
        let events = load_events(&state.store, &team.id, 0).unwrap();
        let done_ev = events
            .iter()
            .find(|e| e.kind == "task_done" && e.task_id.as_deref() == Some("task-1"))
            .expect("应写入 task_done 事件");
        let text = done_ev.payload["text"].as_str().unwrap();
        let expected = format!(
            "### 提交\n{c1}、{c2}\n\n### 改动\n- server/src/teams.rs: 新增固定字段校验\n\n### 验证\ncargo test --lib teams::（通过）\n\n### 未覆盖与注意事项\n需注意整合时同步更新文档"
        );
        assert_eq!(text, expected);

        // 7) 沒有程式改動的任務可用 `--commit 无` 完成。
        let res = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T02",
                "status": "done",
                "commits": ["无"],
                "changes": "调研方案整理完毕",
                "verification": "已核对相关源码与文档",
                "notes": "无代码改动",
            }),
        )
        .unwrap();
        assert_eq!(res["ok"], true);
        let events = load_events(&state.store, &team.id, 0).unwrap();
        let doc_ev = events
            .iter()
            .find(|e| e.kind == "task_done" && e.task_id.as_deref() == Some("task-2"))
            .expect("应写入 T02 task_done 事件");
        assert!(doc_ev.payload["text"]
            .as_str()
            .unwrap()
            .starts_with("### 提交\n无\n\n### 改动\n"));

        // 8) 當值統籌驗收別人的任務仍可使用 --summary，不受成員固定欄位限制。
        let res = ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": "T03", "status": "done", "summary": "验收通过"}),
        )
        .unwrap();
        assert_eq!(res["ok"], true);
    }

    #[test]
    fn member_done_report_falls_back_to_project_dir_when_worktree_removed() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project_dir = dir.path().join("repo");
        std::fs::create_dir(&project_dir).unwrap();
        let run_git = |cwd: &std::path::Path, args: &[&str]| -> String {
            let out = std::process::Command::new("git")
                .args(args)
                .current_dir(cwd)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        run_git(&project_dir, &["init", "-q", "-b", "main"]);
        run_git(&project_dir, &["config", "user.name", "tester"]);
        run_git(&project_dir, &["config", "user.email", "t@example.com"]);
        std::fs::write(project_dir.join("README.md"), "base\n").unwrap();
        run_git(&project_dir, &["add", "."]);
        run_git(&project_dir, &["commit", "-q", "-m", "base"]);
        let base_commit = run_git(&project_dir, &["rev-parse", "--short", "HEAD"]);

        let wt_dir = dir.path().join("wt-removed");
        run_git(
            &project_dir,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "team/removed-wt",
                wt_dir.to_str().unwrap(),
            ],
        );
        std::fs::write(wt_dir.join("README.md"), "base\nworktree\n").unwrap();
        run_git(&wt_dir, &["commit", "-qam", "worktree commit"]);
        let wt_commit = run_git(&wt_dir, &["rev-parse", "--short", "HEAD"]);
        // 刪除工作樹目錄（模擬從頁面移除 worktree 後，成員改在專案目錄繼續工作與提交）。
        run_git(
            &project_dir,
            &["worktree", "remove", wt_dir.to_str().unwrap()],
        );
        assert!(!wt_dir.exists());

        std::fs::write(project_dir.join("README.md"), "base\nproject\n").unwrap();
        run_git(&project_dir, &["commit", "-qam", "project commit"]);
        let project_commit = run_git(&project_dir, &["rev-parse", "--short", "HEAD"]);

        let project = state
            .store
            .add_project("退回项目", project_dir.to_str().unwrap())
            .unwrap();
        let mut team = tests::team("team-removed-wt");
        team.project_id = project.id.clone();
        insert_team(&state.store, &team).unwrap();

        let lead = tests::sample_member(&team.id, "s-lead", "统筹", "leader", false, 0);
        let dev = tests::sample_member(&team.id, "s-dev", "后端", "member", true, 1);
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();

        let mut dev_info = tests::session_info(&dev.session_id, Some(&team.id), 100);
        dev_info.project_id = project.id.clone();
        dev_info.worktree = Some(crate::worktree::Worktree {
            name: "wt-removed".into(),
            path: wt_dir.to_string_lossy().into_owned(),
            branch: "team/removed-wt".into(),
            base: "main".into(),
            base_commit,
            prefix: String::new(),
            removed_at: Some(now()),
            ..Default::default()
        });
        state.store.save_session(&dev_info).unwrap();

        let add_task = |id: &str, code: &str| {
            let now_ms = now();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks
                 (id, team_id, code, title, prompt, assignee_session_id, status, created_at, updated_at)
                 VALUES (?1, ?2, ?3, '工作树已删任务', '完成并汇报', ?4, 'running', ?5, ?5)",
                params![id, team.id, code, dev.session_id, now_ms as i64],
            )
            .unwrap();
        };
        add_task("task-rm-1", "T01");
        add_task("task-rm-2", "T02");

        // 1) worktree 已標記 removed_at 且目錄不存在時，退回專案目錄仍可查到專案與原分支提交並完成回報。
        let res = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T01",
                "status": "done",
                "commits": [wt_commit, project_commit],
                "changes": "工作树已删除后在项目目录提交",
                "verification": "cargo test --lib teams:: 通过",
                "notes": "无",
            }),
        )
        .unwrap();
        assert_eq!(res["ok"], true);

        // 2) 即使 removed_at 尚未更新但工作樹目錄已不存在，同樣退回專案目錄；查不到的提交回報純中文錯誤。
        dev_info.worktree.as_mut().unwrap().removed_at = None;
        state.store.save_session(&dev_info).unwrap();
        let res = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T02",
                "status": "done",
                "commits": [project_commit],
                "changes": "目录消失时退回项目目录",
                "verification": "cargo test --lib teams:: 通过",
                "notes": "无",
            }),
        )
        .unwrap();
        assert_eq!(res["ok"], true);

        let err = ipc_report(
            &state,
            &team,
            &dev,
            &json!({
                "task": "T02",
                "status": "done",
                "commits": ["deadbeef9999"],
                "changes": "无效提交检查",
                "verification": "预期失败",
                "notes": "无",
            }),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("deadbeef9999"), "{err}");
        assert!(
            !err.contains("No such file") && !err.contains("os error"),
            "{err}"
        );
    }

    #[tokio::test]
    async fn progress_report_rejects_done_and_cancelled_tasks_without_clearing_finished_at() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = tests::team("team-progress-guard");
        team.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let lead = tests::sample_member(&team.id, "s-lead", "统筹", "leader", false, 0);
        let dev = tests::sample_member(&team.id, "s-dev", "后端", "member", false, 1);
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }

        // 1. 成員剛回報完成（未驗收）：帶 --task 與不帶 --task 的進度回報皆須被拒且不改狀態與完成時間。
        let mut t1 = tests::task(&team.id, "t-844", "s-dev", "running");
        t1.code = "T844".into();
        t1.delivered_at = Some(1_000);
        insert_task(&state.store, &t1).unwrap();
        ipc_report(
            &state,
            &team,
            &dev,
            &test_member_done(Some("T844"), "已完成主体实现"),
        )
        .unwrap();
        let done_task = load_tasks(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-844")
            .unwrap();
        assert_eq!(done_task.status, "done");
        let finished_at = done_task.finished_at.expect("完成任务必须记录完成时间");

        for req in [
            json!({"task": "T844", "status": "running", "summary": "还在跑测试"}),
            json!({"status": "running", "summary": "定时进度汇报"}),
        ] {
            let err = ipc_report(&state, &team, &dev, &req).unwrap_err();
            assert!(
                err.to_string()
                    .contains("任务 T844 已完成，不能再汇报进度；如需继续，请统筹续派"),
                "CLI 进度汇报错误不符：{err}"
            );
            let after = load_tasks(&state.store, &team.id)
                .unwrap()
                .into_iter()
                .find(|t| t.id == "t-844")
                .unwrap();
            assert_eq!(after.status, "done");
            assert_eq!(after.finished_at, Some(finished_at));
        }

        // HTTP 對應接口同樣拒絕成員對已完成任務回報進度，狀態與完成時間維持不變。
        let test_cred = || Credential {
            id: "cred-1".into(),
            token_id: "tok-1".into(),
            device: false,
        };
        let http_res = report_update(
            State(Arc::clone(&state)),
            Extension(test_cred()),
            Path(team.id.clone()),
            Json(ReportUpdateRequest {
                session_id: "s-dev".into(),
                task_id: Some("t-844".into()),
                summary: "HTTP 进度汇报".into(),
                status: Some("running".into()),
                waiting_on: None,
                page: None,
                owner_key: None,
            }),
        )
        .await;
        let http_err = http_res.unwrap_err();
        assert_eq!(http_err.0, axum::http::StatusCode::BAD_REQUEST);
        assert!(
            http_err
                .1
                .contains("任务 T844 已完成，不能再汇报进度；如需继续，请统筹续派"),
            "HTTP 进度汇报错误不符：{}",
            http_err.1
        );
        let after_http = load_tasks(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-844")
            .unwrap();
        assert_eq!(after_http.status, "done");
        assert_eq!(after_http.finished_at, Some(finished_at));

        // 2. 統籌驗收後（reviewed）：成員與統籌的 running 回報皆不得改回進行中或清掉完成時間。
        ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": "T844", "status": "done", "summary": "验收通过"}),
        )
        .unwrap();
        let err_member = ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T844", "status": "running", "summary": "延迟的进度"}),
        )
        .unwrap_err();
        assert!(
            err_member.to_string().contains("任务 T844 已完成"),
            "{err_member}"
        );
        let err_leader = ipc_report(
            &state,
            &team,
            &lead,
            &json!({"task": "T844", "status": "running", "summary": "误改状态"}),
        )
        .unwrap_err();
        assert!(
            err_leader.to_string().contains("任务 T844 已完成"),
            "{err_leader}"
        );
        let after_reviewed = load_tasks(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-844")
            .unwrap();
        assert_eq!(after_reviewed.status, "done");
        assert_eq!(after_reviewed.finished_at, Some(finished_at));

        // 3. 已取消的任務收到進度回報（CLI 與 HTTP）：同樣拒絕且不改動狀態與結束時間。
        let mut t2 = tests::task(&team.id, "t-845", "s-dev", "cancelled");
        t2.code = "T845".into();
        t2.delivered_at = Some(2_000);
        t2.finished_at = Some(2_500);
        insert_task(&state.store, &t2).unwrap();
        let err_cancel_cli = ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T845", "status": "running", "summary": "取消后汇报进度"}),
        )
        .unwrap_err();
        assert!(
            err_cancel_cli
                .to_string()
                .contains("任务 T845 已取消，不能再汇报进度；如需继续，请统筹续派"),
            "{err_cancel_cli}"
        );
        let err_cancel_http = report_update(
            State(Arc::clone(&state)),
            Extension(test_cred()),
            Path(team.id.clone()),
            Json(ReportUpdateRequest {
                session_id: "s-dev".into(),
                task_id: Some("t-845".into()),
                summary: "取消后 HTTP 汇报进度".into(),
                status: Some("running".into()),
                waiting_on: None,
                page: None,
                owner_key: None,
            }),
        )
        .await
        .unwrap_err();
        assert_eq!(err_cancel_http.0, axum::http::StatusCode::BAD_REQUEST);
        assert!(
            err_cancel_http
                .1
                .contains("任务 T845 已取消，不能再汇报进度；如需继续，请统筹续派"),
            "{}",
            err_cancel_http.1
        );
        let after_cancel = load_tasks(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|t| t.id == "t-845")
            .unwrap();
        assert_eq!(after_cancel.status, "cancelled");
        assert_eq!(after_cancel.finished_at, Some(2_500));
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn blocked_task_next_turn_is_unattributed_and_does_not_attach_old_done_task() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = tests::team("team-blocked-turn");
        team.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let lead = tests::sample_member(&team.id, "s-lead", "统筹", "leader", false, 0);
        let dev = tests::sample_member(&team.id, "s-dev", "前端", "member", false, 1);
        for m in [&lead, &dev] {
            insert_member(&state.store, m).unwrap();
        }

        // 已完成的舊任務：成員曾自行回報完成，統籌尚未驗收。
        let mut old_done = tests::task(&team.id, "t-609", "s-dev", "done");
        old_done.code = "T609".into();
        old_done.title = "旧的已完成任务".into();
        old_done.created_at = 1_000;
        old_done.delivered_at = Some(1_100);
        old_done.updated_at = 1_500;
        old_done.finished_at = Some(1_500);
        insert_task(&state.store, &old_done).unwrap();
        append_event(
            &state.store,
            &team.id,
            "task_done",
            Some("s-dev"),
            Some(&old_done.id),
            json!({"text": "旧任务已完成"}),
        )
        .unwrap();

        // 目前唯一進行中的新任務：成員回報受阻。
        let mut current = tests::task(&team.id, "t-842", "s-dev", "running");
        current.code = "T842".into();
        current.title = "当前进行中任务".into();
        current.created_at = 2_000;
        current.delivered_at = Some(2_100);
        current.updated_at = 2_100;
        insert_task(&state.store, &current).unwrap();
        ipc_report(
            &state,
            &team,
            &dev,
            &json!({"task": "T842", "status": "blocked", "summary": "等待接口定稿", "waitingOn": "leader"}),
        )
        .unwrap();
        notice::clear_notice_memory(&team.id);

        // 受阻後的下一輪回覆：不得退回歸屬到舊任務，也不得產生帶「验收通过」的舊任務通知。
        {
            let locks = team_locks(&team.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &team,
                &dev,
                "已向统筹说明 T842 的阻塞点，等待接口定稿后继续。",
                None,
                "rk-after-blocked",
                false,
            ));
        }
        let events = load_events(&state.store, &team.id, 0).unwrap();
        let last = events.last().unwrap();
        assert_eq!(last.kind, "member_update");
        assert!(
            last.task_id.is_none(),
            "受阻后的回合不得归属到旧已完成任务：{:?}",
            last.task_id
        );
        assert!(last.payload["taskCode"].is_null());
        let pending = notice::pending_notices(&team.id);
        assert!(
            pending.is_empty(),
            "受阻后的回合不应排队旧已完成任务的验收通知：{pending:?}"
        );
        notice::clear_notice_memory(&team.id);
    }
}

/// 團隊規則（`teams/rules.rs`）接進團隊的部分：資料升級、注入角色說明與版本、頁面更新、檢查點。
#[cfg(test)]
mod rules_tests {
    use super::tests::{sample_member, team};
    use super::*;
    use tempfile::tempdir;

    fn brief(state: &AppState, team: &TeamRecord, member: &TeamMemberRecord) -> Option<String> {
        let members = load_members(&state.store, &team.id).unwrap();
        briefing_for(&state.sessions, &state.store, team, &members, member)
    }

    fn last_system_text(store: &Store, team_id: &str) -> String {
        let conn = store.0.lock().unwrap();
        let payload: String = conn
            .query_row(
                "SELECT payload_json FROM team_events WHERE team_id = ?1 AND kind = 'system' ORDER BY seq DESC LIMIT 1",
                params![team_id],
                |row| row.get(0),
            )
            .unwrap();
        serde_json::from_str::<Value>(&payload).unwrap()["text"]
            .as_str()
            .unwrap()
            .to_string()
    }

    #[test]
    fn rules_columns_upgrade_from_the_old_schema() {
        let dir = tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &team("old")).unwrap();
            insert_member(
                &store,
                &sample_member("old", "m1", "成员", "member", false, 1),
            )
            .unwrap();
            let conn = store.0.lock().unwrap();
            for (table, column) in [
                ("teams", "rules_json"),
                ("teams", "rules_version"),
                ("team_members", "rules_sent_version"),
                ("team_tasks", "wait_reason"),
            ] {
                conn.execute(&format!("ALTER TABLE {table} DROP COLUMN {column}"), [])
                    .unwrap();
            }
        }
        let store = Store::open(dir.path()).unwrap();
        let stored = rules::load(&store, "old").unwrap();
        assert_eq!(stored.rules, rules::TeamRules::legacy());
        assert!(!stored.explicit);
        assert_eq!(stored.version, 0);
        let conn = store.0.lock().unwrap();
        let sent: i64 = conn
            .query_row(
                "SELECT rules_sent_version FROM team_members WHERE session_id = 'm1'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(sent, 0);
        conn.query_row("SELECT count(wait_reason) FROM team_tasks", [], |row| {
            row.get::<_, i64>(0)
        })
        .unwrap();
    }

    #[test]
    fn legacy_teams_brief_as_before_and_saved_rules_are_resent_after_a_change() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-brief");
        insert_team(&state.store, &team).unwrap();
        let mut member = sample_member(&team.id, "m-dev", "后端", "member", false, 1);
        member.role_prompt = Some("负责后端".into());
        insert_member(&state.store, &member).unwrap();

        // 舊團隊（沒存過規則）：與規則上線前結構相同（使用無產品名新標頭）。
        assert_eq!(
            brief(&state, &team, &member).unwrap(),
            "【角色说明】\n负责后端\n\n以下是本次的消息："
        );
        set_briefed(&state.store, &team.id, &member.session_id, Some(now())).unwrap();
        assert_eq!(brief(&state, &team, &member), None);

        // 使用者存了規則：版本加一，成員下一次收到訊息時附上「已更新」，角色說明沒改不重送。
        let saved = rules::parse(json!({"git": {"noPush": true}})).unwrap();
        {
            let conn = state.store.0.lock().unwrap();
            assert_eq!(rules::write(&conn, &team.id, &saved).unwrap(), 1);
        }
        let updated = brief(&state, &team, &member).unwrap();
        assert_eq!(
            updated,
            "【团队规则已更新】\n\
             - 不要发起验证（team verify）：由统筹在整合分支统一验证。（执行内核会检查）\n\
             - 完成用 team report --status done 填 --commit、--changes、--verification、--notes，工作树须无未提交文件。（执行内核会检查）\n\
             - 受阻用 team report --status blocked --waiting-on user|leader|member|external|resource；仅需用户决定或操作时用 user。\n\
             - 不要推送到远程仓库：由统筹或用户推送。\n\n\
             以下是本次的消息："
        );
        // 送達之後記下已送的版本，不再重送。
        set_briefed(&state.store, &team.id, &member.session_id, Some(now())).unwrap();
        assert_eq!(brief(&state, &team, &member), None);
        // 換成新對話（首次說明標記清除）：規則在角色說明之前。
        set_briefed(&state.store, &team.id, &member.session_id, None).unwrap();
        let first = brief(&state, &team, &member).unwrap();
        assert!(first.starts_with("【团队规则】\n- 不要发起验证"), "{first}");
        let rules_at = first.find("【团队规则】").unwrap();
        let role_at = first.find("【角色说明】\n负责后端").unwrap();
        assert!(rules_at < role_at);
        assert!(first.ends_with("以下是本次的消息："));
        // 規則與角色說明都改了：兩段都附。
        set_briefed(&state.store, &team.id, &member.session_id, Some(now())).unwrap();
        {
            let conn = state.store.0.lock().unwrap();
            rules::write(&conn, &team.id, &rules::TeamRules::legacy()).unwrap();
            conn.execute(
                "UPDATE team_members SET role_prompt_version = role_prompt_version + 1 WHERE session_id = 'm-dev'",
                [],
            )
            .unwrap();
        }
        let both = brief(&state, &team, &member).unwrap();
        assert!(
            both.starts_with("【团队规则已更新】\n- 不要发起验证"),
            "{both}"
        );
        assert!(both.contains("【角色说明已更新】\n负责后端"));
        assert!(!both.contains("不要推送"));
    }

    #[test]
    fn the_leader_gets_a_summary_of_the_rules() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-leader");
        insert_team(&state.store, &team).unwrap();
        let leader = sample_member(&team.id, "s-leader", "统筹", "leader", false, 0);
        insert_member(&state.store, &leader).unwrap();
        insert_member(
            &state.store,
            &sample_member(&team.id, "s-dev", "后端", "member", false, 1),
        )
        .unwrap();
        let without = brief(&state, &team, &leader).unwrap();
        assert!(!without.contains("团队规则"));
        {
            let conn = state.store.0.lock().unwrap();
            rules::write_initial(
                &conn,
                &team.id,
                &rules::parse(json!({"batch": {"required": true}})).unwrap(),
            )
            .unwrap();
        }
        let text = brief(&state, &team, &leader).unwrap();
        assert!(
            text.contains("【团队规则】\n以下规则已写入成员的角色说明"),
            "{text}"
        );
        assert!(text.contains("\n- 派工时指定批次。"));
        assert!(text.ends_with(notice::USER_LINE));
    }

    #[tokio::test]
    async fn the_page_saves_rules_and_bad_rules_are_refused() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-page");
        insert_team(&state.store, &team).unwrap();
        insert_member(
            &state.store,
            &sample_member(&team.id, "s-leader", "统筹", "leader", false, 0),
        )
        .unwrap();
        let request = |rules: Value| UpdateTeamRequest {
            name: None,
            auto_worktree: None,
            idle_sleep_minutes: None,
            notify_leader: None,
            require_plan_approval: None,
            rework_limit: None,
            watchdog_profile: None,
            archived: None,
            terminate_sessions: false,
            cleanup_merged_worktrees: false,
            rules: Some(rules),
        };
        let Json(reply) = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(request(
                json!({"git": {"protect": ["release"], "noPush": true}, "future": 1}),
            )),
        )
        .await
        .unwrap();
        let saved = reply.summary.rules.expect("存過的規則");
        assert_eq!(saved.git.protect, ["release"]);
        assert_eq!(reply.summary.rules_version, 1);
        assert_eq!(reply.summary.effective_rules.git.protect, ["release"]);
        assert_eq!(serde_json::to_value(&saved).unwrap()["future"], 1);
        assert_eq!(
            last_system_text(&state.store, &team.id),
            "已更新团队规则：Git、其他"
        );
        // 同一份再存一次：沒有變動，不加版本也不寫時間線。
        let Json(again) = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(request(
                json!({"git": {"protect": ["release"], "noPush": true}}),
            )),
        )
        .await
        .unwrap();
        assert_eq!(again.summary.rules_version, 1);
        assert_eq!(
            serde_json::to_value(again.summary.rules.unwrap()).unwrap()["future"],
            1
        );
        // 格式錯誤、驗證不過：400，規則不變。
        for bad in [
            json!({"verify": {"who": "everyone"}}),
            json!({"git": "main"}),
        ] {
            let error = update_team(
                State(Arc::clone(&state)),
                Path(team.id.clone()),
                Json(request(bad)),
            )
            .await
            .err()
            .unwrap();
            assert_eq!(error.into_response().status(), StatusCode::BAD_REQUEST);
        }
        assert_eq!(rules::load(&state.store, &team.id).unwrap().version, 1);
        // 唯讀的 `team rules`：印出規則與版本；開啟自動轉換的成員拿到繁體輸出，未開啟的保持原文。
        let reply = ipc_rules(&state.store, &team).unwrap();
        assert!(reply["text"]
            .as_str()
            .unwrap()
            .starts_with("团队规则（第 1 版），仅用户可在页面上修改："));
        assert_eq!(reply["rulesVersion"], 1);
        let converted = ipc_rules_with(
            &state.store,
            &team,
            Some(&crate::lang_convert::LangConvertConfig::everyday()),
        )
        .unwrap();
        assert!(converted["text"]
            .as_str()
            .unwrap()
            .starts_with("團隊規則（第 1 版），僅使用者可在頁面上修改："));
        assert_eq!(converted["rulesVersion"], 1);
    }

    #[test]
    fn tasks_carry_their_wait_reason() {
        let dir = tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        insert_team(&store, &team("wait")).unwrap();
        for id in ["t1", "t2"] {
            insert_task(&store, &tests::task("wait", id, "m1", "pending")).unwrap();
        }
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET wait_reason = 'waiting_resources' WHERE id = 't1'",
                [],
            )
            .unwrap();
        let tasks = with_wait_reasons(
            &store,
            "wait",
            vec![json!({"id": "t1"}), json!({"id": "t2"})],
        )
        .unwrap();
        assert_eq!(tasks[0]["waitReason"], "waiting_resources");
        assert_eq!(tasks[1]["waitReason"], Value::Null);
    }

    #[test]
    fn structured_reports_follow_the_rule() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-report");
        insert_team(&state.store, &team).unwrap();
        let member = sample_member(&team.id, "s-dev", "后端", "member", false, 1);
        insert_member(&state.store, &member).unwrap();
        let req = json!({"summary": "做完了"});
        // 舊團隊：成員回報完成要填固定欄位。
        let error = resolve_report_summary(&state, &team, &member, &req, Some("done"), false)
            .unwrap_err()
            .to_string();
        assert!(error.contains("--commit"), "{error}");
        // 規則關掉固定欄位：只寫摘要也可以。
        {
            let conn = state.store.0.lock().unwrap();
            rules::write(
                &conn,
                &team.id,
                &rules::parse(json!({"report": {"structured": false}})).unwrap(),
            )
            .unwrap();
        }
        assert_eq!(
            resolve_report_summary(&state, &team, &member, &req, Some("done"), false).unwrap(),
            "做完了"
        );
    }

    #[test]
    fn the_leader_gets_relaxed_rules_notes_when_restrictions_are_lifted() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-leader-relaxed");
        insert_team(&state.store, &team).unwrap();
        let leader = sample_member(&team.id, "s-leader", "统筹", "leader", false, 0);
        insert_member(&state.store, &leader).unwrap();
        insert_member(
            &state.store,
            &sample_member(&team.id, "s-dev", "后端", "member", false, 1),
        )
        .unwrap();
        {
            let conn = state.store.0.lock().unwrap();
            rules::write(
                &conn,
                &team.id,
                &rules::parse(json!({
                    "verify": {"who": "anyone"},
                    "report": {"structured": false}
                }))
                .unwrap(),
            )
            .unwrap();
        }
        let text = brief(&state, &team, &leader).unwrap();
        assert!(
            text.contains("\n- 成员也可以发起验证（team verify）。"),
            "{text}"
        );
        assert!(
            text.contains("\n- 成员汇报完成时可以只写 --summary。"),
            "{text}"
        );
    }

    #[tokio::test]
    async fn old_page_omitting_known_rule_fields_keeps_stored_values() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = team("rules-json-merge");
        insert_team(&state.store, &team).unwrap();
        insert_member(
            &state.store,
            &sample_member(&team.id, "s-leader", "统筹", "leader", false, 0),
        )
        .unwrap();
        let req_with = |rules: Value| UpdateTeamRequest {
            name: None,
            auto_worktree: None,
            idle_sleep_minutes: None,
            notify_leader: None,
            require_plan_approval: None,
            rework_limit: None,
            watchdog_profile: None,
            archived: None,
            terminate_sessions: false,
            cleanup_merged_worktrees: false,
            rules: Some(rules),
        };
        // 先存一組非預設的已知欄位。
        let _ = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(req_with(json!({
                "git": {"protect": ["main"], "noPush": true},
                "batch": {"required": true, "fileOwnership": "warn"},
                "heartbeat": {"progressMinutes": 20},
                "notes": "保持原有守则"
            }))),
        )
        .await
        .unwrap();
        // 模擬舊版頁面只送它認識的部分欄位，省略 git.noPush、batch、notes；顯式送 null 可清空欄位。
        let Json(reply) = update_team(
            State(Arc::clone(&state)),
            Path(team.id.clone()),
            Json(req_with(json!({
                "git": {"protect": ["release"]},
                "heartbeat": {"progressMinutes": null}
            }))),
        )
        .await
        .unwrap();
        let saved = reply.summary.rules.expect("已存规则");
        assert_eq!(saved.git.protect, ["release"]);
        assert!(saved.git.no_push);
        assert!(saved.batch.required);
        assert_eq!(saved.batch.file_ownership, "warn");
        assert_eq!(saved.heartbeat.progress_minutes, None);
        assert_eq!(saved.notes, "保持原有守则");
    }

    #[test]
    fn report_commit_resolves_symbolic_refs_and_covers_edge_cases() {
        let dir = tempdir().unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        let run_git = |args: &[&str]| -> String {
            let out = std::process::Command::new("git")
                .arg("-C")
                .arg(&repo)
                .args(args)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@t")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@t")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        run_git(&["init", "-q", "-b", "main"]);
        run_git(&["commit", "-q", "--allow-empty", "-m", "init"]);
        let full_hash = run_git(&["rev-parse", "HEAD"]);
        let short8 = &full_hash[..8];

        let state = AppState::for_test(dir.path());
        let mut t = team("report-edge");
        t.project_id = state
            .store
            .add_project("测试仓", repo.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();
        // 沒有獨立工作樹的普通成員：查核提交直接走專案根目錄。
        let member = sample_member(&t.id, "s-dev", "后端", "member", false, 1);
        let deputy = sample_member(&t.id, "s-deputy", "临时统筹", "acting_leader", false, 2);
        insert_member(&state.store, &member).unwrap();
        insert_member(&state.store, &deputy).unwrap();

        // 1. 傳入 HEAD 與 main 時，解析為實際 8 碼短雜湊記錄，不寫成 "HEAD" / "main"。
        let req_refs = json!({
            "commits": ["HEAD", "main"],
            "changes": "更新逻辑",
            "verification": "cargo test 通过",
            "notes": "无"
        });
        let summary_refs =
            resolve_report_summary(&state, &t, &member, &req_refs, Some("done"), false).unwrap();
        assert!(
            summary_refs.contains(&format!("### 提交\n{short8}、{short8}")),
            "{summary_refs}"
        );
        assert!(!summary_refs.contains("HEAD"), "{summary_refs}");
        assert!(!summary_refs.contains("main"), "{summary_refs}");

        // 2. 傳入純十六進位雜湊時原樣保留（無工作樹走專案根目錄）。
        let req_hex = json!({
            "commits": [short8],
            "changes": "更新逻辑",
            "verification": "cargo test 通过",
            "notes": "无"
        });
        let summary_hex =
            resolve_report_summary(&state, &t, &member, &req_hex, Some("done"), false).unwrap();
        assert!(
            summary_hex.contains(&format!("### 提交\n{short8}")),
            "{summary_hex}"
        );

        // 3. 當值代理統籌（is_effective_leader = true）可用 --summary 驗收。
        assert_eq!(
            resolve_report_summary(
                &state,
                &t,
                &deputy,
                &json!({"summary": "验收通过"}),
                Some("done"),
                true
            )
            .unwrap(),
            "验收通过"
        );

        // 4. 只有空白字元的欄位應視為缺漏並拒絕。
        let blank_err = resolve_report_summary(
            &state,
            &t,
            &member,
            &json!({
                "commits": ["无"],
                "changes": "   \n\t  ",
                "verification": "已测试",
                "notes": "无"
            }),
            Some("done"),
            false,
        )
        .unwrap_err()
        .to_string();
        assert!(blank_err.contains("--changes"), "{blank_err}");

        // 5. 四欄組合後超過 8000 字應拒絕。
        let long_err = resolve_report_summary(
            &state,
            &t,
            &member,
            &json!({
                "commits": ["无"],
                "changes": "改".repeat(MESSAGE_MAX_CHARS),
                "verification": "ok",
                "notes": "无"
            }),
            Some("done"),
            false,
        )
        .unwrap_err()
        .to_string();
        assert!(long_err.contains("8000"), "{long_err}");

        // 6. 專案目錄不是 Git 倉庫時，查核真實提交應報錯。
        let non_git = dir.path().join("plain");
        std::fs::create_dir_all(&non_git).unwrap();
        let mut t_plain = team("report-non-git");
        t_plain.project_id = state
            .store
            .add_project("普通目录", non_git.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t_plain).unwrap();
        let m_plain = sample_member(&t_plain.id, "s-plain", "后端", "member", false, 1);
        insert_member(&state.store, &m_plain).unwrap();
        let non_git_err = resolve_report_summary(
            &state,
            &t_plain,
            &m_plain,
            &json!({
                "commits": [short8],
                "changes": "x",
                "verification": "y",
                "notes": "z"
            }),
            Some("done"),
            false,
        )
        .unwrap_err()
        .to_string();
        assert!(non_git_err.contains("找不到提交"), "{non_git_err}");

        // 7. 成員工作樹已標記 removed_at 且目錄已刪除時，退回專案目錄仍可查核真實提交並記下雜湊。
        let m_removed_wt = sample_member(&t.id, "s-removed-wt", "后端B", "member", true, 3);
        insert_member(&state.store, &m_removed_wt).unwrap();
        let mut wt_info = tests::session_info(&m_removed_wt.session_id, Some(&t.id), 100);
        wt_info.project_id = t.project_id.clone();
        wt_info.worktree = Some(crate::worktree::Worktree {
            name: "wt-gone".into(),
            path: dir
                .path()
                .join("deleted-worktree")
                .to_string_lossy()
                .into_owned(),
            branch: "team/gone".into(),
            base: "main".into(),
            base_commit: full_hash.clone(),
            prefix: String::new(),
            removed_at: Some(now()),
            ..Default::default()
        });
        state.store.save_session(&wt_info).unwrap();
        let summary_removed_wt = resolve_report_summary(
            &state,
            &t,
            &m_removed_wt,
            &json!({
                "commits": [short8],
                "changes": "工作树已删除后提交",
                "verification": "cargo test 通过",
                "notes": "无"
            }),
            Some("done"),
            false,
        )
        .unwrap();
        assert!(
            summary_removed_wt.contains(&format!("### 提交\n{short8}")),
            "{summary_removed_wt}"
        );
    }

    #[tokio::test]
    async fn wake_admission_delays_task_notifies_once_and_allows_force_wake() {
        let dir = tempdir().unwrap();
        let project = dir.path().join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("wake-admit-force");
        t.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        // 關閉本機可用記憶體門檻、僅限制同時喚醒 1 名非統籌成員，確保測試結果與機器可用記憶體無關。
        member_limits::save(
            &state.store,
            &member_limits::MemberLimits {
                wake_min_available: member_limits::Limit::Off,
                max_awake_members: Some(1),
                ..member_limits::MemberLimits::default()
            },
        )
        .unwrap();

        let mut lead = sample_member(
            &t.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut m1 = sample_member(
            &t.id,
            &format!("{PENDING_PREFIX}m1"),
            "后端A",
            "member",
            false,
            1,
        );
        m1.agent = "shell".into();
        let m2_pending = format!("{PENDING_PREFIX}m2");
        let mut m2 = sample_member(&t.id, &m2_pending, "后端B", "member", false, 2);
        m2.agent = "shell".into();
        for m in [&lead, &m1, &m2] {
            insert_member(&state.store, m).unwrap();
        }

        // 統籌不受 maxAwakeMembers 限制，且不計入非統籌已醒人數。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut lead).unwrap();
        // 第 1 名非統籌成員（m1）放行啟動，此時醒著非統籌人數達上限 1。
        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut m1).unwrap();

        // 分派第 1 個任務給 m2：不啟動 m2、任務留為 pending 並記 wait_reason、發 1 則 WakeDelayed 通知。
        let assign_req = |title: &str| AssignTaskRequest {
            task: None,
            now: false,
            assignee_session_id: m2_pending.clone(),
            title: title.into(),
            prompt: Some("执行说明".into()),
            requirement_id: None,
            batch_id: None,
            rework_of: None,
            stage: None,
            stage_name: None,
            step: None,
            review_of: None,
            next: None,
            after: Vec::new(),
        };
        let (_, Json(task1)) = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(assign_req("等待任务一")),
        )
        .await
        .unwrap()
        .into_response()
        .status()
        .eq(&StatusCode::CREATED)
        .then(|| {
            let tasks = load_tasks(&state.store, &t.id).unwrap();
            (StatusCode::CREATED, Json(tasks[0].clone()))
        })
        .unwrap();
        assert_eq!(task1.status, "pending");
        // m2 尚未被喚醒，session_id 仍為 pending。
        assert!(load_members(&state.store, &t.id)
            .unwrap()
            .iter()
            .any(|m| m.session_id == m2_pending));
        let wait_views =
            with_wait_reasons(&state.store, &t.id, vec![json!({"id": task1.id})]).unwrap();
        let wait_text = wait_views[0]["waitReason"].as_str().unwrap();
        assert!(wait_text.contains("已唤醒成员数已达上限"), "{wait_text}");

        // 同一段等待內再派第 2 個任務給 m2：不重複發 WakeDelayed 通知或時間線。
        let resp2 = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(assign_req("等待任务二")),
        )
        .await
        .unwrap()
        .into_response();
        assert_eq!(resp2.status(), StatusCode::CREATED);
        let delayed_events = load_events(&state.store, &t.id, 0)
            .unwrap()
            .into_iter()
            .filter(|e| e.payload["admissionAction"] == "delayed")
            .count();
        assert_eq!(delayed_events, 1, "同一段等待应只记一次暂缓唤醒");
        let delayed_notices = notice::pending_notices(&t.id)
            .into_iter()
            .filter(|n| n.kind == NoticeKind::WakeDelayed)
            .count();
        assert_eq!(delayed_notices, 1, "同一段等待应只通知统筹一次");

        // 頁面直接呼叫 wake_member（未帶 force）：回 409 waiting_resources。
        let denied = wake_member(
            State(Arc::clone(&state)),
            Path((t.id.clone(), m2_pending.clone())),
            Query(WakeQuery { force: false }),
        )
        .await
        .err()
        .expect("未带 force 时应拒绝唤醒");
        assert_eq!(denied.status(), StatusCode::CONFLICT);
        let denied_bytes = axum::body::to_bytes(denied.into_body(), 64 * 1024)
            .await
            .unwrap();
        let denied_json: Value = serde_json::from_slice(&denied_bytes).unwrap();
        assert_eq!(denied_json["code"], "waiting_resources");

        // 選「仍然启动」（force = true）：放行啟動、時間線記「已强制唤醒」、擱置任務送入佇列並清 wait_reason。
        let Json(forced) = wake_member(
            State(Arc::clone(&state)),
            Path((t.id.clone(), m2_pending.clone())),
            Query(WakeQuery { force: true }),
        )
        .await
        .unwrap();
        let m2_real = forced["sessionId"].as_str().unwrap().to_string();
        assert!(!is_pending_session(&m2_real));
        assert!(running_runtime(&state.sessions, &m2_real).is_some());

        let forced_events = load_events(&state.store, &t.id, 0)
            .unwrap()
            .into_iter()
            .filter(|e| e.payload["admissionAction"] == "forced")
            .collect::<Vec<_>>();
        assert_eq!(forced_events.len(), 1);
        assert!(forced_events[0].payload["text"]
            .as_str()
            .unwrap()
            .contains("已强制唤醒"));

        // 原本兩個擱置任務皆已送入佇列並清除 wait_reason。
        assert!(parked_pending_tasks(&state.store, &t.id, &m2_real)
            .unwrap()
            .is_empty());
        let all_tasks = load_tasks(&state.store, &t.id).unwrap();
        let after_views = with_wait_reasons(
            &state.store,
            &t.id,
            all_tasks.iter().map(|t| json!({"id": t.id})).collect(),
        )
        .unwrap();
        assert!(after_views.iter().all(|v| v["waitReason"].is_null()));

        // 清理會話與暫存通知。
        for sid in [&lead_sid, &m1_sid, &m2_real] {
            let _ = state.sessions.terminate(sid);
        }
        notice::clear_notice_memory(&t.id);
    }

    #[tokio::test]
    async fn wake_admission_resumes_waiting_member_after_slot_frees() {
        let dir = tempdir().unwrap();
        let project = dir.path().join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("wake-admit-recover");
        t.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        member_limits::save(
            &state.store,
            &member_limits::MemberLimits {
                wake_min_available: member_limits::Limit::Off,
                max_awake_members: Some(1),
                ..member_limits::MemberLimits::default()
            },
        )
        .unwrap();

        let mut m1 = sample_member(
            &t.id,
            &format!("{PENDING_PREFIX}m1"),
            "后端A",
            "member",
            false,
            1,
        );
        m1.agent = "shell".into();
        let m2_pending = format!("{PENDING_PREFIX}m2");
        let mut m2 = sample_member(&t.id, &m2_pending, "后端B", "member", false, 2);
        m2.agent = "shell".into();
        insert_member(&state.store, &m1).unwrap();
        insert_member(&state.store, &m2).unwrap();

        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut m1).unwrap();

        // 派任務給 m2 → 進入等待。
        let resp = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(AssignTaskRequest {
                task: None,
                now: false,
                assignee_session_id: m2_pending.clone(),
                title: "等待恢复任务".into(),
                prompt: Some("说明".into()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                stage: None,
                stage_name: None,
                step: None,
                review_of: None,
                next: None,
                after: Vec::new(),
            }),
        )
        .await
        .unwrap()
        .into_response();
        assert_eq!(resp.status(), StatusCode::CREATED);

        // 尚未空出名額時輪詢不會放行 m2。
        let (_, returns_before) = poll_teams_with_returns(&state.sessions, &state.store, now());
        assert!(!returns_before.contains(&(t.id.clone(), m2_pending.clone())));

        // 結束 m1 空出名額並等到會話真的離開 running 狀態 → 輪詢回傳 m2，接著 resume_parked_tasks 放行啟動並記時間線。
        state.sessions.terminate(&m1_sid).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while running_runtime(&state.sessions, &m1_sid).is_some()
            && std::time::Instant::now() < deadline
        {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(running_runtime(&state.sessions, &m1_sid).is_none());
        let (_, returns_after) = poll_teams_with_returns(&state.sessions, &state.store, now());
        assert!(
            returns_after.contains(&(t.id.clone(), m2_pending.clone())),
            "{returns_after:?}"
        );

        let resumed =
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &m2_pending).unwrap();
        assert_eq!(resumed, 1);

        let m2_now = load_members(&state.store, &t.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "后端B")
            .unwrap();
        assert!(!is_pending_session(&m2_now.session_id));
        assert!(running_runtime(&state.sessions, &m2_now.session_id).is_some());

        let released_events = load_events(&state.store, &t.id, 0)
            .unwrap()
            .into_iter()
            .filter(|e| e.payload["admissionAction"] == "released")
            .collect::<Vec<_>>();
        assert_eq!(released_events.len(), 1);
        assert!(released_events[0].payload["text"]
            .as_str()
            .unwrap()
            .contains("资源已恢复，已放行并唤醒"));

        let tasks = load_tasks(&state.store, &t.id).unwrap();
        let views =
            with_wait_reasons(&state.store, &t.id, vec![json!({"id": tasks[0].id})]).unwrap();
        assert!(views[0]["waitReason"].is_null());

        let _ = state.sessions.terminate(&m2_now.session_id);
        notice::clear_notice_memory(&t.id);
    }

    #[tokio::test]
    async fn reassign_and_retry_waiting_for_resources_preserve_full_prompt_and_note() {
        let dir = tempdir().unwrap();
        let project = dir.path().join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("wake-admit-preserve-text");
        t.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        member_limits::save(
            &state.store,
            &member_limits::MemberLimits {
                wake_min_available: member_limits::Limit::Off,
                max_awake_members: Some(1),
                ..member_limits::MemberLimits::default()
            },
        )
        .unwrap();

        let mut m1 = sample_member(
            &t.id,
            &format!("{PENDING_PREFIX}m1"),
            "后端A",
            "member",
            false,
            1,
        );
        m1.agent = "shell".into();
        let m2_pending = format!("{PENDING_PREFIX}m2");
        let mut m2 = sample_member(&t.id, &m2_pending, "后端B", "member", false, 2);
        m2.agent = "shell".into();
        insert_member(&state.store, &m1).unwrap();
        insert_member(&state.store, &m2).unwrap();

        // 啟動 m1 並先分派一項任務給 m1（此時醒著人數達上限 1）。
        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut m1).unwrap();
        let assign_resp = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(AssignTaskRequest {
                task: None,
                now: false,
                assignee_session_id: m1_sid.clone(),
                title: "接口改造".into(),
                prompt: Some("实现核心逻辑".into()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                stage: None,
                stage_name: None,
                step: None,
                review_of: None,
                next: None,
                after: Vec::new(),
            }),
        )
        .await
        .unwrap()
        .into_response();
        assert_eq!(assign_resp.status(), StatusCode::CREATED);
        let task = load_tasks(&state.store, &t.id).unwrap().pop().unwrap();

        // 1. 轉派給未啟動的 m2 並附補充說明：進入等待資源，不啟動 m2。
        let Json(reassigned) = reassign_task(
            State(Arc::clone(&state)),
            Path((t.id.clone(), task.id.clone())),
            Json(ReassignTaskRequest {
                assignee_session_id: m2_pending.clone(),
                note: Some("请沿用 team/x 分支".into()),
            }),
        )
        .await
        .unwrap();
        assert_eq!(reassigned.status, "pending");
        assert_eq!(
            reassigned.assignee_session_id.as_deref(),
            Some(m2_pending.as_str())
        );

        let wait_ended = |sid: &str| {
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            while running_runtime(&state.sessions, sid).is_some()
                && std::time::Instant::now() < deadline
            {
                std::thread::sleep(Duration::from_millis(10));
            }
            assert!(running_runtime(&state.sessions, sid).is_none(), "{sid}");
        };

        // 結束 m1 空出名額 → 恢復派送給 m2，檢查佇列正文保留「转派任务」與補充說明。
        state.sessions.terminate(&m1_sid).unwrap();
        wait_ended(&m1_sid);
        let resumed =
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &m2_pending).unwrap();
        assert_eq!(resumed, 1);

        let m2_sid = load_members(&state.store, &t.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "后端B")
            .unwrap()
            .session_id;
        let m2_rt = running_runtime(&state.sessions, &m2_sid).unwrap();
        let queued_reassign = m2_rt
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .map(|i| i.text.clone())
            .collect::<Vec<_>>()
            .join("\n");
        assert!(
            queued_reassign.contains("[转派任务 T01] 请接手并完成「接口改造」"),
            "{queued_reassign}"
        );
        assert!(
            queued_reassign.contains("补充说明：请沿用 team/x 分支"),
            "{queued_reassign}"
        );
        // 清空佇列並標為 blocked，準備測試重試遇等待資源。
        {
            let items: Vec<String> = m2_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|i| i.id.clone())
                .collect();
            for qid in items {
                m2_rt.queue.lock().unwrap().remove(&qid).unwrap();
            }
        }
        report_task_status(&state.store, &task.id, "blocked").unwrap();
        state.sessions.terminate(&m2_sid).unwrap();
        wait_ended(&m2_sid);

        // 2. 重新啟動 m1 佔滿名額，對已結束的 m2 執行重試 → 進入等待資源。
        let mut m1_reloaded = load_members(&state.store, &t.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "后端A")
            .unwrap();
        let (m1_sid2, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut m1_reloaded).unwrap();
        let Json(retried) = retry_task(
            State(Arc::clone(&state)),
            Path((t.id.clone(), task.id.clone())),
        )
        .await
        .unwrap();
        assert_eq!(retried.status, "pending");

        // 結束 m1 空出名額 → 恢復派送給 m2，檢查佇列正文保留「重试任务」格式。
        state.sessions.terminate(&m1_sid2).unwrap();
        wait_ended(&m1_sid2);
        let resumed_retry =
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &m2_sid).unwrap();
        assert_eq!(resumed_retry, 1);

        let m2_sid2 = load_members(&state.store, &t.id)
            .unwrap()
            .into_iter()
            .find(|m| m.display_name == "后端B")
            .unwrap()
            .session_id;
        let m2_rt2 = running_runtime(&state.sessions, &m2_sid2).unwrap();
        let queued_retry = m2_rt2
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .map(|i| i.text.clone())
            .collect::<Vec<_>>()
            .join("\n");
        assert!(
            queued_retry.contains("[重试任务 T01] 请重新推进「接口改造」"),
            "{queued_retry}"
        );
        assert!(
            !queued_retry.contains("请沿用 team/x 分支"),
            "重试不应混入旧转派的补充说明：{queued_retry}"
        );

        let _ = state.sessions.terminate(&m2_sid2);
        notice::clear_notice_memory(&t.id);
    }

    #[tokio::test]
    async fn wake_delayed_is_non_urgent_and_skipped_for_leader_ipc_assign() {
        let dir = tempdir().unwrap();
        let project = dir.path().join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("wake-admit-notice-policy");
        t.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        // 模擬可用記憶體不足（僅 500 MiB，低於預設 auto 門檻）。
        admission::set_test_resources(
            &state.store,
            admission::TestSnapshot {
                memory: Some((6 * 1024 * 1024 * 1024, 500 * 1024 * 1024)),
                slice_headroom: None,
            },
        );

        let mut lead = sample_member(
            &t.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let m1_pending = format!("{PENDING_PREFIX}m1");
        let mut m1 = sample_member(&t.id, &m1_pending, "后端A", "member", false, 1);
        m1.agent = "shell".into();
        let m2_pending = format!("{PENDING_PREFIX}m2");
        let mut m2 = sample_member(&t.id, &m2_pending, "后端B", "member", false, 2);
        m2.agent = "shell".into();
        for m in [&lead, &m1, &m2] {
            insert_member(&state.store, m).unwrap();
        }

        // 1. 統籌自己執行 team assign（ipc_assign）：統籌不受限啟動，但派給 m1 遇低記憶體暫緩。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut lead).unwrap();
        let ipc_reply = ipc_assign(
            &state,
            &t,
            &lead,
            &json!({"to": "后端A", "title": "低内存派工"}),
        )
        .unwrap();
        assert_eq!(ipc_reply["delivery"], "waiting_resources");
        assert!(
            notice::pending_notices(&t.id).is_empty(),
            "统筹自己派工已从命令回复获知暂缓，不应额外排 WakeDelayed 通知"
        );

        // 2. 讓統籌進入休眠，使用者從頁面派工給 m2：排 1 則非緊急 WakeDelayed，且不應喚醒休眠中的統籌。
        state.sessions.terminate(&lead_sid).unwrap();
        set_member_sleeping(&state.store, &t.id, &lead_sid, Some(now())).unwrap();

        let page_resp = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(AssignTaskRequest {
                task: None,
                now: false,
                assignee_session_id: m2_pending.clone(),
                title: "页面低内存派工".into(),
                prompt: None,
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                stage: None,
                stage_name: None,
                step: None,
                review_of: None,
                next: None,
                after: Vec::new(),
            }),
        )
        .await
        .unwrap()
        .into_response();
        assert_eq!(page_resp.status(), StatusCode::CREATED);
        let pending = notice::pending_notices(&t.id);
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].kind, NoticeKind::WakeDelayed);

        // 超過 settle 與 max_wait 後，對休眠統籌仍不回 NoticeStep::Wake。
        notice::age_notices(&t.id, notice::NOTICE_MAX_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &t, now()),
            NoticeStep::Done,
            "WakeDelayed 为非紧急通知，不应在内存不足时单独唤醒休眠统筹"
        );

        admission::clear_test_resources(&state.store);
        notice::clear_notice_memory(&t.id);
    }

    #[tokio::test]
    async fn wake_member_maps_non_admission_errors_via_api_error() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let t = team("wake-err-mapping");
        insert_team(&state.store, &t).unwrap();

        // 1. 業務錯誤（成員不在團隊中）→ 400。
        let missing = wake_member(
            State(Arc::clone(&state)),
            Path((t.id.clone(), "no-such-member".into())),
            Query(WakeQuery { force: false }),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(missing.status(), StatusCode::BAD_REQUEST);

        // 2. 資料庫錯誤 → 500（沿用 api_error，而非降成 400）。
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute("DROP TABLE teams", [])
            .unwrap();
        let db_err = wake_member(
            State(Arc::clone(&state)),
            Path((t.id.clone(), "any".into())),
            Query(WakeQuery { force: false }),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(db_err.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let body = axum::body::to_bytes(db_err.into_body(), 64 * 1024)
            .await
            .unwrap();
        let payload: Value = serde_json::from_slice(&body).unwrap();
        assert!(
            payload["error"]
                .as_str()
                .unwrap()
                .starts_with("团队数据读写失败："),
            "{payload}"
        );
    }

    #[tokio::test]
    async fn missing_cli_fails_before_admission_and_launch_failure_sets_backoff_reason() {
        let dir = tempdir().unwrap();
        let project = dir.path().join("proj");
        std::fs::create_dir_all(&project).unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("cli-missing-admit");
        t.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        // 模擬本機記憶體低於門檻（500 MiB < 1 GiB）。
        const MIB: u64 = 1024 * 1024;
        const GIB: u64 = 1024 * MIB;
        admission::set_test_resources(
            &state.store,
            admission::TestSnapshot {
                memory: Some((6 * GIB, 500 * MIB)),
                slice_headroom: None,
            },
        );
        member_limits::save(
            &state.store,
            &member_limits::MemberLimits {
                wake_min_available: member_limits::Limit::Bytes(GIB),
                ..member_limits::MemberLimits::default()
            },
        )
        .unwrap();

        let lead = sample_member(&t.id, "pending:lead-missing", "统筹", "leader", false, 0);
        let mut bad_member =
            sample_member(&t.id, "pending:bad-cli", "异常成员", "member", false, 1);
        bad_member.agent = "nonexistent-cli-agent".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &bad_member).unwrap();

        // 1. CLI 不存在時，即使本機記憶體不足也應在 admit 之前直接報錯，不進入等待資源佇列。
        let err = ensure_member_running(&state.sessions, &state.store, &t, &mut bad_member)
            .unwrap_err()
            .to_string();
        assert!(err.contains("不存在"), "{err}");
        assert!(waiting_resource_members(&state.store).is_empty());

        // 2. 模擬任務已因等待資源被擱置，之後資源恢復放行但啟動失敗：
        //    wait_reason 應改為「启动失败：…（将于 1 分钟后重试）」，並記錄時間線與通知。
        {
            let now_ms = now();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks
                 (id, team_id, code, title, prompt, assignee_session_id, status, wait_reason, created_at, updated_at)
                 VALUES ('task-bad-cli', ?1, 'T01', '测试任务', '执行', ?2, 'pending', '等待资源：本机可用内存 0.5 GB，低于 1.0 GB', ?3, ?3)",
                params![t.id, bad_member.session_id, now_ms as i64],
            )
            .unwrap();
        }
        admission::clear_test_resources(&state.store);
        assert!(
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &bad_member.session_id)
                .is_err()
        );

        let reason: Option<String> = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT wait_reason FROM team_tasks WHERE id = 'task-bad-cli'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let reason = reason.as_deref().unwrap_or("");
        assert!(
            reason.starts_with(admission::LAUNCH_FAILED_PREFIX),
            "应改为启动失败原因而非等待资源：{reason}"
        );
        assert!(reason.contains("1 分钟后重试"), "{reason}");
        let events = load_events(&state.store, &t.id, 0).unwrap();
        assert!(
            events
                .iter()
                .any(|e| e.payload["admissionAction"] == "launch_failed"),
            "首次启动失败应记录时间线事件"
        );
        notice::clear_notice_memory(&t.id);
    }

    #[tokio::test]
    async fn worktree_branch_is_backfilled_when_parked_new_member_resumes() {
        let dir = tempdir().unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&repo).unwrap();
        let run_git = |args: &[&str]| {
            let out = std::process::Command::new("git")
                .arg("-C")
                .arg(&repo)
                .args(args)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@t")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@t")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        };
        run_git(&["init", "-q", "-b", "main"]);
        run_git(&["commit", "-q", "--allow-empty", "-m", "init"]);

        let state = AppState::for_test(dir.path());
        let mut t = team("wt-backfill-team");
        t.auto_worktree = true;
        t.project_id = state
            .store
            .add_project("分支回填仓", repo.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &t).unwrap();

        let mut lead = sample_member(&t.id, "pending:lead-wt", "统筹", "leader", false, 0);
        lead.agent = "shell".into();
        let mut holder = sample_member(&t.id, "pending:wt-holder", "占位", "member", false, 1);
        holder.agent = "shell".into();
        let m1_pending = "pending:wt-dev".to_string();
        let mut dev = sample_member(&t.id, &m1_pending, "后端", "member", true, 2);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &holder).unwrap();
        insert_member(&state.store, &dev).unwrap();
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut lead).unwrap();
        let (holder_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &t, &mut holder).unwrap();

        // 限制同時喚醒人數為 1（不含記憶體遲滯），讓首次派工進入等待資源（此時尚未建立 worktree，任務 worktree_branch 為 None）。
        member_limits::save(
            &state.store,
            &member_limits::MemberLimits {
                wake_min_available: member_limits::Limit::Off,
                max_awake_members: Some(1),
                ..member_limits::MemberLimits::default()
            },
        )
        .unwrap();

        let resp = assign_task(
            State(Arc::clone(&state)),
            Path(t.id.clone()),
            Json(AssignTaskRequest {
                task: None,
                now: false,
                assignee_session_id: m1_pending.clone(),
                title: "需建工作树的任务".into(),
                prompt: Some("实现功能".into()),
                requirement_id: None,
                batch_id: None,
                rework_of: None,
                stage: None,
                stage_name: None,
                step: None,
                review_of: None,
                next: None,
                after: Vec::new(),
            }),
        )
        .await
        .unwrap()
        .into_response();
        assert_eq!(resp.status(), StatusCode::CREATED);
        let parked = load_tasks(&state.store, &t.id).unwrap();
        assert_eq!(parked.len(), 1);
        let parked_wait: Option<String> = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT wait_reason FROM team_tasks WHERE id = ?1",
                params![parked[0].id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(parked_wait.is_some());
        assert_eq!(parked[0].worktree_branch, None);

        // 結束佔位成員釋放名額後放行並派送，確認任務的 worktree_branch 已補齊實際建立的分支名。
        state.sessions.terminate(&holder_sid).unwrap();
        let resumed =
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &m1_pending).unwrap();
        assert_eq!(resumed, 1);

        let after = load_tasks(&state.store, &t.id).unwrap();
        let real_sid = after[0].assignee_session_id.as_deref().unwrap();
        let expected_branch = state
            .store
            .session(real_sid)
            .unwrap()
            .worktree
            .expect("新成员应已建立工作树")
            .branch;
        assert_eq!(
            after[0].worktree_branch.as_deref(),
            Some(expected_branch.as_str()),
            "等待后启动的新成员任务应补齐 worktree_branch"
        );
        let after_wait: Option<String> = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT wait_reason FROM team_tasks WHERE id = ?1",
                params![after[0].id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(after_wait.is_none());

        let _ = state.sessions.terminate(&lead_sid);
        let _ = state.sessions.terminate(real_sid);
        notice::clear_notice_memory(&t.id);
    }

    /// 放行之後才失敗（所屬專案不存在，發生在 admit 之後）：
    /// 照實際輪詢順序 `poll_waiting` → `resume_parked_tasks`（內含 `admit`/`check`）→ 失敗，
    /// 驗證退避從 1 分鐘升至 2 分鐘與 4 分鐘，且同一原因只在首次記時間線與通知統籌；
    /// 同時驗證退避中手動喚醒不會誤回「等待资源：…前方还有 0 名成员」。
    #[tokio::test]
    async fn post_admit_launch_failure_grows_backoff_and_manual_wake_does_not_say_queued_zero() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let mut t = team("post-admit-backoff");
        t.project_id = "missing-project-id".into();
        insert_team(&state.store, &t).unwrap();

        let lead = sample_member(&t.id, "pending:pb-lead", "统筹", "leader", false, 0);
        let mut dev = sample_member(&t.id, "pending:pb-dev", "开发", "member", false, 1);
        dev.agent = "shell".into();
        insert_member(&state.store, &lead).unwrap();
        insert_member(&state.store, &dev).unwrap();
        {
            let now_ms = now();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks
                 (id, team_id, code, title, prompt, assignee_session_id, status, wait_reason, created_at, updated_at)
                 VALUES ('task-pb', ?1, 'T01', '测试任务', '执行', ?2, 'pending', '等待资源：已唤醒成员数已达上限（当前 1，上限 1）', ?3, ?3)",
                params![t.id, dev.session_id, now_ms as i64],
            )
            .unwrap();
        }
        let read_wait = || -> String {
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT wait_reason FROM team_tasks WHERE id = 'task-pb'",
                    [],
                    |row| row.get::<_, Option<String>>(0),
                )
                .unwrap()
                .unwrap_or_default()
        };
        let failed_events = || -> usize {
            load_events(&state.store, &t.id, 0)
                .unwrap()
                .iter()
                .filter(|e| e.payload["admissionAction"] == "launch_failed")
                .count()
        };
        let poll = || {
            let waiting = waiting_resource_members(&state.store);
            admission::poll_waiting(
                &state.sessions,
                &state.store,
                &waiting,
                |_, sid| running_runtime(&state.sessions, sid).is_some(),
                now(),
            )
        };

        // 第 1 次放行 → admit 通過 → 找不到專案失敗 → 退避 1 分鐘、時間線 1 筆。
        assert!(matches!(poll(), admission::PollAction::Launch { .. }));
        assert!(
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &dev.session_id).is_err()
        );
        let r1 = read_wait();
        assert!(r1.starts_with(admission::LAUNCH_FAILED_PREFIX), "{r1}");
        assert!(r1.contains("1 分钟后重试"), "{r1}");
        assert_eq!(failed_events(), 1);

        // 退避期內輪詢回空 Waiting，不重試也不改寫原因。
        assert_eq!(poll(), admission::PollAction::Waiting(Vec::new()));

        // 退避期內手動喚醒（未強制）：直接回報真實啟動錯誤，絕不誤回 409「等待资源：…前方还有 0 名成员」。
        let manual_err = wake_member(
            State(Arc::clone(&state)),
            Path((t.id.clone(), dev.session_id.clone())),
            Query(WakeQuery { force: false }),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(manual_err.status(), StatusCode::BAD_REQUEST);
        let body = axum::body::to_bytes(manual_err.into_body(), 64 * 1024)
            .await
            .unwrap();
        let body_text = String::from_utf8_lossy(&body);
        assert!(
            !body_text.contains("等待资源") && !body_text.contains("前方还有 0 名成员"),
            "{body_text}"
        );

        // 退避到期後第 2 次放行 → 經 admit(check) 再失敗 → 退避升至 2 分鐘，時間線仍僅 1 筆。
        admission::expire_backoff_for_test(&state.store, &t.id, &dev.session_id);
        assert!(matches!(poll(), admission::PollAction::Launch { .. }));
        assert!(
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &dev.session_id).is_err()
        );
        let r2 = read_wait();
        assert!(r2.contains("2 分钟后重试"), "{r2}");
        assert_eq!(failed_events(), 1, "同一原因第二次失败不应再记时间线");

        // 第 3 次升至 4 分鐘，時間線仍僅 1 筆。
        admission::expire_backoff_for_test(&state.store, &t.id, &dev.session_id);
        assert!(matches!(poll(), admission::PollAction::Launch { .. }));
        assert!(
            resume_parked_tasks(&state.sessions, &state.store, &t.id, &dev.session_id).is_err()
        );
        let r3 = read_wait();
        assert!(r3.contains("4 分钟后重试"), "{r3}");
        assert_eq!(failed_events(), 1);

        notice::clear_notice_memory(&t.id);
    }

    #[test]
    fn briefed_parts_with_origin_preserves_preface_boundary_and_split_continued_kinds() {
        use crate::message_origin::{OriginSource, PrefaceKind, QueuedOrigin, TapCodeKind};

        // 1. 放得下一則：單則保留前言種類、前言原文、正文原文與結構化分段。
        let short = Briefing {
            text: "【团队说明】说明\n\n【团队规则】提交前测试\n\n以下是用户的消息：".into(),
            kinds: vec![PrefaceKind::Briefing, PrefaceKind::Rules],
            sections: vec![
                crate::message_origin::StoredSection {
                    kind: TapCodeKind::Briefing,
                    text: "【团队说明】说明".into(),
                },
                crate::message_origin::StoredSection {
                    kind: TapCodeKind::Rules,
                    text: "【团队规则】提交前测试".into(),
                },
            ],
        };
        let (parts, origins) =
            briefed_parts_with_origin(Some(&short), "请修登录", QueuedOrigin::user());
        assert_eq!(parts.len(), 1);
        assert_eq!(origins.len(), 1);
        assert_eq!(origins[0].source, OriginSource::User);
        assert!(origins[0].kind.is_none());
        let preface = origins[0].preface.as_ref().unwrap();
        assert_eq!(
            preface.kinds,
            vec![PrefaceKind::Briefing, PrefaceKind::Rules]
        );
        assert_eq!(preface.preface, short.text);
        assert_eq!(preface.body, "请修登录");
        let resolved = crate::message_origin::align_sections_utf16(
            origins[0].source,
            origins[0].sections.as_ref().unwrap(),
            &parts[0],
        )
        .unwrap();
        assert_eq!(resolved.len(), 2);
        assert_eq!(resolved[0].kind, TapCodeKind::Briefing);
        assert_eq!(resolved[1].kind, TapCodeKind::Rules);

        // 2. 超過 8000 字拆成多則：第 0 段為主前言種類、中間段為 continued、末段為正文且無 preface；
        //    每一段的分段中繼資料均可對齊其對應文字。
        let long = Briefing::single(
            format!(
                "【角色说明已更新】\n{}\n\n以下是本次的消息：",
                "明".repeat(crate::queue::TEXT_LIMIT + 500)
            ),
            PrefaceKind::RoleUpdate,
        );
        let (parts, origins) = briefed_parts_with_origin(
            Some(&long),
            "[团队任务 T99] 检查",
            QueuedOrigin::dispatch("assign"),
        );
        assert!(parts.len() >= 3);
        assert_eq!(parts.len(), origins.len());
        assert_eq!(origins[0].source, OriginSource::Tapcode);
        assert_eq!(origins[0].kind, Some(TapCodeKind::RoleUpdate));
        assert!(origins[0].preface.is_none());
        for (idx, mid) in origins[1..origins.len() - 1].iter().enumerate() {
            assert_eq!(mid.source, OriginSource::Tapcode);
            assert_eq!(mid.kind, Some(TapCodeKind::Continued));
            assert!(mid.preface.is_none());
            let aligned = crate::message_origin::align_sections_utf16(
                mid.source,
                mid.sections.as_ref().unwrap(),
                &parts[idx + 1],
            )
            .unwrap();
            assert_eq!(aligned[0].kind, TapCodeKind::Continued);
        }
        let last = origins.last().unwrap();
        assert_eq!(last.source, OriginSource::Tapcode);
        assert_eq!(last.kind, Some(TapCodeKind::Dispatch));
        assert_eq!(last.dispatch_kind.as_deref(), Some("assign"));
        assert!(last.preface.is_none());
        let last_aligned = crate::message_origin::align_sections_utf16(
            last.source,
            last.sections.as_ref().unwrap(),
            parts.last().unwrap(),
        )
        .unwrap();
        assert_eq!(last_aligned.len(), 1);
        assert_eq!(last_aligned[0].kind, TapCodeKind::Dispatch);
    }

    #[test]
    fn all_auto_sent_headers_are_plain_and_multi_section_briefing_aligns_cleanly() {
        use crate::message_origin::{align_sections_utf16, QueuedOrigin, TapCodeKind};

        // 全部集中標頭常量均不含產品名。
        for head in headers::ALL_PLAIN
            .iter()
            .copied()
            .chain([headers::HANDOFF_PREFIX, headers::AUTO_SENT_NOTE])
        {
            assert!(!head.contains("Tap-Code"), "自动标头不应包含产品名：{head}");
        }

        // 真實組裝：統籌首次說明 + 規則 + 角色說明 + 使用者訊息，確認無 Tap-Code 且三段精準對齊。
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let t = team("plain-heads-check");
        insert_team(&state.store, &t).unwrap();
        let mut leader = sample_member(&t.id, "s-lead", "统筹", "leader", false, 0);
        leader.role_prompt = Some("负责整体规划与验收".into());
        let dev = sample_member(&t.id, "s-dev", "后端", "member", false, 1);
        insert_member(&state.store, &leader).unwrap();
        insert_member(&state.store, &dev).unwrap();
        {
            let conn = state.store.0.lock().unwrap();
            rules::write_initial(
                &conn,
                &t.id,
                &rules::parse(json!({"git": {"noPush": true}})).unwrap(),
            )
            .unwrap();
        }
        let briefing = briefing_for_meta(
            &state.sessions,
            &state.store,
            &t,
            &[leader.clone(), dev.clone()],
            &leader,
        )
        .unwrap();
        assert!(!briefing.text.contains("【Tap-Code"), "{}", briefing.text);
        assert!(!briefing.text.contains("由 Tap-Code 自动发送"));

        let (parts, origins) =
            briefed_parts_with_origin(Some(&briefing), "请先拆分需求", QueuedOrigin::user());
        assert_eq!(parts.len(), 1);
        let secs = align_sections_utf16(
            origins[0].source,
            origins[0].sections.as_ref().unwrap(),
            &parts[0],
        )
        .unwrap();
        assert_eq!(
            secs.iter().map(|s| s.kind).collect::<Vec<_>>(),
            vec![TapCodeKind::Briefing, TapCodeKind::Rules, TapCodeKind::Role]
        );
        let utf16: Vec<u16> = parts[0].encode_utf16().collect();
        let slice = |s: &crate::message_origin::MessageSection| {
            String::from_utf16(&utf16[s.start..s.end]).unwrap()
        };
        assert!(slice(&secs[0]).starts_with(headers::BRIEFING));
        assert!(slice(&secs[1]).starts_with(headers::RULES));
        assert!(slice(&secs[2]).starts_with(headers::ROLE));
        assert!(!slice(&secs[2]).contains(notice::USER_LINE));

        // 拆段場景：briefing 跨越第一段與續段，隨後在續段內接上完整 role 段落。
        let big_brief = format!(
            "{}说明内容\n{}",
            headers::BRIEFING,
            "甲".repeat(crate::queue::TEXT_LIMIT - 20)
        );
        let role_sec = format!("{}\n负责最终审查", headers::ROLE);
        let combined = format!("{big_brief}\n\n{role_sec}\n\n{}", notice::USER_LINE);
        let multi_long = Briefing {
            text: combined,
            kinds: vec![
                crate::message_origin::PrefaceKind::Briefing,
                crate::message_origin::PrefaceKind::Role,
            ],
            sections: vec![
                crate::message_origin::StoredSection {
                    kind: TapCodeKind::Briefing,
                    text: big_brief,
                },
                crate::message_origin::StoredSection {
                    kind: TapCodeKind::Role,
                    text: role_sec.clone(),
                },
            ],
        };
        let (sparts, sorigins) = briefed_parts_with_origin(
            Some(&multi_long),
            "[团队任务 T77] 验收",
            QueuedOrigin::dispatch("assign"),
        );
        assert_eq!(sparts.len(), 3);
        let s0 = align_sections_utf16(
            sorigins[0].source,
            sorigins[0].sections.as_ref().unwrap(),
            &sparts[0],
        )
        .unwrap();
        assert_eq!(
            s0.iter().map(|s| s.kind).collect::<Vec<_>>(),
            vec![TapCodeKind::Briefing]
        );
        let s1 = align_sections_utf16(
            sorigins[1].source,
            sorigins[1].sections.as_ref().unwrap(),
            &sparts[1],
        )
        .unwrap();
        assert_eq!(
            s1.iter().map(|s| s.kind).collect::<Vec<_>>(),
            vec![TapCodeKind::Continued, TapCodeKind::Role]
        );
        let s1_utf16: Vec<u16> = sparts[1].encode_utf16().collect();
        assert_eq!(
            String::from_utf16(&s1_utf16[s1[1].start..s1[1].end]).unwrap(),
            role_sec
        );
    }

    #[test]
    fn split_body_chunks_and_briefed_parts_preserve_long_report_verbatim() {
        use crate::message_origin::{OriginSource, QueuedOrigin, TapCodeKind};

        let mut body = String::from("[团队任务 T10] 返工\n\n审查报告原文（/tmp/r.md）\n\n");
        for i in 0..400 {
            body.push_str(&format!("第 {i:03} 行：需要修复的详细审查说明内容。\n"));
        }
        assert!(body.chars().count() > crate::queue::TEXT_LIMIT);

        let (parts, origins) =
            briefed_parts_with_origin(None, &body, QueuedOrigin::dispatch("assign"));
        assert!(parts.len() >= 2);
        assert_eq!(parts.len(), origins.len());
        let cont_prefix = format!("{CONTINUED_HEAD}\n");
        let mut rebuilt = String::new();
        for (idx, part) in parts.iter().enumerate() {
            assert!(part.chars().count() <= crate::queue::TEXT_LIMIT);
            assert_eq!(origins[idx].source, OriginSource::Tapcode);
            assert_eq!(origins[idx].kind, Some(TapCodeKind::Dispatch));
            if idx == 0 {
                rebuilt.push_str(part);
            } else {
                let stripped = part
                    .strip_prefix(&cont_prefix)
                    .expect("续段应以 CONTINUED_HEAD + 换行开头");
                rebuilt.push_str(stripped);
            }
        }
        assert_eq!(rebuilt, body);
    }

    #[test]
    fn unassociated_ipc_report_notifies_leader_dedups_and_handles_sleeping_or_missing_leader() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut record = tests::team("team-unassociated-report");
        record.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &record).unwrap();
        let mut lead = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut ops = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}ops"),
            "运维发布与审计成员",
            "member",
            false,
            1,
        );
        ops.agent = "shell".into();
        let mut dev = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}dev"),
            "后端",
            "member",
            false,
            2,
        );
        dev.agent = "shell".into();
        for m in [&lead, &ops, &dev] {
            insert_member(&state.store, m).unwrap();
        }
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut lead).unwrap();
        let (ops_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut ops).unwrap();
        let (dev_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut dev).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        let ops_rt = running_runtime(&state.sessions, &ops_sid).unwrap();
        let dev_rt = running_runtime(&state.sessions, &dev_sid).unwrap();
        lead_rt.wait_shell_ready();
        ops_rt.wait_shell_ready();
        dev_rt.wait_shell_ready();
        *lead_rt.cli.lock().unwrap() = Some((CliState::Idle, 0));

        let drain_leader_notices = || -> Vec<(String, Value)> {
            let items: Vec<_> = lead_rt
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .filter(|i| i.team_notice.is_some())
                .cloned()
                .collect();
            let mut out = Vec::new();
            for item in items {
                let delivery = item.team_notice.as_ref().unwrap().clone();
                out.push((item.text.clone(), delivery.payload.clone()));
                notice_delivered(&state.store, &lead_sid, &item.id, now(), &delivery).unwrap();
                lead_rt
                    .queue
                    .lock()
                    .unwrap()
                    .finish(&item.id, None)
                    .unwrap();
            }
            out
        };

        // 1. 成員不帶 `--task` 執行 `team report`：寫入 `member_update`（taskCode 為空）並通知統籌。
        let first_text = "windows-check 失败定位：install.ps1 使用 Write-Output 混入退出码。";
        let reply = ipc_report(&state, &record, &ops, &json!({ "summary": first_text })).unwrap();
        assert!(reply["taskCode"].is_null());
        let events = load_events(&state.store, &record.id, 0).unwrap();
        let report_event = events
            .iter()
            .rev()
            .find(|e| {
                e.kind == "member_update" && e.session_id.as_deref() == Some(ops_sid.as_str())
            })
            .expect("应写入 member_update 事件");
        assert!(report_event.payload["taskCode"].is_null());

        notice::age_notices(&record.id, notice::NOTICE_SETTLE_MS + 100);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &record, now()),
            NoticeStep::Done
        );
        let sent = drain_leader_notices();
        assert_eq!(sent.len(), 1, "{sent:?}");
        assert!(sent[0].0.contains("【团队通知】"), "{}", sent[0].0);
        assert!(
            sent[0]
                .0
                .contains("「运维发布与审计成员」提交未关联任务的汇报："),
            "{}",
            sent[0].0
        );
        assert!(sent[0].0.contains(first_text), "{}", sent[0].0);
        assert!(sent[0].0.contains("team status"), "{}", sent[0].0);
        assert_eq!(sent[0].1["entries"][0]["kind"], "member_report");
        assert!(sent[0].1["entries"][0]["taskCode"].is_null());

        // 2. 同一位成員連續送出相同內容（送達後再次送出，及待送出期間連送兩次）：不重複通知。
        ipc_report(&state, &record, &ops, &json!({ "summary": first_text })).unwrap();
        assert!(notice::pending_notices(&record.id).is_empty());

        let second_text = "补查结果：release-windows 仍在排队中。";
        ipc_report(&state, &record, &ops, &json!({ "summary": second_text })).unwrap();
        ipc_report(&state, &record, &ops, &json!({ "summary": second_text })).unwrap();
        assert_eq!(notice::pending_notices(&record.id).len(), 1);
        notice::age_notices(&record.id, notice::NOTICE_SETTLE_MS + 100);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &record, now()),
            NoticeStep::Done
        );
        let sent2 = drain_leader_notices();
        assert_eq!(sent2.len(), 1);
        assert!(sent2[0].0.contains(second_text), "{}", sent2[0].0);

        // 3. 統籌自己的不帶任務 `team report` 不送通知。
        ipc_report(
            &state,
            &record,
            &lead,
            &json!({ "summary": "统筹阶段记录：已确认定位" }),
        )
        .unwrap();
        assert!(notice::pending_notices(&record.id).is_empty());

        // 4. 成員一般對話回覆（無進行中任務的 record_turn）不送通知。
        {
            let locks = team_locks(&record.id);
            let _w = hold(&locks.write);
            assert!(record_turn(
                &state.store,
                &record,
                &ops,
                "已收到，稍后继续观察。",
                None,
                "rk-ops-chat",
                false,
            ));
        }
        assert!(notice::pending_notices(&record.id).is_empty());

        // 5. 帶 `--task` 的回報照舊：`--status running` 為進度不通知，`--status done` 走既有關聯任務通知。
        let assigned = ipc_assign(
            &state,
            &record,
            &lead,
            &json!({ "to": "后端", "title": "带任务回归" }),
        )
        .unwrap();
        let t_code = assigned["task"]["code"].as_str().unwrap().to_string();
        let qids: Vec<String> = dev_rt
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .map(|i| i.id.clone())
            .collect();
        for qid in qids {
            task_delivered(&state.store, &dev_sid, &qid).unwrap();
            dev_rt.queue.lock().unwrap().finish(&qid, None).unwrap();
        }
        ipc_report(
            &state,
            &record,
            &dev,
            &json!({ "task": t_code, "status": "running", "summary": "正在修改" }),
        )
        .unwrap();
        assert!(notice::pending_notices(&record.id).is_empty());

        ipc_report(
            &state,
            &record,
            &dev,
            &tests::test_member_done(Some(&t_code), "已完成带任务改动"),
        )
        .unwrap();
        notice::age_notices(&record.id, notice::DONE_TURN_WAIT_MS + 1_000);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &record, now()),
            NoticeStep::Done
        );
        let task_sent = drain_leader_notices();
        assert_eq!(task_sent.len(), 1);
        assert_eq!(task_sent[0].1["entries"][0]["kind"], "turn");
        assert!(
            task_sent[0]
                .0
                .contains(&format!("team report --task {t_code} --status done")),
            "{}",
            task_sent[0].0
        );
        notice::clear_notice_memory(&record.id);

        // 6. 統籌休眠時：成員不帶任務回報照既有規則觸發 NoticeStep::Wake。
        let mut sleeping_team = tests::team("team-sleeping-leader-report");
        sleeping_team.project_id = record.project_id.clone();
        insert_team(&state.store, &sleeping_team).unwrap();
        let mut sleeping_lead = tests::sample_member(
            &sleeping_team.id,
            "s-sleep-lead",
            "统筹",
            "leader",
            false,
            0,
        );
        sleeping_lead.sleeping_at = Some(now());
        let sleeping_ops = tests::sample_member(
            &sleeping_team.id,
            "s-sleep-ops",
            "运维发布与审计成员",
            "member",
            false,
            1,
        );
        insert_member(&state.store, &sleeping_lead).unwrap();
        insert_member(&state.store, &sleeping_ops).unwrap();
        ipc_report(
            &state,
            &sleeping_team,
            &sleeping_ops,
            &json!({ "summary": "统筹休眠期间的新汇报：主发布已恢复通过" }),
        )
        .unwrap();
        notice::age_notices(&sleeping_team.id, notice::NOTICE_SETTLE_MS + 100);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &sleeping_team, now()),
            NoticeStep::Wake
        );
        notice::clear_notice_memory(&sleeping_team.id);

        // 7. 統籌會話不存在時：成員不帶任務回報與 notice_step 都不出錯。
        let mut headless = tests::team("team-no-leader-report");
        headless.project_id = record.project_id.clone();
        insert_team(&state.store, &headless).unwrap();
        let solo = tests::sample_member(&headless.id, "s-solo", "独立成员", "member", false, 1);
        insert_member(&state.store, &solo).unwrap();
        ipc_report(
            &state,
            &headless,
            &solo,
            &json!({ "summary": "无统筹会话时的汇报" }),
        )
        .unwrap();
        notice::age_notices(&headless.id, notice::NOTICE_SETTLE_MS + 100);
        assert_eq!(
            notice_step(&state.sessions, &state.store, &headless, now()),
            NoticeStep::Done
        );
        notice::clear_notice_memory(&headless.id);
    }

    #[test]
    fn summary_pending_items_deduplicates_approvals_questions_blocked_watchdog_and_leader_unavailable(
    ) {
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
        let mut record = tests::team("team-pending-items");
        record.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &record).unwrap();

        let lead = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        let mut m1 = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}m1"),
            "前端",
            "member",
            false,
            1,
        );
        m1.agent = "shell".into();
        let mut m2 = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}m2"),
            "后端",
            "member",
            false,
            2,
        );
        m2.agent = "shell".into();
        for m in [&lead, &m1, &m2] {
            insert_member(&state.store, m).unwrap();
        }
        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut m1).unwrap();
        let (m2_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut m2).unwrap();
        let m1_rt = running_runtime(&state.sessions, &m1_sid).unwrap();
        let m2_rt = running_runtime(&state.sessions, &m2_sid).unwrap();
        m1_rt.wait_shell_ready();
        m2_rt.wait_shell_ready();

        let put_task_and_attempt = |task_id: &str, code: &str, sid: &str, status: &str| {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, created_at, updated_at, delivered_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1000, 1000, 1000)
                 ON CONFLICT(id) DO UPDATE SET status = excluded.status, assignee_session_id = excluded.assignee_session_id",
                params![task_id, record.id, code, sid, format!("任务{code}"), status],
            )
            .unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, confirmed_at, write_state)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'assign', 'd', 1000, 1000, 1000, 'written')",
                params![format!("att-{task_id}"), record.id, task_id, sid, format!("q-{task_id}")],
            )
            .unwrap();
        };

        let set_incident = |inc_id: &str,
                            task_id: &str,
                            sid: &str,
                            kind: watchdog::Kind,
                            approval_id: Option<&str>,
                            with_outbox: bool| {
            let att_id = format!("att-{task_id}");
            let data = serde_json::json!({
                "id": inc_id,
                "taskId": task_id,
                "attemptId": att_id,
                "sessionId": sid,
                "kind": kind,
                "since": 1500,
                "lastProgressAt": null,
                "evidenceLevel": "confirmed",
                "deliveryState": "none",
                "reason": "需要关注",
                "actions": [],
                "approvalId": approval_id,
                "replyKey": null,
            });
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, data, episode, resolved_at)
                 VALUES (?1, ?2, ?3, ?4, 'inc', 1500, ?5, 1, NULL)",
                params![inc_id, record.id, task_id, att_id, data.to_string()],
            )
            .unwrap();
            if with_outbox {
                conn.execute(
                    "INSERT OR REPLACE INTO team_watchdog_outbox (incident_id, team_id, created_at, phase)
                     VALUES (?1, ?2, 1500, 'pending')",
                    params![inc_id, record.id],
                )
                .unwrap();
            }
        };

        let clear_incidents = || {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "DELETE FROM team_watchdog_outbox WHERE team_id = ?1",
                [&record.id],
            )
            .unwrap();
            conn.execute(
                "DELETE FROM team_watchdog_incidents WHERE team_id = ?1",
                [&record.id],
            )
            .unwrap();
        };

        // 0. 驗證失敗與 AwaitingInstruction 均不計入 pendingItems。
        put_task_and_attempt("tk-1", "T01", &m1_sid, "running");
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
                 VALUES ('vf-1', ?1, '后端检查', 'tr', 'r1', 'failed', 2000, '{\"id\":\"vf-1\",\"name\":\"后端检查\",\"status\":\"failed\"}')",
                [&record.id],
            )
            .unwrap();
        }
        set_incident(
            "inc-await-inst",
            "tk-1",
            &m1_sid,
            watchdog::Kind::AwaitingInstruction,
            None,
            false,
        );
        let s0 = build_summary(&state, record.clone()).unwrap();
        assert_eq!(s0.stats.pending_items, 0);
        assert_eq!(serde_json::to_value(&s0.stats).unwrap()["pendingItems"], 0);
        clear_incidents();

        // 1. 批准＋看守（同一 approvalId，或無 approvalId 但為等待批准且同一任務／同一成員）：只算 1。
        let (ap, _rx_ap) = crate::approvals::pending_for_test(
            "approval",
            json!({"tool_name": "Bash", "tool_input": {"command": "ls"}}),
        );
        let ap_id = ap.id.clone();
        m1_rt.approvals.lock().unwrap().push(ap);
        set_incident(
            "inc-ap-id",
            "tk-1",
            &m1_sid,
            watchdog::Kind::AwaitingApproval,
            Some(&ap_id),
            false,
        );
        let s_ap = build_summary(&state, record.clone()).unwrap();
        assert_eq!(s_ap.stats.waiting_approvals, 1);
        assert_eq!(s_ap.stats.attention_tasks, 1);
        assert_eq!(s_ap.stats.pending_items, 1);

        clear_incidents();
        set_incident(
            "inc-ap-member",
            "tk-1",
            &m1_sid,
            watchdog::Kind::AwaitingApproval,
            None,
            false,
        );
        assert_eq!(
            build_summary(&state, record.clone())
                .unwrap()
                .stats
                .pending_items,
            1
        );
        m1_rt.approvals.lock().unwrap().clear();
        clear_incidents();

        // 2. 提問＋看守（AskUserQuestion ＋ AwaitingAnswer）：只算 1。
        let (q_pending, _rx_q) = crate::approvals::pending_for_test(
            "approval",
            json!({
                "tool_name": "AskUserQuestion",
                "tool_input": {
                    "questions": [{"question": "是否继续？", "options": [{"label": "是"}]}]
                }
            }),
        );
        m1_rt.approvals.lock().unwrap().push(q_pending);
        set_incident(
            "inc-ans",
            "tk-1",
            &m1_sid,
            watchdog::Kind::AwaitingAnswer,
            None,
            false,
        );
        let s_q = build_summary(&state, record.clone()).unwrap();
        assert_eq!(s_q.stats.waiting_approvals, 1);
        assert_eq!(s_q.stats.attention_tasks, 1);
        assert_eq!(s_q.stats.pending_items, 1);

        // 3. 兩件不同的事：m1 提問未答（＋看守）且 m2 任務受阻＋看守異常 → 合計為 2（不是 4）。
        put_task_and_attempt("tk-2", "T02", &m2_sid, "blocked");
        set_incident(
            "inc-blk-round",
            "tk-2",
            &m2_sid,
            watchdog::Kind::RoundLimit,
            None,
            false,
        );
        let s_two = build_summary(&state, record.clone()).unwrap();
        assert_eq!(s_two.stats.waiting_approvals, 1);
        assert_eq!(s_two.stats.blocked_tasks, 1);
        assert_eq!(s_two.stats.attention_tasks, 2);
        assert_eq!(s_two.stats.pending_items, 2);

        // 4. 受阻＋看守（含成員自行回報受阻又另有其他看守異常）：同一任務只算 1。
        m1_rt.approvals.lock().unwrap().clear();
        clear_incidents();
        set_incident(
            "inc-self-blocked",
            "tk-2",
            &m2_sid,
            watchdog::Kind::NoConclusion,
            None,
            false,
        );
        let s_blk = build_summary(&state, record.clone()).unwrap();
        assert_eq!(s_blk.stats.blocked_tasks, 1);
        assert_eq!(s_blk.stats.attention_tasks, 1);
        assert_eq!(s_blk.stats.pending_items, 1);

        // 5. 統籌無法接收通知（離線且有多筆待送看守通知）：統籌阻擋最多加 1。
        clear_incidents();
        put_task_and_attempt("tk-1", "T01", &m1_sid, "running");
        put_task_and_attempt("tk-2", "T02", &m2_sid, "running");
        set_incident(
            "inc-np-1",
            "tk-1",
            &m1_sid,
            watchdog::Kind::NoProgress,
            None,
            true,
        );
        set_incident(
            "inc-np-2",
            "tk-2",
            &m2_sid,
            watchdog::Kind::NoProgress,
            None,
            true,
        );
        let s_lead_off = build_summary(&state, record.clone()).unwrap();
        assert!(s_lead_off.watchdog.is_leader_unavailable());
        assert_eq!(s_lead_off.stats.attention_tasks, 2);
        // 2 項任務看守異常 + 1 項統籌無法接收通知（即使有 2 筆待送通知也只計 1）= 3。
        assert_eq!(s_lead_off.stats.pending_items, 3);

        // 關閉自動通知統籌時，不算統籌無法接收通知，回到 2。
        let mut muted = record.clone();
        muted.notify_leader = false;
        assert_eq!(build_summary(&state, muted).unwrap().stats.pending_items, 2);
    }

    #[test]
    fn summary_attention_count_covers_non_requirement_waits_and_deduplicates_flow_gates() {
        let dir = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(dir.path()));
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);

        let project = dir.path().join("proj-att");
        std::fs::create_dir_all(&project).unwrap();
        let mut record = tests::team("team-attention-count");
        record.project_id = state
            .store
            .add_project("测试项目", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &record).unwrap();

        let mut lead = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}lead"),
            "统筹",
            "leader",
            false,
            0,
        );
        lead.agent = "shell".into();
        let mut m1 = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}m1"),
            "前端",
            "member",
            false,
            1,
        );
        m1.agent = "shell".into();
        let mut m2 = tests::sample_member(
            &record.id,
            &format!("{PENDING_PREFIX}m2"),
            "后端",
            "member",
            false,
            2,
        );
        m2.agent = "shell".into();
        for m in [&lead, &m1, &m2] {
            insert_member(&state.store, m).unwrap();
        }
        let (m1_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut m1).unwrap();
        let (m2_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut m2).unwrap();
        let m1_rt = running_runtime(&state.sessions, &m1_sid).unwrap();
        let m2_rt = running_runtime(&state.sessions, &m2_sid).unwrap();
        m1_rt.wait_shell_ready();
        m2_rt.wait_shell_ready();

        let counts = |rec: &TeamRecord| -> (usize, usize, Option<u64>) {
            let s = build_summary(&state, rec.clone()).unwrap();
            let v = serde_json::to_value(&s.stats).unwrap();
            assert_eq!(
                v["attentionCount"].as_u64(),
                Some(s.stats.attention_count as u64)
            );
            (
                s.stats.pending_items,
                s.stats.flow_pending_count,
                v["attentionCount"].as_u64(),
            )
        };

        let put_task = |task_id: &str,
                        code: &str,
                        sid: &str,
                        req_id: Option<&str>,
                        status: &str| {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, requirement_id, title, status, created_at, updated_at, delivered_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1000, 1000, 1000)
                 ON CONFLICT(id) DO UPDATE SET status = excluded.status, assignee_session_id = excluded.assignee_session_id, requirement_id = excluded.requirement_id",
                params![task_id, record.id, code, sid, req_id, format!("任务{code}"), status],
            )
            .unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO team_task_attempts (id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, written_at, confirmed_at, write_state)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'assign', 'd', 1000, 1000, 1000, 'written')",
                params![format!("att-{task_id}"), record.id, task_id, sid, format!("q-{task_id}")],
            )
            .unwrap();
            drop(conn);
            bump_revision();
        };

        // 1. 沒有任何開放需求，但成員在等使用者批准：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
        put_task("tk-no-req", "T01", &m1_sid, None, "waiting_approval");
        let (ap1, _rx1) = crate::approvals::pending_for_test(
            "approval",
            json!({"tool_name": "Bash", "tool_input": {"command": "echo ok"}}),
        );
        m1_rt.approvals.lock().unwrap().push(ap1);
        bump_revision();
        assert_eq!(counts(&record), (1, 0, Some(1)));
        m1_rt.approvals.lock().unwrap().clear();
        put_task("tk-no-req", "T01", &m1_sid, None, "done");

        // 4. 統籌無法接收通知（統籌尚未啟動／離線，且看守有待送通知）：flowPendingCount = 0，attentionCount = pendingItems = 2。
        put_task("tk-wd", "T02", &m1_sid, None, "running");
        {
            let data = json!({
                "id": "inc-lead-off",
                "taskId": "tk-wd",
                "attemptId": "att-tk-wd",
                "sessionId": m1_sid,
                "kind": watchdog::Kind::NoProgress,
                "since": 1500,
                "lastProgressAt": null,
                "evidenceLevel": "confirmed",
                "deliveryState": "none",
                "reason": "长时间无进展",
                "actions": [],
                "approvalId": null,
                "replyKey": null,
            });
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_watchdog_incidents (id, team_id, task_id, attempt_id, kind, since, data, episode, resolved_at)
                 VALUES ('inc-lead-off', ?1, 'tk-wd', 'att-tk-wd', 'inc', 1500, ?2, 1, NULL)",
                params![record.id, data.to_string()],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_watchdog_outbox (incident_id, team_id, created_at, phase)
                 VALUES ('inc-lead-off', ?1, 1500, 'pending')",
                [&record.id],
            )
            .unwrap();
        }
        bump_revision();
        assert_eq!(counts(&record), (2, 0, Some(2)));
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "DELETE FROM team_watchdog_outbox WHERE team_id = ?1",
                [&record.id],
            )
            .unwrap();
            conn.execute(
                "DELETE FROM team_watchdog_incidents WHERE team_id = ?1",
                [&record.id],
            )
            .unwrap();
        }
        put_task("tk-wd", "T02", &m1_sid, None, "done");

        // 啟動統籌會話以測試「統籌自己在等」與後續需求情境。
        let (lead_sid, _) =
            ensure_member_running(&state.sessions, &state.store, &record, &mut lead).unwrap();
        let lead_rt = running_runtime(&state.sessions, &lead_sid).unwrap();
        lead_rt.wait_shell_ready();

        // 3. 統籌自己在等使用者（統籌會話自身有未決審批或終端等待）：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
        let (lead_ap, _rx_lead) = crate::approvals::pending_for_test(
            "approval",
            json!({"tool_name": "AskUserQuestion", "tool_input": {"questions": [{"question": "确认方向？", "options": [{"label": "是"}]}]}}),
        );
        lead_rt.approvals.lock().unwrap().push(lead_ap);
        bump_revision();
        assert_eq!(counts(&record), (1, 0, Some(1)));
        lead_rt.approvals.lock().unwrap().clear();
        bump_revision();

        // 建立開放需求 R1。
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_requirements (team_id, id, title, status, created_at, updated_at)
                 VALUES (?1, 'R1', '开放需求一', 'open', 2000, 2000)",
                [&record.id],
            )
            .unwrap();
        }
        bump_revision();

        // 2. 直接 @成员 的審批（無任務歸屬，即使團隊已有開放需求 R1）：flowPendingCount = 0，pendingItems = 1，attentionCount = 1。
        let (dm_ap, _rx_dm) = crate::approvals::pending_for_test(
            "approval",
            json!({"tool_name": "Bash", "tool_input": {"command": "pwd"}}),
        );
        m2_rt.approvals.lock().unwrap().push(dm_ap);
        bump_revision();
        assert_eq!(counts(&record), (1, 0, Some(1)));
        m2_rt.approvals.lock().unwrap().clear();
        bump_revision();

        // 5. 只有返工決定關卡（D1 指向開放需求 R1 底下的已完成任務 T03）：pendingItems = 0，flowPendingCount = 1，attentionCount = 1。
        put_task("tk-r1-done", "T03", &m1_sid, Some("R1"), "done");
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_waits (team_id, id, kind, question, options_json, state, revision, created_at, updated_at, gate_json)
                 VALUES (?1, 'D1', 'decision', '连续退回已达上限', '[{\"id\":\"o1\",\"label\":\"再试一次\"}]', 'open', 1, 3000, 3000, '{\"type\":\"rework\",\"taskId\":\"tk-r1-done\"}')",
                [&record.id],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_wait_targets (team_id, wait_id, target_ref)
                 VALUES (?1, 'D1', 'requirement:R1')",
                [&record.id],
            )
            .unwrap();
        }
        bump_revision();
        assert_eq!(counts(&record), (0, 1, Some(1)));

        // 6a. 兩者同時有（需求內返工決定 D1 ＋ 需求外 @成员 審批）：pendingItems = 1，flowPendingCount = 1，attentionCount = 2。
        let (out_ap, _rx_out) = crate::approvals::pending_for_test(
            "ap-out",
            json!({"tool_name": "Bash", "tool_input": {"command": "ls"}}),
        );
        m2_rt.approvals.lock().unwrap().push(out_ap);
        bump_revision();
        assert_eq!(counts(&record), (1, 1, Some(2)));

        // 6b. 需求內任務審批（同時存在於 runtime.approvals 與 team_events）＋ 需求外 @成员 審批：不可重複計算！
        // 先關閉 D1，只留需求內任務 T04 的權限審批與 m2 的需求外審批 → pendingItems = 2，flowPendingCount = 1，attentionCount = 2（不是 3）。
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_waits SET state = 'resolved', resolved_at = 3500 WHERE team_id = ?1 AND id = 'D1'",
                [&record.id],
            )
            .unwrap();
        }
        put_task("tk-r1-run", "T04", &m1_sid, Some("R1"), "waiting_approval");
        let (in_ap, _rx_in) = crate::approvals::pending_for_test(
            "ap-in",
            json!({"tool_name": "Bash", "tool_input": {"command": "cargo check"}}),
        );
        let in_ap_info = in_ap.view.clone();
        m1_rt.approvals.lock().unwrap().push(in_ap);
        record_approval_arrived(&state.store, &m1_sid, &in_ap_info).unwrap();
        assert_eq!(counts(&record), (2, 1, Some(2)));

        // 再重新打開需求內返工決定 D1：pendingItems = 2，flowPendingCount = 2（D1 + T04 審批），attentionCount = 3（D1 + T04 審批 + m2 需求外審批）。
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "UPDATE team_waits SET state = 'open', resolved_at = NULL WHERE team_id = ?1 AND id = 'D1'",
                [&record.id],
            )
            .unwrap();
        }
        bump_revision();
        assert_eq!(counts(&record), (2, 2, Some(3)));
    }
}
