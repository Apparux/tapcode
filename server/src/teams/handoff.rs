//! 統籌休假步驟④：交接包快照／分段／增量補齊、交接說明草稿生命週期與 `team handoff` 命令。
//!
//! 介面分層：
//! - 步驟⑤（空閒門檻與凍結）完成凍結後，步驟⑥呼叫 [`create_handoff_snapshot`] 產生並保存不可變快照
//!   `(termId, direction, revision, asOfSeq)`；末段送達後呼叫 [`mark_last_segment_delivered`] 寫入收據。
//! - 候任會話透過 `team handoff accept` 呼叫 [`accept_handoff`] 核對收據與權限並冪等記錄確認；
//!   實際發布新當值者與新 epoch 由步驟⑥接手完成。
//! - 草稿流程由 [`generate_draft`]、[`get_current_draft`]、[`put_current_draft`]、[`submit_draft_from_cli`]
//!   與 [`reconcile_writing_draft`] 獨立維護，與交接凍結解耦。

// 步驟④服務介面與資料結構將於步驟⑤、⑥串接至 HTTP 接口與排程輪詢；單獨建置步驟④時允許尚未呼叫的函式。
#![allow(dead_code)]

use super::*;
use crate::{
    harness::{
        compact::{finalize_summary_text, redact_transcript_identifiers},
        CompactSummary, CompactSummaryStatus,
    },
    queue::{Delivery, QueueOrigin, TeamKind, TeamNoticeDelivery, TEXT_LIMIT},
    sessions::{LeaderInputAuth, Runtime},
};
use axum::http::StatusCode;
use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};

/// 補充說明上限（Unicode 字元數）。
pub(crate) const MAX_NOTE_CHARS: usize = 4000;
/// 交接包內壓縮摘要正文上限（Unicode 字元數）。
pub(crate) const MAX_SUMMARY_CHARS: usize = 4000;
/// 單段上限沿用 `queue::TEXT_LIMIT`（8000 字元）。
pub(crate) const MAX_SEGMENT_CHARS: usize = TEXT_LIMIT;
/// 整份交接包最多分三段。
pub(crate) const MAX_SEGMENTS: usize = 3;
/// 未被接手的草稿撰寫提示派送期限（120 秒）；送進 CLI 記下 `delivered_at` 後即解除此期限。
pub(crate) const DRAFT_PROMPT_TIMEOUT_MS: u64 = 120_000;
/// 提示送進 CLI 後等待其進入忙碌狀態的寬限時間（沿用 `queue::PICKUP_MS`），避免剛送出時誤判本輪已結束。
pub(crate) const DRAFT_PICKUP_GRACE_MS: u64 = crate::queue::PICKUP_MS;
/// `team handoff show` 單頁項目數。
pub(crate) const HANDOFF_PAGE_SIZE: usize = 20;
/// `team handoff show` 單頁增量事件數。
pub(crate) const HANDOFF_DELTA_PAGE_SIZE: usize = 50;
/// `team handoff draft --stdin` 讀取位元組保護上限（64 KiB），防止異常輸入無上限佔用記憶體。
const STDIN_MAX_BYTES: u64 = 64 * 1024;
/// 摘要截短後仍值得附上的最小正文長度；低於此值改為僅保留元資料與省略提示。
const MIN_SUMMARY_BODY_CHARS: usize = 160;

/// 交接方向：去程（原統籌 → 臨時統籌）或回程（臨時統籌 → 原統籌）。
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HandoffDirection {
    Outbound,
    Inbound,
}

impl HandoffDirection {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Outbound => "outbound",
            Self::Inbound => "inbound",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "outbound" => Some(Self::Outbound),
            "inbound" => Some(Self::Inbound),
            _ => None,
        }
    }

    pub fn label_zh(self) -> &'static str {
        match self {
            Self::Outbound => "去程（休假交接）",
            Self::Inbound => "回程（销假归还）",
        }
    }

    pub fn source_label_zh(self) -> &'static str {
        match self {
            Self::Outbound => "原统筹会话",
            Self::Inbound => "临时统筹会话",
        }
    }

    pub fn leader_noun_zh(self) -> &'static str {
        match self {
            Self::Outbound => "统筹",
            Self::Inbound => "临时统筹",
        }
    }
}

/// 交接說明草稿狀態。
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DraftState {
    Writing,
    Ready,
    Failed,
}

impl DraftState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Writing => "writing",
            Self::Ready => "ready",
            Self::Failed => "failed",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "writing" => Some(Self::Writing),
            "ready" => Some(Self::Ready),
            "failed" => Some(Self::Failed),
            _ => None,
        }
    }
}

/// 空閒檢查命中的單筆阻擋原因。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LeaderBlocker {
    pub code: String,
    pub session_id: String,
    pub text: String,
}

/// 交接與草稿服務的結構化錯誤狀態碼與錯誤代碼。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct HandoffError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
    pub blockers: Vec<LeaderBlocker>,
}

impl HandoffError {
    pub fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
            blockers: Vec::new(),
        }
    }

    pub fn busy(direction: HandoffDirection, blockers: Vec<LeaderBlocker>) -> Self {
        Self {
            status: StatusCode::CONFLICT,
            code: "leader_busy",
            message: format!("{}正在工作，请在本轮结束后重试", direction.leader_noun_zh()),
            blockers,
        }
    }

    pub fn to_json(&self) -> Value {
        let mut obj = json!({
            "code": self.code,
            "error": self.message,
        });
        if !self.blockers.is_empty() {
            obj["blockers"] = json!(self.blockers);
        }
        obj
    }

    pub fn into_api_error(self) -> ApiError {
        ApiError(self.status, self.message)
    }
}

impl std::fmt::Display for HandoffError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for HandoffError {}

impl From<anyhow::Error> for HandoffError {
    fn from(err: anyhow::Error) -> Self {
        if let Some(e) = err.downcast_ref::<leadership::handover::Rejected>() {
            return Self {
                status: StatusCode::from_u16(e.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR),
                code: e.code,
                message: e.error.into(),
                blockers: e
                    .blockers
                    .iter()
                    .map(|b| LeaderBlocker {
                        code: b.code.into(),
                        session_id: b.session_id.clone(),
                        text: b.text.into(),
                    })
                    .collect(),
            };
        }
        if let Some(e) = err.downcast_ref::<Self>() {
            return e.clone();
        }
        if let Some(denial) = err.downcast_ref::<LeaderControlDenial>() {
            return Self::new(StatusCode::CONFLICT, "control_required", denial.message());
        }
        if let Some(unavail) = err.downcast_ref::<leadership::RouteUnavailable>() {
            let code = match unavail {
                leadership::RouteUnavailable::Archived => "archived",
                _ => "stale_revision",
            };
            return Self::new(StatusCode::CONFLICT, code, unavail.to_string());
        }
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            describe(&err),
        )
    }
}

impl From<rusqlite::Error> for HandoffError {
    fn from(err: rusqlite::Error) -> Self {
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            format!("团队数据读写失败：{err}"),
        )
    }
}

/// 團隊摘要中的草稿狀態（對應 `leadership::View.leader_handoff_draft`，不含正文）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftSummary {
    pub id: String,
    pub direction: HandoffDirection,
    pub state: DraftState,
    pub revision: u64,
    pub updated_at: u64,
    pub error: Option<String>,
}

/// 完整草稿資料（對應 `GET/PUT L/drafts/current`）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffDraft {
    pub id: String,
    pub direction: HandoffDirection,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub term_id: Option<String>,
    pub state: DraftState,
    pub revision: u64,
    pub text: String,
    pub updated_at: u64,
    pub error: Option<String>,
}

/// `POST L/drafts/generate` 與 `PUT L/drafts/current` 必填裝置輸入權憑據。
#[derive(Clone, Debug)]
pub struct DraftInputAuth {
    pub credential_id: String,
    pub page: Option<String>,
    pub owner_key: Option<String>,
}

/// `POST L/drafts/generate` 請求參數。
#[derive(Clone, Debug)]
pub struct GenerateDraftRequest {
    pub request_id: String,
    pub direction: HandoffDirection,
    pub term_id: Option<String>,
    pub expected_epoch: u64,
    pub expected_draft_revision: Option<u64>,
    pub auth: DraftInputAuth,
}

/// `POST L/drafts/generate` 回應結果。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GenerateDraftResult {
    pub draft_id: String,
    pub state: DraftState,
    pub revision: u64,
}

/// `PUT L/drafts/current` 請求參數。
#[derive(Clone, Debug)]
pub struct PutDraftRequest {
    pub request_id: String,
    pub direction: HandoffDirection,
    pub term_id: Option<String>,
    pub expected_epoch: u64,
    pub expected_draft_revision: u64,
    pub text: String,
    pub auth: DraftInputAuth,
}

/// `team handoff draft` 回寫結果（`{draftId, state: "ready", revision}`）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftSubmitResult {
    pub draft_id: String,
    pub state: DraftState,
    pub revision: u64,
}

/// 自動清單：任務與負責人、最新 attempt。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskSnapshotItem {
    pub code: String,
    pub task_id: String,
    pub title: String,
    pub status: String,
    pub assignee_session_id: Option<String>,
    pub assignee_name: Option<String>,
    pub worktree_branch: Option<String>,
    pub attempt_id: Option<String>,
    pub attempt_kind: Option<String>,
    pub write_state: Option<String>,
    pub confirmed_at: Option<u64>,
}

/// 自動清單：待批准或待驗收項目。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingApprovalItem {
    pub kind: String,
    pub session_id: String,
    pub member_name: String,
    pub ref_id: String,
    pub summary: String,
}

/// 自動清單：運行中或排隊中的驗證工作。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RunningVerifyItem {
    pub job_id: String,
    pub name: String,
    pub status: String,
    pub resource: String,
    pub tree: String,
}

/// 自動清單：未處理的評價請求。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingReviewItem {
    pub member_session_id: String,
    pub member_name: String,
    pub request_id: String,
    pub created_at: u64,
}

/// 自動清單：未處理的看守事故。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WatchdogIncidentItem {
    pub incident_id: String,
    pub task_id: String,
    pub task_code: Option<String>,
    pub attempt_id: String,
    pub kind: String,
    pub since: u64,
    pub episode: u64,
    pub outbox_phase: Option<String>,
}

/// 自動清單：已接受的待送項。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptedDeliveryItem {
    pub source: String,
    pub id: String,
    pub session_id: Option<String>,
    pub state: String,
    pub summary: String,
}

/// 資料庫自動清單快照。
#[derive(Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffInventory {
    pub tasks: Vec<TaskSnapshotItem>,
    pub completed_task_count: usize,
    pub cancelled_task_count: usize,
    pub pending_approvals: Vec<PendingApprovalItem>,
    pub running_verifications: Vec<RunningVerifyItem>,
    pub pending_reviews: Vec<PendingReviewItem>,
    pub watchdog_incidents: Vec<WatchdogIncidentItem>,
    pub accepted_pending_deliveries: Vec<AcceptedDeliveryItem>,
}

/// 交接包內保存的壓縮摘要及其來源標記。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffCompactSummary {
    pub source_session_id: String,
    pub source_label: String,
    pub status: CompactSummaryStatus,
    pub text: Option<String>,
    pub at: Option<u64>,
    pub uncovered_turns: Option<u64>,
    pub count_exact: bool,
    pub truncated: bool,
}

/// 建立交接包快照的輸入參數（⑤凍結後由⑥呼叫；版本與 `as_of_seq` 及已交割待送項一律以⑤凍結結果為準）。
#[derive(Clone, Debug)]
pub struct CreateHandoffRequest {
    pub team_id: String,
    pub term_id: String,
    pub direction: HandoffDirection,
    /// 由⑤凍結時決定的 `transfer.handoff_revision`。
    pub revision: u64,
    /// 由⑤凍結交易記下的 `transfer.checkpoint_seq`（④不再自行取 `MAX(seq)` 或改寫任期表）。
    pub as_of_seq: i64,
    pub source_session_id: String,
    pub target_session_id: String,
    /// 使用者已看過並於凍結交易確認的選填補充說明（可為空）。
    pub note: String,
    /// 由⑤凍結時自來源會話佇列移入 `team_leader_transfer_items` 的已接受待送項（含凍結後新到暫存項）。
    pub accepted_pending_deliveries: Vec<AcceptedDeliveryItem>,
}

/// 已持久化的不可變交接包快照與分段結果。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffPackage {
    pub team_id: String,
    pub term_id: String,
    pub direction: HandoffDirection,
    pub revision: u64,
    pub as_of_seq: i64,
    pub source_session_id: String,
    pub target_session_id: String,
    pub note: String,
    pub compact_summary: HandoffCompactSummary,
    pub inventory: HandoffInventory,
    pub segments: Vec<String>,
    pub last_segment_delivered_at: Option<u64>,
    pub accepted_at: Option<u64>,
    pub accepted_by: Option<String>,
    pub created_at: u64,
}

/// 快照之後的單筆增量事件（`seq > asOfSeq`）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffDeltaItem {
    pub seq: i64,
    pub kind: String,
    pub session_id: Option<String>,
    pub task_id: Option<String>,
    pub summary: String,
    pub created_at: u64,
}

/// `team handoff show` 與 `GET L/{termId}?cursor=...` 的單一分頁條目。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffShowItem {
    pub category: String,
    pub id: String,
    pub text: String,
}

/// 分頁檢視回應（同時支援自動清單分頁 `offset:<n>` 與快照後增量分頁 `delta:<seq>`）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffPage {
    pub term_id: String,
    pub direction: HandoffDirection,
    pub revision: u64,
    pub as_of_seq: i64,
    pub source_session_id: String,
    pub source_label: String,
    pub note: String,
    pub items: Vec<HandoffShowItem>,
    pub total_items: usize,
    pub next_cursor: Option<String>,
    pub compact_summary: HandoffCompactSummary,
    pub delta: Vec<HandoffDeltaItem>,
    pub delta_total: usize,
    pub delta_has_more: bool,
    pub delta_next_cursor: Option<String>,
}

/// 交易內核對已確認交接包的收據（供⑤ `finish(..., authorize)` 與重啟復原使用，不依賴記憶體中的 `ready_to_publish`）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptedReceipt {
    pub term_id: String,
    pub direction: HandoffDirection,
    pub revision: u64,
    pub last_segment_delivered_at: u64,
    pub accepted_at: u64,
    pub accepted_by: String,
}

/// `team handoff accept` 的服務回應（真正發布新當值者由步驟⑥完成）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptHandoffResult {
    pub term_id: String,
    pub direction: HandoffDirection,
    pub revision: u64,
    pub accepted_at: u64,
    pub accepted_by: String,
    pub already_accepted: bool,
    /// `true` 表示本次呼叫為首次確認；重啟復原請改查資料庫 `accepted_at`（見 [`verify_accepted_in_tx`]），勿依賴此欄位。
    pub ready_to_publish: bool,
}

/// 組出給當值統籌的固定撰寫草稿提示（逐字）。
/// `shell` 是收提示的統籌用的殼層（見 `shell_of`）：命令開頭照它寫，Unix 一律是 `"$TAP_CODE_SERVER"`。
pub(crate) fn draft_prompt_text(draft_id: &str, revision: u64, shell: Shell) -> String {
    let server = shell.server_env();
    format!(
        "请为接任统筹撰写交接说明。请按以下四项组织内容，每项使用简短的事实和可核对的任务编号：\n\
\n\
1. 进度与关键决定：哪些工作已完成，哪些决定已确认。\n\
2. 限制与用户偏好：哪些约束必须遵守，哪些操作需要用户同意。\n\
3. 进行中与待决事项：谁在负责，正在等待什么，需要谁决定。\n\
4. 剩余工作与下一步：按优先顺序说明接下来做什么、如何验证结果。\n\
\n\
请区分已观察到的事实与推断；没有依据的内容写“尚未确认”。不要包含凭据、密钥、私有评语或完整对话。请用 `{server} team handoff draft --id {draft_id} --revision {revision} --stdin` 提交正文，供用户查看和编辑。此命令只保存草稿，不开始交接。"
    )
}

/// 組出末段確認命令。
pub(crate) fn accept_command_text(term_id: &str, revision: u64, shell: Shell) -> String {
    let server = shell.server_env();
    format!("{server} team handoff accept --term {term_id} --revision {revision}")
}

/// 遮蔽非必要敏感資訊（原生紀錄路徑、對話 UUID 及常見個人令牌），避免在交接包外露。
pub(crate) fn redact_sensitive_text(raw: &str) -> String {
    let step1 = redact_transcript_identifiers(raw);
    redact_common_tokens(&step1)
}

fn redact_common_tokens(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;
    let bytes = input.as_bytes();
    while i < bytes.len() {
        // Bearer <token>
        if let Some(rest) = input.get(i..).filter(|s| s.starts_with("Bearer ")) {
            let after = &rest[7..];
            let tok_len = after
                .bytes()
                .take_while(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
                .count();
            if tok_len >= 12 {
                out.push_str("Bearer [已隐去凭据]");
                i += 7 + tok_len;
                continue;
            }
        }
        // 常見前綴令牌（sk-、ghp_、gho_、github_pat_、xoxb-、xoxp-、AIza）
        let matched_prefix = [
            "sk-ant-",
            "sk-proj-",
            "sk-",
            "ghp_",
            "gho_",
            "github_pat_",
            "xoxb-",
            "xoxp-",
            "AIza",
        ]
        .iter()
        .find(|prefix| {
            let boundary_ok = i == 0
                || !bytes[i - 1].is_ascii_alphanumeric()
                    && bytes[i - 1] != b'_'
                    && bytes[i - 1] != b'-';
            boundary_ok && input.get(i..).is_some_and(|s| s.starts_with(*prefix))
        });
        if let Some(prefix) = matched_prefix {
            let after = &input[i + prefix.len()..];
            let tok_len = after
                .bytes()
                .take_while(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
                .count();
            if tok_len >= 12 {
                out.push_str("[已隐去凭据]");
                i += prefix.len() + tok_len;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn format_utc_timestamp(ms: u64) -> String {
    // 使用標準曆法演算法將 UTC 毫秒轉成 `YYYY-MM-DD HH:MM UTC`，不額外引入時區依賴。
    let secs = (ms / 1000) as i64;
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02} {hour:02}:{minute:02} UTC")
}

/// Howard Hinnant 的公曆換算（1970-01-01 為第 0 日）。
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    (year, m as u32, d as u32)
}

fn format_summary_meta_line(summary: &HandoffCompactSummary) -> String {
    match summary.status {
        CompactSummaryStatus::Available => {
            let time_part = match summary.at {
                Some(at) => format!("压缩于 {}", format_utc_timestamp(at)),
                None => "压缩时间未知".to_string(),
            };
            let turns_part = if summary.count_exact {
                format!("之后有 {} 轮未包含", summary.uncovered_turns.unwrap_or(0))
            } else if let Some(min_turns) = summary.uncovered_turns.filter(|n| *n > 0) {
                format!("之后至少有 {min_turns} 轮未包含")
            } else {
                "后续轮数未知".to_string()
            };
            format!("{time_part}；{turns_part}")
        }
        CompactSummaryStatus::NotFound => "在可读取的记录范围内未找到摘要".to_string(),
        CompactSummaryStatus::Unsupported | CompactSummaryStatus::Unreadable => {
            "未取得此会话的压缩摘要".to_string()
        }
    }
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    text.chars().take(max_chars).collect()
}

fn fingerprint_of(parts: &[&str]) -> String {
    let mut hash = Sha256::new();
    for part in parts {
        hash.update(part.as_bytes());
        hash.update([0]);
    }
    format!("{:x}", hash.finalize())
}

// ============================================================================
// 1. 交接包：自動清單蒐集、壓縮摘要讀取（blocking）、分段與增量補齊
// ============================================================================

/// 從目前記憶體中的執行中成員會話收集待批准請求（供交接包自動清單使用）。
pub(crate) fn collect_live_pending_approvals(
    state: &AppState,
    team_id: &str,
) -> Result<Vec<PendingApprovalItem>> {
    let members = load_members(&state.store, team_id)?;
    let live_map = state.sessions.live.lock().unwrap().clone();
    let mut items = Vec::new();
    for member in members {
        if let Some(rt) = live_map.get(&member.session_id) {
            let approvals = rt.approvals.lock().unwrap();
            for pending in approvals.iter().filter(|p| p.open()) {
                items.push(PendingApprovalItem {
                    kind: "approval".to_string(),
                    session_id: member.session_id.clone(),
                    member_name: member.display_name.clone(),
                    ref_id: pending.id.clone(),
                    summary: format!(
                        "{}: {}",
                        pending.view.tool,
                        truncate_chars(&redact_sensitive_text(&pending.view.summary), 160)
                    ),
                });
            }
        }
    }
    Ok(items)
}

/// 在 blocking 執行緒讀取指定會話最近一次壓縮摘要（不喚醒 CLI、不發模型請求）。
pub(crate) async fn read_session_compact_summary(
    state: &Arc<AppState>,
    session_id: &str,
) -> CompactSummary {
    let state = Arc::clone(state);
    let session_id = session_id.to_string();
    tokio::task::spawn_blocking(move || {
        read_session_compact_summary_sync(&state.sessions, &state.store, &session_id)
    })
    .await
    .unwrap_or_else(|_| CompactSummary::unreadable())
}

/// 在 blocking 執行緒依 `Manager` 與 `Store` 讀取指定會話最近一次壓縮摘要。
pub(crate) async fn read_session_compact_summary_from(
    sessions: Arc<Manager>,
    store: Arc<Store>,
    session_id: &str,
) -> CompactSummary {
    let session_id = session_id.to_string();
    tokio::task::spawn_blocking(move || {
        read_session_compact_summary_sync(&sessions, &store, &session_id)
    })
    .await
    .unwrap_or_else(|_| CompactSummary::unreadable())
}

pub(super) fn read_session_compact_summary_sync(
    sessions: &Manager,
    store: &Store,
    session_id: &str,
) -> CompactSummary {
    let Some(info) = current_info(sessions, store, session_id) else {
        return CompactSummary::not_found();
    };
    let Some(harness) = sessions.native.harnesses.of(&info.agent) else {
        return CompactSummary::unsupported();
    };
    let Some(conversation) = info.agent_session_id.as_deref().filter(|s| !s.is_empty()) else {
        return CompactSummary::not_found();
    };
    let cwd = if info.directory.is_none() && info.worktree.is_none() {
        store
            .projects()
            .ok()
            .and_then(|projects| crate::worktree::cli_dir(&info, &projects))
    } else {
        crate::worktree::cli_dir(&info, &[])
    };
    let Some(path) = harness.find(conversation, cwd.as_deref()) else {
        return CompactSummary::not_found();
    };
    harness.latest_compact_summary(&path)
}

/// 讀取來源會話佇列中尚未送出且屬於指定團隊的待送項（供測試或未經⑤暫存交割的情境輔助使用）。
pub(crate) fn collect_session_queue_deliveries(
    db: &Connection,
    team_id: &str,
    source_session_id: &str,
) -> Result<Vec<AcceptedDeliveryItem>> {
    let mut out = Vec::new();
    if let Some(raw_queue) = db
        .query_row(
            "SELECT data FROM session_queues WHERE id=?1",
            [source_session_id],
            |r| r.get::<_, String>(0),
        )
        .optional()?
    {
        if let Ok(items) = serde_json::from_str::<Vec<crate::queue::Queued>>(&raw_queue) {
            for item in items {
                let belongs_to_team = item
                    .leader_route
                    .as_ref()
                    .is_some_and(|r| r.team_id == team_id)
                    || item
                        .team_notice
                        .as_ref()
                        .is_some_and(|n| n.team_id == team_id);
                if !belongs_to_team {
                    continue;
                }
                let first_line = item
                    .text
                    .lines()
                    .find(|l| !l.trim().is_empty())
                    .unwrap_or("(空消息)");
                out.push(AcceptedDeliveryItem {
                    source: "session_queue".to_string(),
                    id: item.id,
                    session_id: Some(source_session_id.to_string()),
                    state: format!("{:?}", item.state).to_lowercase(),
                    summary: truncate_chars(&redact_sensitive_text(first_line), 120),
                });
            }
        }
    }
    Ok(out)
}

/// 依資料庫、當下待批准項目與呼叫端（⑤凍結交割）提供的待送項收集自動清單。
/// `asOfSeq` 一律由呼叫端傳入⑤凍結時記下的 `checkpoint_seq`，不再自行取 `MAX(seq)`。
fn collect_inventory(
    db: &Connection,
    team_id: &str,
    mut live_approvals: Vec<PendingApprovalItem>,
    staged_deliveries: Vec<AcceptedDeliveryItem>,
) -> Result<(String, HandoffInventory)> {
    let team_name: String = db
        .query_row("SELECT name FROM teams WHERE id=?1", [team_id], |r| {
            r.get(0)
        })
        .optional()?
        .context("团队不存在")?;
    let members = read_members(db, team_id)?;
    let member_names: HashMap<String, String> = members
        .iter()
        .map(|m| (m.session_id.clone(), m.display_name.clone()))
        .collect();

    // 1. 任務與負責人、最新 attempt
    let all_tasks = read_tasks(db, team_id)?;
    let mut active_tasks = Vec::new();
    let mut completed_task_count = 0usize;
    let mut cancelled_task_count = 0usize;
    let mut task_code_map: HashMap<String, String> = HashMap::new();
    for task in all_tasks {
        task_code_map.insert(task.id.clone(), task.code.clone());
        match task.status.as_str() {
            "done" => {
                completed_task_count += 1;
                continue;
            }
            "cancelled" => {
                cancelled_task_count += 1;
                continue;
            }
            _ => {}
        }
        let attempt: Option<(String, String, String, Option<u64>)> = db
            .query_row(
                "SELECT id, kind, write_state, confirmed_at FROM team_task_attempts
                 WHERE team_id=?1 AND task_id=?2 ORDER BY rowid DESC LIMIT 1",
                params![team_id, task.id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let assignee_name = task
            .assignee_session_id
            .as_deref()
            .and_then(|sid| member_names.get(sid))
            .cloned();
        if task.status == "blocked" {
            live_approvals.push(PendingApprovalItem {
                kind: "blocked_task".to_string(),
                session_id: task.assignee_session_id.clone().unwrap_or_default(),
                member_name: assignee_name
                    .clone()
                    .unwrap_or_else(|| "未指派".to_string()),
                ref_id: task.code.clone(),
                summary: format!("任务 {} 处于阻塞待处理：{}", task.code, task.title),
            });
        }
        active_tasks.push(TaskSnapshotItem {
            code: task.code,
            task_id: task.id,
            title: task.title,
            status: task.status,
            assignee_session_id: task.assignee_session_id,
            assignee_name,
            worktree_branch: task.worktree_branch,
            attempt_id: attempt.as_ref().map(|a| a.0.clone()),
            attempt_kind: attempt.as_ref().map(|a| a.1.clone()),
            write_state: attempt.as_ref().map(|a| a.2.clone()),
            confirmed_at: attempt.and_then(|a| a.3),
        });
    }

    // 補充：有待驗收結論（team_watchdog_work.conclusion_key 非空且任務尚未 done/cancelled）
    let mut review_stmt = db.prepare(
        "SELECT t.code, t.title, COALESCE(t.assignee_session_id, ''), w.attempt_id
         FROM team_watchdog_work w
         JOIN team_task_attempts a ON a.id = w.attempt_id
         JOIN team_tasks t ON t.id = a.task_id AND t.team_id = w.team_id
         WHERE w.team_id = ?1 AND w.conclusion_key IS NOT NULL
           AND t.status IN ('pending', 'running')
           AND a.id = (SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)
         ORDER BY t.created_at",
    )?;
    for row in review_stmt.query_map([team_id], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, String>(3)?,
        ))
    })? {
        let (code, title, sid, _aid) = row?;
        let mname = member_names
            .get(&sid)
            .cloned()
            .unwrap_or_else(|| "未指派".to_string());
        live_approvals.push(PendingApprovalItem {
            kind: "pending_acceptance".to_string(),
            session_id: sid,
            member_name: mname,
            ref_id: code.clone(),
            summary: format!("任务 {code} 已有成员结论待统筹验收：{title}"),
        });
    }

    // 2. 運行中或排隊中的驗證工作
    let mut verify_stmt = db.prepare(
        "SELECT id, name, status, resource, tree FROM team_verify
         WHERE team=?1 AND status IN ('running','queued') ORDER BY rowid",
    )?;
    let running_verifications = verify_stmt
        .query_map([team_id], |r| {
            Ok(RunningVerifyItem {
                job_id: r.get(0)?,
                name: r.get(1)?,
                status: r.get(2)?,
                resource: r.get(3)?,
                tree: r.get(4)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    // 3. 未處理的評價請求
    let mut review_req_stmt = db.prepare(
        "SELECT member_session_id, request_id, created_at FROM team_review_requests
         WHERE team_id=?1 ORDER BY created_at",
    )?;
    let pending_reviews = review_req_stmt
        .query_map([team_id], |r| {
            let sid: String = r.get(0)?;
            Ok(PendingReviewItem {
                member_name: member_names
                    .get(&sid)
                    .cloned()
                    .unwrap_or_else(|| sid.clone()),
                member_session_id: sid,
                request_id: r.get(1)?,
                created_at: r.get(2)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    // 4. 未處理的看守事故
    let mut inc_stmt = db.prepare(
        "SELECT i.id, i.task_id, i.attempt_id, i.kind, i.since, i.episode,
                (SELECT o.phase FROM team_watchdog_outbox o WHERE o.incident_id=i.id ORDER BY o.delivery_no DESC LIMIT 1)
         FROM team_watchdog_incidents i
         WHERE i.team_id=?1 AND i.resolved_at IS NULL
         ORDER BY i.since",
    )?;
    let watchdog_incidents = inc_stmt
        .query_map([team_id], |r| {
            let task_id: String = r.get(1)?;
            Ok(WatchdogIncidentItem {
                incident_id: r.get(0)?,
                task_code: task_code_map.get(&task_id).cloned(),
                task_id,
                attempt_id: r.get(2)?,
                kind: r.get(3)?,
                since: r.get(4)?,
                episode: r.get(5)?,
                outbox_phase: r.get(6)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    // 5. 已接受的待送項：優先採用呼叫端（⑤凍結時自 team_leader_transfer_items 取得）傳入的項目，
    //    再補入尚未結案的看守待送匣（按 (source, id) 去重，不漏掉已被⑤移出 session_queues 的交割項）。
    let mut accepted_pending_deliveries: Vec<AcceptedDeliveryItem> = staged_deliveries
        .into_iter()
        .map(|mut item| {
            item.summary = truncate_chars(&redact_sensitive_text(&item.summary), 160);
            item
        })
        .collect();
    let mut seen_deliveries: HashSet<(String, String)> = accepted_pending_deliveries
        .iter()
        .map(|d| (d.source.clone(), d.id.clone()))
        .collect();
    let mut outbox_stmt = db.prepare(
        "SELECT o.incident_id, o.phase, o.leader_id, i.kind, i.task_id
         FROM team_watchdog_outbox o
         JOIN team_watchdog_incidents i ON i.id = o.incident_id
         WHERE o.team_id=?1 AND i.resolved_at IS NULL AND o.phase IN ('pending','queued')
         ORDER BY o.created_at",
    )?;
    for row in outbox_stmt.query_map([team_id], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, Option<String>>(2)?,
            r.get::<_, String>(3)?,
            r.get::<_, String>(4)?,
        ))
    })? {
        let (inc_id, phase, leader_id, kind, task_id) = row?;
        if !seen_deliveries.insert(("watchdog_outbox".to_string(), inc_id.clone())) {
            continue;
        }
        let task_ref = task_code_map
            .get(&task_id)
            .cloned()
            .unwrap_or_else(|| task_id.clone());
        accepted_pending_deliveries.push(AcceptedDeliveryItem {
            source: "watchdog_outbox".to_string(),
            id: inc_id,
            session_id: leader_id,
            state: phase,
            summary: format!("看守通知（任务 {task_ref}，类型 {kind}）"),
        });
    }

    Ok((
        team_name,
        HandoffInventory {
            tasks: active_tasks,
            completed_task_count,
            cancelled_task_count,
            pending_approvals: live_approvals,
            running_verifications,
            pending_reviews,
            watchdog_incidents,
            accepted_pending_deliveries,
        },
    ))
}

fn format_task_line(t: &TaskSnapshotItem) -> String {
    let who = t.assignee_name.as_deref().unwrap_or("未指派");
    let attempt_part = match (&t.attempt_id, &t.write_state) {
        (Some(aid), Some(ws)) => {
            let confirmed = if t.confirmed_at.is_some() {
                "已接手"
            } else {
                "待确认接手"
            };
            // 保留完整 attempt ID，不截短。
            format!(" | attempt={aid}({ws}/{confirmed})")
        }
        _ => String::new(),
    };
    let branch_part = t
        .worktree_branch
        .as_deref()
        .map(|b| format!(" | branch={b}"))
        .unwrap_or_default();
    format!(
        "- {} [{}] 负责人：{} — {}{}{}",
        t.code,
        t.status,
        who,
        truncate_chars(&redact_sensitive_text(&t.title), 120),
        attempt_part,
        branch_part
    )
}

fn flatten_inventory_items(inv: &HandoffInventory) -> Vec<HandoffShowItem> {
    let mut out = Vec::new();
    for item in &inv.pending_approvals {
        out.push(HandoffShowItem {
            category: "pendingApprovals".to_string(),
            id: item.ref_id.clone(),
            text: format!("[{}] {} — {}", item.kind, item.member_name, item.summary),
        });
    }
    for inc in &inv.watchdog_incidents {
        let task_ref = inc.task_code.as_deref().unwrap_or(&inc.task_id);
        let phase = inc.outbox_phase.as_deref().unwrap_or("none");
        // 保留完整事故 ID 與 attempt ID。
        out.push(HandoffShowItem {
            category: "watchdogIncidents".to_string(),
            id: inc.incident_id.clone(),
            text: format!(
                "事故 {}（任务 {}，attempt {}，类型 {}，第 {} 次，投递状态 {}）",
                inc.incident_id, task_ref, inc.attempt_id, inc.kind, inc.episode, phase
            ),
        });
    }
    for t in &inv.tasks {
        out.push(HandoffShowItem {
            category: "tasks".to_string(),
            id: t.code.clone(),
            text: format_task_line(t),
        });
    }
    for v in &inv.running_verifications {
        // 保留完整驗證工作 ID。
        out.push(HandoffShowItem {
            category: "runningVerifications".to_string(),
            id: v.job_id.clone(),
            text: format!(
                "验证 {} [{}]（名称：{}，资源组：{}）",
                v.job_id, v.status, v.name, v.resource
            ),
        });
    }
    for r in &inv.pending_reviews {
        // 保留完整評價請求 ID。
        out.push(HandoffShowItem {
            category: "pendingReviews".to_string(),
            id: r.request_id.clone(),
            text: format!("待评价成员「{}」（请求 {}）", r.member_name, r.request_id),
        });
    }
    for d in &inv.accepted_pending_deliveries {
        out.push(HandoffShowItem {
            category: "acceptedPendingDeliveries".to_string(),
            id: d.id.clone(),
            text: format!(
                "[{} / {}] {} — {}",
                d.source,
                d.state,
                d.id,
                truncate_chars(&d.summary, 120)
            ),
        });
    }
    out
}

/// 將過長的純文字行（僅限「二、交接说明」與「三、压缩摘要」，絕不套用於任務清單）在標點／空白或字元邊界軟換行，
/// 防止單行 4000 字造成整塊換頁浪費空間並擠掉摘要尾段。
fn wrap_plain_text_lines(text: &str, max_width: usize) -> Vec<String> {
    let width = max_width.max(64);
    let mut out = Vec::new();
    for raw_line in text.split('\n') {
        if raw_line.chars().count() <= width {
            out.push(raw_line.to_string());
            continue;
        }
        let chars: Vec<char> = raw_line.chars().collect();
        let mut start = 0usize;
        while start < chars.len() {
            let hard_end = (start + width).min(chars.len());
            if hard_end == chars.len() {
                out.push(chars[start..hard_end].iter().collect());
                break;
            }
            // 在後半段優先尋找合適的標點或空白斷點。
            let search_floor = start + width / 2;
            let break_at = (search_floor..hard_end)
                .rev()
                .find(|&idx| {
                    matches!(
                        chars[idx],
                        ' ' | '\t' | '。' | '；' | '，' | '、' | '.' | ';' | ',' | '!' | '？' | '?'
                    )
                })
                .map(|idx| idx + 1)
                .unwrap_or(hard_end);
            out.push(chars[start..break_at].iter().collect());
            start = break_at;
        }
    }
    out
}

/// 精確模擬將行序列排入 1..=`max_pages` 段，回傳 `(pages, overflowed, remaining_chars)`。
/// `remaining_chars` 為保證 `overflowed == false` 下，末頁與尚未使用的頁面合計可再寫入的保守字元預算。
fn layout_lines_exact(
    lines: &[String],
    normal_cap: usize,
    last_cap: usize,
    max_pages: usize,
) -> (Vec<String>, bool, usize) {
    let mut pages: Vec<String> = vec![String::new()];
    let mut overflowed = false;
    for line in lines {
        let line_len = line.chars().count();
        let page_count = pages.len();
        let limit = if page_count == max_pages {
            last_cap
        } else {
            normal_cap
        };
        let is_blank = line.is_empty();
        let fits_current = {
            let cur = pages.last().unwrap();
            if cur.is_empty() && is_blank {
                true
            } else {
                let sep = if cur.is_empty() { 0 } else { 1 };
                cur.chars().count() + sep + line_len <= limit
            }
        };
        if fits_current {
            let cur = pages.last_mut().unwrap();
            if cur.is_empty() && is_blank {
                continue;
            }
            if !cur.is_empty() {
                cur.push('\n');
            }
            cur.push_str(line);
        } else if page_count < max_pages {
            if is_blank {
                pages.push(String::new());
            } else {
                let next_limit = if page_count + 1 == max_pages {
                    last_cap
                } else {
                    normal_cap
                };
                if line_len <= next_limit {
                    pages.push(line.clone());
                } else {
                    overflowed = true;
                    break;
                }
            }
        } else {
            overflowed = true;
            break;
        }
    }

    while pages.len() > 1 && pages.last().is_some_and(|p| p.trim().is_empty()) {
        pages.pop();
    }

    // 確認最終末頁不超過 `last_cap`（若目前為第 1 或第 2 頁且超 `last_cap`，可往後移到下一頁）。
    if !overflowed {
        if let Some(last) = pages.last() {
            if last.chars().count() > last_cap {
                if pages.len() < max_pages {
                    // 前頁沿用一般容量。只把放得進末頁的行移過去，亦可留一頁只放末段簡報。
                    let overflow = pages.pop().unwrap();
                    let mut suffix = Vec::new();
                    let mut used = 0;
                    for line in overflow.rsplit('\n') {
                        let added = line.chars().count() + usize::from(!suffix.is_empty());
                        if used + added > last_cap {
                            break;
                        }
                        used += added;
                        suffix.push(line);
                    }
                    let prefix = overflow
                        .chars()
                        .count()
                        .saturating_sub(used + usize::from(!suffix.is_empty()));
                    pages.push(overflow.chars().take(prefix).collect());
                    pages.push(suffix.into_iter().rev().collect::<Vec<_>>().join("\n"));
                } else {
                    overflowed = true;
                }
            }
        }
    }

    let remaining = if overflowed {
        0
    } else {
        let k = pages.len();
        let last_used = pages.last().map(|p| p.chars().count()).unwrap_or(0);
        if k == max_pages {
            last_cap.saturating_sub(last_used)
        } else {
            let cur_rem = normal_cap.saturating_sub(last_used);
            let extra_full = (max_pages - 1 - k).saturating_mul(normal_cap);
            cur_rem.saturating_add(extra_full).saturating_add(last_cap)
        }
    };
    (pages, overflowed, remaining)
}

fn build_detail_sections_for_budget(
    categories: &[(&str, Vec<String>)],
    term_id: &str,
    shell: Shell,
    mut detail_budget: usize,
) -> Vec<String> {
    let server = shell.server_env();
    let mut detail_sections = Vec::new();
    for (title, lines) in categories {
        if lines.is_empty() {
            let empty_sec = format!("### {title}（0 项）");
            let cost = empty_sec.chars().count() + 2;
            if cost <= detail_budget {
                detail_budget -= cost;
                detail_sections.push(empty_sec);
            }
            continue;
        }
        let sec_header = format!("### {title}（{} 项）", lines.len());
        let overflow_notice = format!(
            "- …其余项目因交接包长度上限未全部列出，请执行 `{server} team handoff show --term {term_id}` 分页查看"
        );
        let min_needed = sec_header.chars().count() + overflow_notice.chars().count() + 4;
        if detail_budget < min_needed {
            let compact_only = format!(
                "### {title}（共 {} 项，已折合计数，请用 `team handoff show --term {term_id}` 分页查看）",
                lines.len()
            );
            let c_cost = compact_only.chars().count() + 2;
            if c_cost <= detail_budget {
                detail_budget -= c_cost;
                detail_sections.push(compact_only);
            }
            continue;
        }

        let mut kept = vec![sec_header];
        let mut used = kept[0].chars().count() + 2;
        let mut omitted = 0usize;
        for (idx, line) in lines.iter().enumerate() {
            let line_cost = line.chars().count() + 1;
            let remaining_after = lines.len() - idx - 1;
            let reserve_for_notice = if remaining_after > 0 {
                overflow_notice.chars().count() + 1
            } else {
                0
            };
            if used + line_cost + reserve_for_notice <= detail_budget {
                used += line_cost;
                kept.push(line.clone());
            } else {
                omitted = lines.len() - idx;
                break;
            }
        }
        if omitted > 0 {
            let tail_note = format!(
                "- …另有 {omitted} 项（共 {} 项），请执行 `{server} team handoff show --term {term_id}` 分页查看",
                lines.len()
            );
            used += tail_note.chars().count() + 1;
            kept.push(tail_note);
        }
        detail_budget = detail_budget.saturating_sub(used);
        detail_sections.push(kept.join("\n"));
    }
    detail_sections
}

fn assemble_handoff_lines(
    overview: &str,
    detail_sections: &[String],
    note_lines: &[String],
    summary_header: &str,
    summary_body_lines: &[String],
) -> Vec<String> {
    let mut lines: Vec<String> = Vec::new();
    for ln in overview.split('\n') {
        lines.push(ln.to_string());
    }
    for sec in detail_sections {
        lines.push(String::new());
        for ln in sec.split('\n') {
            lines.push(ln.to_string());
        }
    }
    lines.push(String::new());
    lines.push("## 二、交接说明（选填）".to_string());
    lines.extend(note_lines.iter().cloned());
    lines.push(String::new());
    for ln in summary_header.split('\n') {
        lines.push(ln.to_string());
    }
    if !summary_body_lines.is_empty() {
        lines.push(String::new());
        lines.extend(summary_body_lines.iter().cloned());
    }
    lines
}

/// 兩階段精確組裝分段交接包（每段 <= 8000 字元、整包 <= 3 段、不切斷任務 ID，
/// 且保證絕不無聲截斷或丟棄摘要尾段）。
pub(crate) fn render_handoff_segments(
    team_id: &str,
    team_name: &str,
    term_id: &str,
    direction: HandoffDirection,
    revision: u64,
    as_of_seq: i64,
    inv: &HandoffInventory,
    note: &str,
    summary: &HandoffCompactSummary,
    introduction: &str,
    shell: Shell,
) -> Vec<String> {
    const WAIT: &str = "本段内容不完整，请勿执行命令，回复“已收到”后等待下一段。\n";
    let header_for = |idx: usize, total: usize| {
        format!(
            "{}团队：{team_name} ({team_id}) | 任期：{term_id} | 方向：{} ({}) | 版本：r{revision} | 快照 seq={as_of_seq} | 分段：{idx}/{total}]\n{}",
            super::headers::HANDOFF_PREFIX,
            direction.label_zh(), direction.as_str(), if idx < total { WAIT } else { "" }
        )
    };
    let briefing = if introduction.is_empty() {
        String::new()
    } else {
        format!("\n\n{introduction}")
    };
    let footer = format!(
        "{briefing}\n\n---\n完整清单分页查询：`{} team handoff show --term {term_id}`\n确认收到本版本交接包后请执行：\n`{}`",
        shell.server_env(),
        accept_command_text(term_id, revision, shell)
    );
    let max_header_chars = header_for(1, MAX_SEGMENTS).chars().count() + 2;
    let footer_chars = footer.chars().count();
    let per_seg_cap = MAX_SEGMENT_CHARS.saturating_sub(max_header_chars);
    let last_seg_cap = per_seg_cap.saturating_sub(footer_chars);
    let total_body_cap = per_seg_cap
        .saturating_mul(MAX_SEGMENTS.saturating_sub(1))
        .saturating_add(last_seg_cap);

    let overview = format!(
        "## 一、数据库自动清单（事实来源，快照 seq={as_of_seq}）\n\
概览计数：未结束任务 {} 项（已完成 {} 项、已取消 {} 项）｜待批准与验收 {} 项｜运行中验证 {} 项｜未处理评价 {} 项｜未处理看守事故 {} 项｜已接受待送项 {} 项。",
        inv.tasks.len(),
        inv.completed_task_count,
        inv.cancelled_task_count,
        inv.pending_approvals.len(),
        inv.running_verifications.len(),
        inv.pending_reviews.len(),
        inv.watchdog_incidents.len(),
        inv.accepted_pending_deliveries.len(),
    );

    let clean_note = truncate_chars(&redact_sensitive_text(note.trim()), MAX_NOTE_CHARS);
    let note_lines = if clean_note.is_empty() {
        vec!["（未填写）".to_string()]
    } else {
        // 單行超長說明依 360 字元軟換行，避免整塊 4000 字跳頁造成大片浪費。
        wrap_plain_text_lines(&clean_note, 360)
    };

    let summary_meta = format_summary_meta_line(summary);
    let summary_header = format!(
        "## 三、最近一次压缩摘要（来源：{}；背景资料，以当前任务清单为准）\n状态：{summary_meta}",
        summary.source_label
    );
    let summary_omitted_hint = "〔因交接包长度上限已省略摘要正文，请用 `team handoff show` 查看〕";

    // 交接包內所有可操作識別碼（事故、驗證工作、評價請求、任務 attempt、待送項）一律保留完整 ID。
    let categories: Vec<(&str, Vec<String>)> = vec![
        (
            "待批准与待验收",
            inv.pending_approvals
                .iter()
                .map(|a| {
                    format!(
                        "- [{}] {} ({})：{}",
                        a.kind, a.member_name, a.ref_id, a.summary
                    )
                })
                .collect(),
        ),
        (
            "未处理看守事故",
            inv.watchdog_incidents
                .iter()
                .map(|i| {
                    let task_ref = i.task_code.as_deref().unwrap_or(&i.task_id);
                    let phase = i.outbox_phase.as_deref().unwrap_or("none");
                    format!(
                        "- 事故 {} | 任务 {} | attempt={} | 类型={} | 第 {} 次 | 投递={}",
                        i.incident_id, task_ref, i.attempt_id, i.kind, i.episode, phase
                    )
                })
                .collect(),
        ),
        (
            "任务与负责人",
            inv.tasks.iter().map(format_task_line).collect(),
        ),
        (
            "运行中验证",
            inv.running_verifications
                .iter()
                .map(|v| {
                    format!(
                        "- 验证 {} [{}] {}（资源组：{}）",
                        v.job_id, v.status, v.name, v.resource
                    )
                })
                .collect(),
        ),
        (
            "未处理评价",
            inv.pending_reviews
                .iter()
                .map(|r| format!("- 待评价「{}」（请求 {}）", r.member_name, r.request_id))
                .collect(),
        ),
        (
            "已接受待送项",
            inv.accepted_pending_deliveries
                .iter()
                .map(|d| format!("- [{} / {}] {} — {}", d.source, d.state, d.id, d.summary))
                .collect(),
        ),
    ];

    let has_available_summary = summary.status == CompactSummaryStatus::Available
        && summary
            .text
            .as_deref()
            .is_some_and(|t| !t.trim().is_empty());
    let summary_reserve = if has_available_summary { 1600 } else { 0 };
    let fixed_est = overview.chars().count()
        + note_lines
            .iter()
            .map(|l| l.chars().count() + 1)
            .sum::<usize>()
        + summary_header.chars().count()
        + summary_omitted_hint.chars().count()
        + 256;

    // 階段 A：實際試排「概覽 + 自動清單 + 人工說明 + 摘要標頭」，若溢出則收斂清單預算，直到 100% 裝得下。
    let mut detail_budget = total_body_cap
        .saturating_sub(fixed_est)
        .saturating_sub(summary_reserve);
    let mut detail_sections;
    let base_remaining;
    loop {
        detail_sections =
            build_detail_sections_for_budget(&categories, term_id, shell, detail_budget);
        let probe_lines = assemble_handoff_lines(
            &overview,
            &detail_sections,
            &note_lines,
            &summary_header,
            &[],
        );
        let (_pages, overflowed, rem) =
            layout_lines_exact(&probe_lines, per_seg_cap, last_seg_cap, MAX_SEGMENTS);
        if !overflowed {
            base_remaining = rem;
            break;
        }
        if detail_budget == 0 {
            detail_sections.clear();
            let minimal_lines =
                assemble_handoff_lines(&overview, &[], &note_lines, &summary_header, &[]);
            let (_, _, rem_min) =
                layout_lines_exact(&minimal_lines, per_seg_cap, last_seg_cap, MAX_SEGMENTS);
            base_remaining = rem_min;
            break;
        }
        detail_budget = detail_budget.saturating_sub(800);
    }

    // 階段 B：以階段 A 實際量測到的剩餘空間決定摘要正文長度；若軟換行微超則逐步收斂，
    // 確保摘要必為完整原文或「頭尾保留 + 〔摘要已截短〕」，空間不足時改放省略提示，絕不無聲刪字。
    let final_pages = if has_available_summary {
        let redacted = redact_sensitive_text(summary.text.as_deref().unwrap());
        let mut allowed = base_remaining.saturating_sub(64).min(MAX_SUMMARY_CHARS);
        let mut fitted_pages: Option<Vec<String>> = None;
        while allowed >= MIN_SUMMARY_BODY_CHARS {
            let (fitted, _) = finalize_summary_text(&redacted, allowed);
            let body_lines = wrap_plain_text_lines(&fitted, 320);
            let full_lines = assemble_handoff_lines(
                &overview,
                &detail_sections,
                &note_lines,
                &summary_header,
                &body_lines,
            );
            let (pages, overflowed, _) =
                layout_lines_exact(&full_lines, per_seg_cap, last_seg_cap, MAX_SEGMENTS);
            if !overflowed {
                fitted_pages = Some(pages);
                break;
            }
            if allowed <= MIN_SUMMARY_BODY_CHARS {
                break;
            }
            allowed = allowed
                .saturating_sub(256)
                .max(MIN_SUMMARY_BODY_CHARS.saturating_sub(1));
        }
        match fitted_pages {
            Some(pages) => pages,
            None => {
                let omitted_lines = assemble_handoff_lines(
                    &overview,
                    &detail_sections,
                    &note_lines,
                    &summary_header,
                    &[summary_omitted_hint.to_string()],
                );
                let (pages, overflowed, _) =
                    layout_lines_exact(&omitted_lines, per_seg_cap, last_seg_cap, MAX_SEGMENTS);
                if !overflowed {
                    pages
                } else {
                    // 極端情況：省略提示剛好超出末頁幾字，再收斂清單一次保底。
                    let smaller = build_detail_sections_for_budget(
                        &categories,
                        term_id,
                        shell,
                        detail_budget.saturating_sub(400),
                    );
                    let fallback = assemble_handoff_lines(
                        &overview,
                        &smaller,
                        &note_lines,
                        &summary_header,
                        &[summary_omitted_hint.to_string()],
                    );
                    layout_lines_exact(&fallback, per_seg_cap, last_seg_cap, MAX_SEGMENTS).0
                }
            }
        }
    } else {
        let lines = assemble_handoff_lines(
            &overview,
            &detail_sections,
            &note_lines,
            &summary_header,
            &[],
        );
        layout_lines_exact(&lines, per_seg_cap, last_seg_cap, MAX_SEGMENTS).0
    };

    let total = final_pages.len();
    final_pages
        .into_iter()
        .enumerate()
        .map(|(idx, body)| {
            let mut seg = format!("{}{}", header_for(idx + 1, total), body);
            if idx + 1 == total {
                seg.push_str(&footer);
            }
            debug_assert!(seg.chars().count() <= MAX_SEGMENT_CHARS);
            seg
        })
        .collect()
}

/// 步驟⑤凍結後由步驟⑥呼叫：於 blocking 執行緒讀取壓縮摘要，組裝並持久化不可變交接包快照。
pub(crate) async fn create_handoff_snapshot(
    state: &Arc<AppState>,
    req: CreateHandoffRequest,
) -> Result<HandoffPackage, HandoffError> {
    let summary = read_session_compact_summary(state, &req.source_session_id).await;
    let state_clone = Arc::clone(state);
    let at = now();
    tokio::task::spawn_blocking(move || {
        let live_approvals = collect_live_pending_approvals(&state_clone, &req.team_id)
            .map_err(HandoffError::from)?;
        create_handoff_snapshot_with_summary(&state_clone.store, req, summary, live_approvals, at)
    })
    .await
    .map_err(|err| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            format!("生成交接包中止：{err}"),
        )
    })?
}

/// 純同步版本：建立並持久化不可變交接包快照 `(termId, direction, revision, asOfSeq)`（供測試與無需重讀紀錄時直接呼叫）。
pub(crate) fn create_handoff_snapshot_with_summary(
    store: &Store,
    req: CreateHandoffRequest,
    raw_summary: CompactSummary,
    live_approvals: Vec<PendingApprovalItem>,
    at: u64,
) -> Result<HandoffPackage, HandoffError> {
    create_handoff_snapshot_with_briefing(
        store,
        req,
        raw_summary,
        live_approvals,
        "",
        Shell::Posix,
        at,
    )
}

pub(super) fn create_handoff_snapshot_with_briefing(
    store: &Store,
    req: CreateHandoffRequest,
    raw_summary: CompactSummary,
    live_approvals: Vec<PendingApprovalItem>,
    introduction: &str,
    shell: Shell,
    at: u64,
) -> Result<HandoffPackage, HandoffError> {
    if req.revision == 0 {
        return Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "交接包版本号必须大于 0",
        ));
    }
    let clean_note = truncate_chars(&redact_sensitive_text(req.note.trim()), MAX_NOTE_CHARS);
    // 摘要正文在存入快照前也統一遮蔽並限制在 4000 字元以內（截斷保留頭尾）。
    let (summary_text, summary_truncated) = match raw_summary.text.as_deref() {
        Some(t) if raw_summary.status == CompactSummaryStatus::Available => {
            let redacted = redact_sensitive_text(t);
            let (fitted, cut) = finalize_summary_text(&redacted, MAX_SUMMARY_CHARS);
            (Some(fitted), raw_summary.truncated || cut)
        }
        _ => (None, raw_summary.truncated),
    };
    let compact_summary = HandoffCompactSummary {
        source_session_id: req.source_session_id.clone(),
        source_label: req.direction.source_label_zh().to_string(),
        status: raw_summary.status,
        text: summary_text,
        at: raw_summary.at,
        uncovered_turns: raw_summary.uncovered_turns,
        count_exact: raw_summary.count_exact,
        truncated: summary_truncated,
    };

    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;

    // 不可變快照：同 (term_id, direction, revision) 若已存在則拒絕覆寫（直接回傳既有快照或衝突）。
    let existing: Option<String> = tx
        .query_row(
            "SELECT team_id FROM team_leader_handoffs WHERE term_id=?1 AND direction=?2 AND revision=?3",
            params![req.term_id, req.direction.as_str(), req.revision],
            |r| r.get(0),
        )
        .optional()?;
    if existing.is_some() {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "该版本的交接包快照已存在且不可修改",
        ));
    }

    let as_of_seq = req.as_of_seq;
    let (team_name, inventory) = collect_inventory(
        &tx,
        &req.team_id,
        live_approvals,
        req.accepted_pending_deliveries,
    )
    .map_err(HandoffError::from)?;
    let segments = render_handoff_segments(
        &req.team_id,
        &team_name,
        &req.term_id,
        req.direction,
        req.revision,
        as_of_seq,
        &inventory,
        &clean_note,
        &compact_summary,
        introduction,
        shell,
    );

    let summary_json = serde_json::to_string(&compact_summary).map_err(|e| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            e.to_string(),
        )
    })?;
    let snapshot_json = serde_json::to_string(&inventory).map_err(|e| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            e.to_string(),
        )
    })?;
    let segments_json = serde_json::to_string(&segments).map_err(|e| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            e.to_string(),
        )
    })?;

    tx.execute(
        "INSERT INTO team_leader_handoffs (
            term_id, direction, revision, team_id, as_of_seq,
            source_session_id, target_session_id, note,
            summary_json, snapshot_json, segments_json, created_at
         ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)",
        params![
            req.term_id,
            req.direction.as_str(),
            req.revision,
            req.team_id,
            as_of_seq,
            req.source_session_id,
            req.target_session_id,
            clean_note,
            summary_json,
            snapshot_json,
            segments_json,
            at,
        ],
    )?;

    // 絕不改寫⑤擁有的 `team_leader_terms.handoff_revision` 與 `checkpoint_seq`。
    tx.commit()?;
    Ok(HandoffPackage {
        team_id: req.team_id,
        term_id: req.term_id,
        direction: req.direction,
        revision: req.revision,
        as_of_seq,
        source_session_id: req.source_session_id,
        target_session_id: req.target_session_id,
        note: clean_note,
        compact_summary,
        inventory,
        segments,
        last_segment_delivered_at: None,
        accepted_at: None,
        accepted_by: None,
        created_at: at,
    })
}

/// 讀取指定任期（與可選方向／版本）的交接包快照；未指定時取該任期最新一筆。
pub(crate) fn load_handoff_package(
    db: &Connection,
    team_id: &str,
    term_id: &str,
    direction: Option<HandoffDirection>,
    revision: Option<u64>,
) -> Result<Option<HandoffPackage>, HandoffError> {
    let row = match (direction, revision) {
        (Some(dir), Some(rev)) => db
            .query_row(
                "SELECT term_id, direction, revision, team_id, as_of_seq,
                        source_session_id, target_session_id, note,
                        summary_json, snapshot_json, segments_json,
                        last_segment_delivered_at, accepted_at, accepted_by, created_at
                 FROM team_leader_handoffs
                 WHERE team_id=?1 AND term_id=?2 AND direction=?3 AND revision=?4",
                params![team_id, term_id, dir.as_str(), rev],
                decode_handoff_row,
            )
            .optional()?,
        (Some(dir), None) => db
            .query_row(
                "SELECT term_id, direction, revision, team_id, as_of_seq,
                        source_session_id, target_session_id, note,
                        summary_json, snapshot_json, segments_json,
                        last_segment_delivered_at, accepted_at, accepted_by, created_at
                 FROM team_leader_handoffs
                 WHERE team_id=?1 AND term_id=?2 AND direction=?3
                 ORDER BY revision DESC LIMIT 1",
                params![team_id, term_id, dir.as_str()],
                decode_handoff_row,
            )
            .optional()?,
        (None, Some(rev)) => db
            .query_row(
                "SELECT term_id, direction, revision, team_id, as_of_seq,
                        source_session_id, target_session_id, note,
                        summary_json, snapshot_json, segments_json,
                        last_segment_delivered_at, accepted_at, accepted_by, created_at
                 FROM team_leader_handoffs
                 WHERE team_id=?1 AND term_id=?2 AND revision=?3
                 ORDER BY created_at DESC LIMIT 1",
                params![team_id, term_id, rev],
                decode_handoff_row,
            )
            .optional()?,
        (None, None) => db
            .query_row(
                "SELECT term_id, direction, revision, team_id, as_of_seq,
                        source_session_id, target_session_id, note,
                        summary_json, snapshot_json, segments_json,
                        last_segment_delivered_at, accepted_at, accepted_by, created_at
                 FROM team_leader_handoffs
                 WHERE team_id=?1 AND term_id=?2
                 ORDER BY created_at DESC, revision DESC LIMIT 1",
                params![team_id, term_id],
                decode_handoff_row,
            )
            .optional()?,
    };
    Ok(row)
}

fn decode_handoff_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<HandoffPackage> {
    let dir_str: String = r.get(1)?;
    let direction = HandoffDirection::parse(&dir_str).unwrap_or(HandoffDirection::Outbound);
    let summary_json: String = r.get(8)?;
    let snapshot_json: String = r.get(9)?;
    let segments_json: String = r.get(10)?;
    let compact_summary: HandoffCompactSummary =
        serde_json::from_str(&summary_json).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(8, rusqlite::types::Type::Text, Box::new(e))
        })?;
    let inventory: HandoffInventory = serde_json::from_str(&snapshot_json).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(9, rusqlite::types::Type::Text, Box::new(e))
    })?;
    let segments: Vec<String> = serde_json::from_str(&segments_json).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(10, rusqlite::types::Type::Text, Box::new(e))
    })?;
    Ok(HandoffPackage {
        term_id: r.get(0)?,
        direction,
        revision: r.get(2)?,
        team_id: r.get(3)?,
        as_of_seq: r.get(4)?,
        source_session_id: r.get(5)?,
        target_session_id: r.get(6)?,
        note: r.get(7)?,
        compact_summary,
        inventory,
        segments,
        last_segment_delivered_at: r.get(11)?,
        accepted_at: r.get(12)?,
        accepted_by: r.get(13)?,
        created_at: r.get(14)?,
    })
}

/// 記錄交接包末段已送達收據（由步驟⑤／⑥於末段入列送達回呼時呼叫）。
#[cfg(test)]
pub(crate) fn mark_last_segment_delivered(
    store: &Store,
    term_id: &str,
    direction: HandoffDirection,
    revision: u64,
    queue_id: &str,
    at: u64,
) -> Result<bool, HandoffError> {
    let db = store.0.lock().unwrap();
    mark_last_segment_delivered_in(&db, term_id, direction, revision, queue_id, at)
}

pub(super) fn mark_last_segment_delivered_in(
    db: &Connection,
    term_id: &str,
    direction: HandoffDirection,
    revision: u64,
    queue_id: &str,
    at: u64,
) -> Result<bool, HandoffError> {
    let updated = db.execute(
        "UPDATE team_leader_handoffs
         SET last_segment_delivered_at = COALESCE(last_segment_delivered_at, ?4),
             last_segment_queue_id = COALESCE(last_segment_queue_id, ?5)
         WHERE term_id=?1 AND direction=?2 AND revision=?3",
        params![term_id, direction.as_str(), revision, at, queue_id],
    )?;
    Ok(updated > 0)
}

/// 查詢交接包快照之後的新事件增量（`seq > after_seq`，支援分頁）。
pub(crate) fn load_handoff_delta(
    store: &Store,
    team_id: &str,
    after_seq: i64,
    limit: usize,
) -> Result<Vec<HandoffDeltaItem>, HandoffError> {
    let db = store.0.lock().unwrap();
    let (items, _, _) = load_handoff_delta_page_conn(&db, team_id, after_seq, after_seq, limit)?;
    Ok(items)
}

/// 分頁查詢 `seq > max(as_of_seq, after_seq)` 的增量事件，並回傳 `(本頁項目, 快照後總數, 是否還有更多)`。
fn load_handoff_delta_page_conn(
    db: &Connection,
    team_id: &str,
    as_of_seq: i64,
    after_seq: i64,
    limit: usize,
) -> Result<(Vec<HandoffDeltaItem>, usize, bool), HandoffError> {
    let floor_seq = as_of_seq.max(after_seq);
    let total: usize = db.query_row(
        "SELECT COUNT(*) FROM team_events WHERE team_id=?1 AND seq > ?2",
        params![team_id, as_of_seq],
        |r| r.get(0),
    )?;
    let fetch_limit = limit.saturating_add(1) as i64;
    let mut stmt = db.prepare(
        "SELECT seq, kind, session_id, task_id, payload_json, created_at
         FROM team_events
         WHERE team_id=?1 AND seq > ?2
         ORDER BY seq ASC
         LIMIT ?3",
    )?;
    let mut rows = stmt
        .query_map(params![team_id, floor_seq, fetch_limit], |r| {
            let payload_str: String = r.get(4)?;
            let payload: Value = serde_json::from_str(&payload_str).unwrap_or(Value::Null);
            let raw_text = payload
                .get("summary")
                .and_then(Value::as_str)
                .or_else(|| payload.get("text").and_then(Value::as_str))
                .unwrap_or("");
            Ok(HandoffDeltaItem {
                seq: r.get(0)?,
                kind: r.get(1)?,
                session_id: r.get(2)?,
                task_id: r.get(3)?,
                summary: truncate_chars(&redact_sensitive_text(raw_text), 200),
                created_at: r.get(5)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let has_more = rows.len() > limit;
    if has_more {
        rows.truncate(limit);
    }
    Ok((rows, total, has_more))
}

/// 渲染快照後增量變動補充文字（`seq > asOfSeq`），供步驟⑥或 `team handoff show` 呈現。
pub(crate) fn format_handoff_delta_text(
    as_of_seq: i64,
    delta: &[HandoffDeltaItem],
    total: usize,
    has_more: bool,
    next_cursor: Option<&str>,
    term_id: Option<&str>,
    shell: Shell,
) -> String {
    if total == 0 && delta.is_empty() {
        return format!("快照 seq={as_of_seq} 之后暂无新增变动。");
    }
    let mut lines = vec![format!(
        "快照 seq={as_of_seq} 之后的新增变动（本页 {} 条 / 共 {} 条）：",
        delta.len(),
        total
    )];
    for item in delta {
        lines.push(format!(
            "- [seq={} | {}] {}",
            item.seq, item.kind, item.summary
        ));
    }
    if has_more {
        if let (Some(term), Some(cur)) = (term_id, next_cursor) {
            lines.push(format!(
                "更多增量：`{} team handoff show --term {term} --cursor {cur}`",
                shell.server_env()
            ));
        } else {
            lines.push("（仍有更多增量变动）".to_string());
        }
    }
    lines.join("\n")
}

// ============================================================================
// 2. 交接說明草稿（writing / ready / failed，防永久卡 writing）
// ============================================================================

/// 取得團隊摘要用的目前草稿狀態（供 `leadership::effective_leader` 填充 `leader_handoff_draft`，不含正文）。
pub(crate) fn current_draft_summary(
    db: &Connection,
    team_id: &str,
    view: &leadership::View,
) -> Result<Option<DraftSummary>> {
    let (direction, term_id): (HandoffDirection, Option<&str>) = match &view.leader_vacation {
        Some(vac) if matches!(vac.phase.as_str(), "active" | "returning") => {
            (HandoffDirection::Inbound, Some(vac.id.as_str()))
        }
        None => (HandoffDirection::Outbound, None),
        // 去程交接中（handingOver）：仍可呈現對應去程草稿摘要。
        Some(_) => (HandoffDirection::Outbound, None),
    };
    let row = db
        .query_row(
            "SELECT draft_id, direction, term_id, epoch, state, revision, updated_at, error, delivered_at, expires_at
             FROM team_leader_handoff_drafts
             WHERE team_id=?1 AND direction=?2",
            params![team_id, direction.as_str()],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get::<_, u64>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, u64>(5)?,
                    r.get::<_, u64>(6)?,
                    r.get::<_, Option<String>>(7)?,
                    r.get::<_, Option<u64>>(8)?,
                    r.get::<_, Option<u64>>(9)?,
                ))
            },
        )
        .optional()?;
    let Some((
        id,
        dir_s,
        row_term,
        row_epoch,
        state_s,
        revision,
        updated_at,
        error,
        delivered_at,
        expires_at,
    )) = row
    else {
        return Ok(None);
    };
    if direction == HandoffDirection::Inbound {
        if row_term.as_deref() != term_id {
            return Ok(None);
        }
    } else if row_epoch != view.leadership_epoch {
        return Ok(None);
    }
    let mut state = DraftState::parse(&state_s).unwrap_or(DraftState::Ready);
    let mut err_out = error;
    // 唯讀投影與 GET current 對齊：尚未送進 CLI 且超過 120s 派送期限時投影為 failed；
    // 已送進 CLI（delivered_at.is_some()）則維持 writing。
    if state == DraftState::Writing
        && delivered_at.is_none()
        && expires_at.is_some_and(|exp| now() >= exp)
    {
        state = DraftState::Failed;
        err_out = Some("撰写交接说明的请求已超时，请重试或手动填写".to_string());
    }
    Ok(Some(DraftSummary {
        id,
        direction: HandoffDirection::parse(&dir_s).unwrap_or(direction),
        state,
        revision,
        updated_at,
        error: err_out,
    }))
}

/// 在凍結交易內鎖定已核對的說明；定時銷假讀同一席位最後保存的回程草稿。
pub(super) fn note_to_freeze(
    db: &Connection,
    transfer: &leadership::handover::Transfer,
    id: Option<&str>,
    revision: Option<u64>,
    scheduled: bool,
) -> Result<String, HandoffError> {
    let draft = load_draft_row(db, &transfer.team_id, transfer.direction)?.filter(|row| {
        row.epoch == transfer.epoch
            && row.author_session_id == transfer.source
            && row.term_id.as_deref()
                == (transfer.direction == HandoffDirection::Inbound)
                    .then_some(transfer.term_id.as_str())
    });
    if scheduled {
        return Ok(draft.map(|row| row.text).unwrap_or_default());
    }
    match (id, revision) {
        (None, None) => Ok(String::new()),
        (Some(id), Some(revision)) => draft
            .filter(|row| {
                row.draft_id == id && row.revision == revision && !row.is_active_writing(now())
            })
            .map(|row| row.text)
            .ok_or_else(|| {
                HandoffError::new(
                    StatusCode::CONFLICT,
                    "stale_revision",
                    "交接内容已变化，请刷新后重试",
                )
            }),
        _ => Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "draft_not_found",
            "请同时指定交接说明及其版本",
        )),
    }
}

fn load_draft_row(
    db: &Connection,
    team_id: &str,
    direction: HandoffDirection,
) -> rusqlite::Result<Option<DraftRow>> {
    db.query_row(
        "SELECT draft_id, team_id, direction, term_id, author_session_id, epoch,
                state, revision, text, error, prompt_queue_id, delivered_at, expires_at, created_at, updated_at
         FROM team_leader_handoff_drafts
         WHERE team_id=?1 AND direction=?2",
        params![team_id, direction.as_str()],
        decode_draft_row,
    )
    .optional()
}

fn load_draft_by_id(db: &Connection, draft_id: &str) -> rusqlite::Result<Option<DraftRow>> {
    db.query_row(
        "SELECT draft_id, team_id, direction, term_id, author_session_id, epoch,
                state, revision, text, error, prompt_queue_id, delivered_at, expires_at, created_at, updated_at
         FROM team_leader_handoff_drafts
         WHERE draft_id=?1",
        [draft_id],
        decode_draft_row,
    )
    .optional()
}

#[derive(Clone, Debug)]
struct DraftRow {
    draft_id: String,
    team_id: String,
    direction: HandoffDirection,
    term_id: Option<String>,
    author_session_id: String,
    epoch: u64,
    state: DraftState,
    revision: u64,
    text: String,
    error: Option<String>,
    prompt_queue_id: Option<String>,
    /// 固定提示送進 CLI 的時間；為 `None` 表示尚未接手（套用 `expires_at` 120s 派送期限），
    /// 一旦寫入即解除 120s 期限，改依真實回合狀態判失敗。
    delivered_at: Option<u64>,
    expires_at: Option<u64>,
    #[allow(dead_code)]
    created_at: u64,
    updated_at: u64,
}

impl DraftRow {
    fn into_public(self) -> HandoffDraft {
        HandoffDraft {
            id: self.draft_id,
            direction: self.direction,
            term_id: self.term_id,
            state: self.state,
            revision: self.revision,
            text: self.text,
            updated_at: self.updated_at,
            error: self.error,
        }
    }

    /// 此 `writing` 草稿是否因「提示尚未送進 CLI 且已超過 120 秒派送期限」而逾期。
    fn is_undelivered_expired(&self, at: u64) -> bool {
        self.state == DraftState::Writing
            && self.delivered_at.is_none()
            && self.expires_at.is_some_and(|exp| at >= exp)
    }

    /// 此草稿目前是否仍屬有效撰寫中（已送進 CLI 永遠算撰寫中，未送出則於期限內算撰寫中）。
    fn is_active_writing(&self, at: u64) -> bool {
        self.state == DraftState::Writing && !self.is_undelivered_expired(at)
    }
}

fn decode_draft_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<DraftRow> {
    let dir_s: String = r.get(2)?;
    let state_s: String = r.get(6)?;
    Ok(DraftRow {
        draft_id: r.get(0)?,
        team_id: r.get(1)?,
        direction: HandoffDirection::parse(&dir_s).unwrap_or(HandoffDirection::Outbound),
        term_id: r.get(3)?,
        author_session_id: r.get(4)?,
        epoch: r.get(5)?,
        state: DraftState::parse(&state_s).unwrap_or(DraftState::Ready),
        revision: r.get(7)?,
        text: r.get(8)?,
        error: r.get(9)?,
        prompt_queue_id: r.get(10)?,
        delivered_at: r.get(11)?,
        expires_at: r.get(12)?,
        created_at: r.get(13)?,
        updated_at: r.get(14)?,
    })
}

fn check_draft_request_idempotent<T: serde::de::DeserializeOwned>(
    db: &Connection,
    team_id: &str,
    request_id: &str,
    fingerprint: &str,
) -> Result<Option<T>, HandoffError> {
    if request_id.trim().is_empty() || request_id.len() > 200 {
        return Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "请求编号格式有误",
        ));
    }
    if db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_leave_receipts WHERE team_id=?1 AND request_id=?2)",params![team_id,request_id],|r|r.get::<_,bool>(0))? {
        return Err(HandoffError::new(StatusCode::CONFLICT,"request_conflict","同一请求的内容已变化，请重新操作"));
    }
    let existing: Option<(String, String)> = db
        .query_row(
            "SELECT fingerprint, response_json FROM team_leader_handoff_draft_requests
             WHERE team_id=?1 AND request_id=?2",
            params![team_id, request_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some((saved_fp, saved_json)) = existing else {
        return Ok(None);
    };
    if saved_fp != fingerprint {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "request_conflict",
            "同一请求的内容已变化，请重新操作",
        ));
    }
    let parsed: T = serde_json::from_str(&saved_json).map_err(|e| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            e.to_string(),
        )
    })?;
    Ok(Some(parsed))
}

fn save_draft_request_receipt<T: Serialize>(
    db: &Connection,
    team_id: &str,
    request_id: &str,
    fingerprint: &str,
    response: &T,
    at: u64,
) -> Result<(), HandoffError> {
    if request_id.trim().is_empty() {
        return Ok(());
    }
    let json_text = serde_json::to_string(response).map_err(|e| {
        HandoffError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            e.to_string(),
        )
    })?;
    db.execute(
        "INSERT OR REPLACE INTO team_leader_handoff_draft_requests
         (team_id, request_id, fingerprint, response_json, created_at)
         VALUES (?1,?2,?3,?4,?5)",
        params![team_id, request_id, fingerprint, json_text, at],
    )?;
    Ok(())
}

/// 草稿前置核對；正式寫入也會在持有輸入控制權時重驗。
fn verify_draft_input_control(
    sessions: &Manager,
    session_id: &str,
    auth: &DraftInputAuth,
) -> Result<(), HandoffError> {
    if auth.credential_id.trim().is_empty() {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "control_required",
            "请先取得本设备的输入权",
        ));
    }
    if let Some(rt) = running_runtime(sessions, session_id) {
        rt.verify_team_leader_input(LeaderInputAuth {
            credential_id: &auth.credential_id,
            page: auth.page.as_deref(),
            owner_key: auth.owner_key.as_deref(),
            freshly_woken: false,
        })
        .map_err(|denial| HandoffError::from(anyhow::Error::new(denial)))?;
    }
    Ok(())
}

fn validate_draft_context(
    db: &Connection,
    team_id: &str,
    direction: HandoffDirection,
    term_id: Option<&str>,
    expected_epoch: u64,
) -> Result<(leadership::View, leadership::Route), HandoffError> {
    let status: Option<String> = db
        .query_row("SELECT status FROM teams WHERE id=?1", [team_id], |r| {
            r.get(0)
        })
        .optional()?;
    match status.as_deref() {
        None => {
            return Err(HandoffError::new(
                StatusCode::NOT_FOUND,
                "leave_not_found",
                "团队不存在",
            ))
        }
        Some("archived") => {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "archived",
                "团队已归档",
            ))
        }
        _ => {}
    }

    let view = leadership::effective_leader(db, team_id).map_err(HandoffError::from)?;
    if view.leadership_epoch != expected_epoch {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "交接内容已变化，请刷新后重试",
        ));
    }
    if view.is_frozen() {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "leave_in_progress",
            "已有交接正在进行",
        ));
    }

    match direction {
        HandoffDirection::Outbound => {
            if view.leader_vacation.is_some() {
                return Err(HandoffError::new(
                    StatusCode::CONFLICT,
                    "leave_in_progress",
                    "已有交接正在进行",
                ));
            }
        }
        HandoffDirection::Inbound => {
            let Some(vac) = view.leader_vacation.as_ref() else {
                return Err(HandoffError::new(
                    StatusCode::NOT_FOUND,
                    "leave_not_found",
                    "当前没有进行中的统筹休假",
                ));
            };
            if vac.phase != "active" {
                return Err(HandoffError::new(
                    StatusCode::CONFLICT,
                    "leave_in_progress",
                    "已有交接正在进行",
                ));
            }
            if term_id != Some(vac.id.as_str()) {
                return Err(HandoffError::new(
                    StatusCode::CONFLICT,
                    "stale_revision",
                    "交接内容已变化，请刷新后重试",
                ));
            }
        }
    }

    let route = view.route(team_id).ok_or_else(|| {
        HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "当前没有可写的当值统筹",
        )
    })?;
    Ok((view, route))
}

/// 對應 `POST L/drafts/generate`：「请统筹撰写交接说明」。
/// 只在當值統籌空閒且額度未耗盡時受理；一次交易建立 draftId、標記 `writing` 並只入列一份固定提示。
pub(crate) fn generate_draft(
    state: &AppState,
    team_id: &str,
    req: GenerateDraftRequest,
) -> Result<GenerateDraftResult, HandoffError> {
    generate_draft_with(
        &state.sessions,
        &state.store,
        &state.quota,
        team_id,
        req,
        now(),
    )
}

pub(crate) fn generate_draft_with(
    sessions: &Manager,
    store: &Store,
    quota_state: &crate::quota::Quota,
    team_id: &str,
    req: GenerateDraftRequest,
    at: u64,
) -> Result<GenerateDraftResult, HandoffError> {
    let fp = fingerprint_of(&[
        "generate",
        team_id,
        req.direction.as_str(),
        req.term_id.as_deref().unwrap_or(""),
        &req.expected_epoch.to_string(),
        &req.expected_draft_revision
            .map(|r| r.to_string())
            .unwrap_or_default(),
    ]);

    // 先檢查是否為重送請求。
    {
        let db = store.0.lock().unwrap();
        if let Some(prev) = check_draft_request_idempotent::<GenerateDraftResult>(
            &db,
            team_id,
            &req.request_id,
            &fp,
        )? {
            return Ok(prev);
        }
    }

    // 確認目標當值統籌並於服務層強制檢核裝置輸入權。
    let (view, route) = {
        let db = store.0.lock().unwrap();
        validate_draft_context(
            &db,
            team_id,
            req.direction,
            req.term_id.as_deref(),
            req.expected_epoch,
        )?
    };
    verify_draft_input_control(sessions, &route.session_id, &req.auth)?;

    // 檢查當值統籌額度：已知額度用盡時直接回 409 quota_exhausted，不啟動 CLI。
    if let Some(info) = current_info(sessions, store, &route.session_id) {
        let exhausted = quota_state.exhausted(at);
        if quota::MemberQuota::of(&exhausted, &info.agent).is_some() {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "quota_exhausted",
                "当前额度不足，可手动填写或留空",
            ));
        }
    }

    let auth = LeaderInputAuth {
        credential_id: &req.auth.credential_id,
        page: req.auth.page.as_deref(),
        owner_key: req.auth.owner_key.as_deref(),
        freshly_woken: false,
    };
    let check_key = format!("draft:{}", req.request_id);
    leadership::handover::check_idle(
        sessions,
        store,
        leadership::handover::Request {
            team_id,
            request_id: &check_key,
            fingerprint: &fp,
            epoch: req.expected_epoch,
            direction: req.direction,
            term_id: req.term_id.as_deref(),
            revision: view.leader_vacation.as_ref().map(|v| v.revision),
            until: None,
        },
        leadership::handover::Control::Device(auth),
    )
    .map_err(HandoffError::from)?;
    // 以 try_lock 取得團隊寫鎖，拿不到立刻回忙碌，不阻塞等其他操作。
    let locks = team_locks(team_id);
    let _slow = match locks.slow.try_lock() {
        Ok(guard) => guard,
        Err(TryLockError::Poisoned(error)) => error.into_inner(),
        Err(TryLockError::WouldBlock) => {
            return Err(HandoffError::busy(
                req.direction,
                vec![LeaderBlocker {
                    code: "unknown".into(),
                    session_id: route.session_id.clone(),
                    text: "尚未确认会话空闲".into(),
                }],
            ))
        }
    };
    let _write = match locks.write.try_lock() {
        Ok(guard) => guard,
        Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(TryLockError::WouldBlock) => {
            return Err(HandoffError::busy(
                req.direction,
                vec![LeaderBlocker {
                    code: "unknown".to_string(),
                    session_id: route.session_id.clone(),
                    text: "尚未确认会话空闲".to_string(),
                }],
            ));
        }
    };

    if let Some(previous) = check_draft_request_idempotent::<GenerateDraftResult>(
        &store.0.lock().unwrap(),
        team_id,
        &req.request_id,
        &fp,
    )? {
        return Ok(previous);
    }
    // 取得當值會話執行期並核對空閒阻擋。
    let runtime = running_runtime(sessions, &route.session_id);
    let prev_draft = {
        let db = store.0.lock().unwrap();
        load_draft_row(&db, team_id, req.direction)?
    };
    let same_scope_prev = prev_draft.filter(|d| {
        if req.direction == HandoffDirection::Inbound {
            d.term_id.as_deref() == req.term_id.as_deref()
        } else {
            d.epoch == req.expected_epoch
        }
    });
    // 已送進 CLI（delivered_at.is_some()）永遠算 writing；未送出且已超過 120s 派送期限則須先撤回舊提示再重產。
    let expired_undelivered_prev = same_scope_prev
        .as_ref()
        .filter(|d| d.is_undelivered_expired(at));
    if let Some(expected_rev) = req.expected_draft_revision {
        let current_rev = same_scope_prev.as_ref().map(|d| d.revision).unwrap_or(0);
        if current_rev != expected_rev {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接内容已变化，请刷新后重试",
            ));
        }
    }

    let runtime = runtime.ok_or_else(|| {
        HandoffError::busy(
            req.direction,
            vec![LeaderBlocker {
                code: "unknown".to_string(),
                session_id: route.session_id.clone(),
                text: "尚未确认会话空闲".to_string(),
            }],
        )
    })?;

    // 在佇列鎖（try_lock）與 SQLite 同一交易中：
    // 若有已過期未送出的舊提示，先撤回舊提示避免佇列同時存在兩份；
    // 接著建立新 draftId、標記 writing（保留先前人工文字）、入列單一固定提示。
    let draft_id = Uuid::new_v4().to_string();
    let prev_rev = same_scope_prev.as_ref().map(|d| d.revision).unwrap_or(0);
    let next_rev = prev_rev + 1;
    let preserved_text = same_scope_prev
        .as_ref()
        .map(|d| d.text.clone())
        .unwrap_or_default();
    let shell = shell_of_agent(&runtime.info.lock().unwrap().agent);
    let prompt_text = draft_prompt_text(&draft_id, next_rev, shell);
    let expires_at = at.saturating_add(DRAFT_PROMPT_TIMEOUT_MS);
    let notice = TeamNoticeDelivery {
        team_id: team_id.to_string(),
        payload: json!({
            "leaderHandoffDraft": true,
            "draftId": draft_id,
            "direction": req.direction.as_str(),
            "revision": next_rev,
        }),
    };
    let result = GenerateDraftResult {
        draft_id: draft_id.clone(),
        state: DraftState::Writing,
        revision: next_rev,
    };

    runtime
        .try_team_handoff(|| {
            runtime.with_handover_control(Some(auth), || -> Result<(), HandoffError> {
                let mut codes = leadership::handover::runtime_blockers(sessions, &runtime, now());
                let mut q = match runtime.queue.try_lock() {
                    Ok(guard) => guard,
                    Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
                    Err(TryLockError::WouldBlock) => {
                        return Err(HandoffError::busy(
                            req.direction,
                            vec![LeaderBlocker {
                                code: "sending".to_string(),
                                session_id: route.session_id.clone(),
                                text: "消息正在发送".to_string(),
                            }],
                        ));
                    }
                };
                leadership::handover::queue_blockers(&q, at, &mut codes);
                let approvals = runtime.approvals.lock().unwrap();
                if approvals.iter().any(|approval| approval.open()) {
                    leadership::handover::add(&mut codes, "approval");
                }
                if !codes.is_empty() {
                    return Err(leadership::handover::busy(
                        req.direction,
                        &route.session_id,
                        &codes,
                    )
                    .into());
                }
                // 若存在已過期且尚未送出的舊提示，先從佇列移除舊項（絕不同時存在兩份提示）。
                if let Some(old_qid) =
                    expired_undelivered_prev.and_then(|d| d.prompt_queue_id.as_deref())
                {
                    let removable = q
                        .items()
                        .iter()
                        .find(|item| item.id == old_qid)
                        .is_some_and(|item| {
                            matches!(item.state, Delivery::Pending | Delivery::Failed)
                        });
                    if removable {
                        let _ = q.remove(old_qid);
                    }
                }
                let origins = [crate::message_origin::QueuedOrigin::tapcode(
                    crate::message_origin::TapCodeKind::Handoff,
                )];
                q.push_to_leader_with_origins(
                    &[prompt_text],
                    at,
                    QueueOrigin::Team {
                        kind: TeamKind::Notice,
                    },
                    Some((0, notice)),
                    Some(&origins),
                    &route,
                    |tx, added| {
                        // 交易內重驗上下文與冪等。
                        validate_draft_context(
                            tx,
                            team_id,
                            req.direction,
                            req.term_id.as_deref(),
                            req.expected_epoch,
                        )?;
                        if let Some(prev) = check_draft_request_idempotent::<GenerateDraftResult>(
                            tx,
                            team_id,
                            &req.request_id,
                            &fp,
                        )? {
                            anyhow::bail!("交接草稿请求已受理：{}", prev.draft_id);
                        }
                        leadership::handover::durable_blockers(
                            tx,
                            team_id,
                            &route.session_id,
                            req.expected_epoch,
                            &mut codes,
                        )?;
                        if !codes.is_empty() {
                            return Err(leadership::handover::busy(
                                req.direction,
                                &route.session_id,
                                &codes,
                            ));
                        }
                        let prompt_queue_id = added.first().map(|item| item.id.as_str());
                        tx.execute(
                    "DELETE FROM team_leader_handoff_drafts WHERE team_id=?1 AND direction=?2",
                    params![team_id, req.direction.as_str()],
                )?;
                        tx.execute(
                            "INSERT INTO team_leader_handoff_drafts (
                        draft_id, team_id, direction, term_id, author_session_id, epoch,
                        state, revision, text, error, prompt_queue_id, request_id,
                        request_fingerprint, delivered_at, expires_at, created_at, updated_at
                     ) VALUES (?1,?2,?3,?4,?5,?6,'writing',?7,?8,NULL,?9,?10,?11,NULL,?12,?13,?13)",
                            params![
                                draft_id,
                                team_id,
                                req.direction.as_str(),
                                req.term_id,
                                route.session_id,
                                req.expected_epoch,
                                next_rev,
                                preserved_text,
                                prompt_queue_id,
                                req.request_id,
                                fp,
                                expires_at,
                                at,
                            ],
                        )?;
                        save_draft_request_receipt(tx, team_id, &req.request_id, &fp, &result, at)?;
                        insert_event(
                            tx,
                            team_id,
                            "leader_handoff_draft_updated",
                            Some(&route.session_id),
                            None,
                            json!({
                                "termId": req.term_id,
                                "draftId": draft_id,
                                "direction": req.direction.as_str(),
                                "epoch": req.expected_epoch,
                                "revision": next_rev,
                                "state": "writing",
                                "text": "已请求当值统筹撰写交接说明",
                            }),
                        )?;
                        Ok(())
                    },
                )
                .map_err(HandoffError::from)?;
                Ok(())
            })
        })
        .ok_or_else(|| {
            HandoffError::busy(
                req.direction,
                vec![LeaderBlocker {
                    code: "sending".into(),
                    session_id: route.session_id.clone(),
                    text: "消息正在发送".into(),
                }],
            )
        })?
        .map_err(|e| HandoffError::from(anyhow::Error::new(e)))??;

    bump_revision();
    runtime.touch();
    sessions.changed.notify_waiters();
    Ok(result)
}

/// 記錄草稿撰寫提示已實際送進 CLI，同步寫入 `delivered_at` 並清除 120 秒派送期限。
/// 之後僅依真實回合狀態（本輪結束未寫回、中斷、退出、額度耗盡）判失敗。
pub(crate) fn mark_draft_prompt_delivered(
    store: &Store,
    team_id: &str,
    draft_id: &str,
    at: u64,
) -> Result<bool, HandoffError> {
    let db = store.0.lock().unwrap();
    let updated = db.execute(
        "UPDATE team_leader_handoff_drafts
         SET delivered_at = COALESCE(delivered_at, ?3),
             expires_at = NULL,
             updated_at = MAX(updated_at, ?3)
         WHERE team_id=?1 AND draft_id=?2 AND state='writing'",
        params![team_id, draft_id, at],
    )?;
    Ok(updated > 0)
}

fn draft_prompt_sending(db: &Connection, draft: &DraftRow) -> rusqlite::Result<bool> {
    db.query_row("SELECT EXISTS(SELECT 1 FROM session_queues q,json_each(q.data) item WHERE q.id=?1 AND json_extract(item.value,'$.id')=?2 AND json_extract(item.value,'$.state')='sending')",params![draft.author_session_id,draft.prompt_queue_id],|r|r.get(0))
}

/// 對應 `GET L/drafts/current?direction=...`。
pub(crate) fn get_current_draft(
    store: &Store,
    team_id: &str,
    direction: HandoffDirection,
    term_id: Option<&str>,
    at: u64,
) -> Result<Option<HandoffDraft>, HandoffError> {
    let mut db = store.0.lock().unwrap();
    let view = leadership::effective_leader(&db, team_id).map_err(HandoffError::from)?;
    let Some(mut row) = load_draft_row(&db, team_id, direction)? else {
        return Ok(None);
    };
    let matches_scope = match direction {
        HandoffDirection::Outbound => row.epoch == view.leadership_epoch,
        HandoffDirection::Inbound => {
            let expected_term =
                term_id.or_else(|| view.leader_vacation.as_ref().map(|vac| vac.id.as_str()));
            expected_term.is_some() && row.term_id.as_deref() == expected_term
        }
    };
    if !matches_scope {
        return Ok(None);
    }
    // 只對「尚未送進 CLI（delivered_at IS NULL）」且已超過 120 秒派送期限的 writing 標為 failed；
    // 已送進 CLI 撰寫中的草稿絕不因超過 120 秒而被判失敗。
    if row.is_undelivered_expired(at) && !draft_prompt_sending(&db, &row)? {
        let tx = db.transaction()?;
        let next_rev = row.revision + 1;
        let reason = "撰写交接说明的请求已超时，请重试或手动填写";
        tx.execute(
            "UPDATE team_leader_handoff_drafts
             SET state='failed', error=?2, revision=?3, expires_at=NULL, updated_at=?4
             WHERE draft_id=?1 AND state='writing' AND delivered_at IS NULL",
            params![row.draft_id, reason, next_rev, at],
        )?;
        insert_event(
            &tx,
            team_id,
            "leader_handoff_draft_updated",
            Some(&row.author_session_id),
            None,
            json!({
                "termId": row.term_id,
                "draftId": row.draft_id,
                "direction": row.direction.as_str(),
                "epoch": row.epoch,
                "revision": next_rev,
                "state": "failed",
                "reason": reason,
            }),
        )?;
        tx.commit()?;
        row.state = DraftState::Failed;
        row.error = Some(reason.to_string());
        row.revision = next_rev;
        row.updated_at = at;
        drop(db);
        bump_revision();
    }
    Ok(Some(row.into_public()))
}

/// 對應 `PUT L/drafts/current`：手填、編輯或清空，不喚醒 CLI，並於服務層強制核對當值輸入權。
pub(crate) fn put_current_draft(
    state: &AppState,
    team_id: &str,
    req: PutDraftRequest,
) -> Result<HandoffDraft, HandoffError> {
    put_current_draft_impl(&state.sessions, &state.store, team_id, req, now(), true)
}

#[cfg(test)]
fn put_current_draft_with(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    req: PutDraftRequest,
    at: u64,
) -> Result<HandoffDraft, HandoffError> {
    put_current_draft_impl(sessions, store, team_id, req, at, false)
}

fn put_current_draft_impl(
    sessions: &Manager,
    store: &Store,
    team_id: &str,
    req: PutDraftRequest,
    at: u64,
    require_controller: bool,
) -> Result<HandoffDraft, HandoffError> {
    if req.text.chars().count() > MAX_NOTE_CHARS {
        return Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            format!("交接说明最多 {MAX_NOTE_CHARS} 字"),
        ));
    }
    let fp = fingerprint_of(&[
        "put",
        team_id,
        req.direction.as_str(),
        req.term_id.as_deref().unwrap_or(""),
        &req.expected_epoch.to_string(),
        &req.expected_draft_revision.to_string(),
        &req.text,
    ]);

    let locks = team_locks(team_id);
    let _write = hold(&locks.write);

    // 先檢查是否為重送請求，再核對上下文與裝置輸入權。
    let route = {
        let db = store.0.lock().unwrap();
        if let Some(prev) =
            check_draft_request_idempotent::<HandoffDraft>(&db, team_id, &req.request_id, &fp)?
        {
            return Ok(prev);
        }
        let (_view, route) = validate_draft_context(
            &db,
            team_id,
            req.direction,
            req.term_id.as_deref(),
            req.expected_epoch,
        )?;
        route
    };
    let apply = || -> Result<HandoffDraft, HandoffError> {
        let mut db = store.0.lock().unwrap();
        validate_draft_context(
            &db,
            team_id,
            req.direction,
            req.term_id.as_deref(),
            req.expected_epoch,
        )?;

        let existing = load_draft_row(&db, team_id, req.direction)?.filter(|d| {
            if req.direction == HandoffDirection::Inbound {
                d.term_id.as_deref() == req.term_id.as_deref()
            } else {
                d.epoch == req.expected_epoch
            }
        });

        if let Some(cur) = &existing {
            if cur.is_active_writing(at) {
                return Err(HandoffError::busy(
                    req.direction,
                    vec![LeaderBlocker {
                        code: "draftWriting".to_string(),
                        session_id: cur.author_session_id.clone(),
                        text: "正在撰写交接说明".to_string(),
                    }],
                ));
            }
            if cur.revision != req.expected_draft_revision {
                return Err(HandoffError::new(
                    StatusCode::CONFLICT,
                    "stale_revision",
                    "交接内容已变化，请刷新后重试",
                ));
            }
        } else if req.expected_draft_revision != 0 {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接内容已变化，请刷新后重试",
            ));
        }

        let draft_id = existing
            .as_ref()
            .map(|d| d.draft_id.clone())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let next_rev = req.expected_draft_revision + 1;
        let cleaned = req.text.trim().to_string();

        let tx = db.transaction()?;
        tx.execute(
            "DELETE FROM team_leader_handoff_drafts WHERE team_id=?1 AND direction=?2",
            params![team_id, req.direction.as_str()],
        )?;
        tx.execute(
            "INSERT INTO team_leader_handoff_drafts (
            draft_id, team_id, direction, term_id, author_session_id, epoch,
            state, revision, text, error, prompt_queue_id, request_id,
            request_fingerprint, delivered_at, expires_at, created_at, updated_at
         ) VALUES (?1,?2,?3,?4,?5,?6,'ready',?7,?8,NULL,NULL,?9,?10,NULL,NULL,?11,?11)",
            params![
                draft_id,
                team_id,
                req.direction.as_str(),
                req.term_id,
                route.session_id,
                req.expected_epoch,
                next_rev,
                cleaned,
                req.request_id,
                fp,
                at,
            ],
        )?;

        let out = HandoffDraft {
            id: draft_id.clone(),
            direction: req.direction,
            term_id: req.term_id.clone(),
            state: DraftState::Ready,
            revision: next_rev,
            text: cleaned,
            updated_at: at,
            error: None,
        };
        save_draft_request_receipt(&tx, team_id, &req.request_id, &fp, &out, at)?;
        insert_event(
            &tx,
            team_id,
            "leader_handoff_draft_updated",
            Some(&route.session_id),
            None,
            json!({
                "termId": req.term_id,
                "draftId": draft_id,
                "direction": req.direction.as_str(),
                "epoch": req.expected_epoch,
                "revision": next_rev,
                "state": "ready",
            }),
        )?;
        tx.commit()?;
        drop(db);
        bump_revision();
        Ok(out)
    };
    if require_controller {
        let denial = || {
            HandoffError::new(
                StatusCode::CONFLICT,
                "control_required",
                "请先取得本设备的输入权",
            )
        };
        let runtime = running_runtime(sessions, &route.session_id).ok_or_else(denial)?;
        let auth = LeaderInputAuth {
            credential_id: &req.auth.credential_id,
            page: req.auth.page.as_deref(),
            owner_key: req.auth.owner_key.as_deref(),
            freshly_woken: false,
        };
        runtime
            .with_handover_control(Some(auth), apply)
            .map_err(|err| HandoffError::from(anyhow::Error::new(err)))?
    } else {
        verify_draft_input_control(sessions, &route.session_id, &req.auth)?;
        apply()
    }
}

/// 對應 `team handoff draft --id <draftId> --revision <n> --stdin`：
/// 僅受邀的當值會話可寫回，以程序身分、draftId、epoch 與版本核對，成功標記 `ready`。
pub(crate) fn submit_draft_from_cli(
    store: &Store,
    team_id: &str,
    caller_session_id: &str,
    draft_id: &str,
    revision: u64,
    text: &str,
    at: u64,
) -> Result<DraftSubmitResult, HandoffError> {
    let trimmed = notice_markdown::trim_blank_lines(text);
    if trimmed.is_empty() {
        return Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            "交接说明正文不能为空",
        ));
    }
    if trimmed.chars().count() > MAX_NOTE_CHARS {
        return Err(HandoffError::new(
            StatusCode::BAD_REQUEST,
            "invalid_input",
            format!("交接说明最多 {MAX_NOTE_CHARS} 字"),
        ));
    }

    let locks = team_locks(team_id);
    let _write = hold(&locks.write);
    let mut db = store.0.lock().unwrap();
    let status: Option<String> = db
        .query_row("SELECT status FROM teams WHERE id=?1", [team_id], |r| {
            r.get(0)
        })
        .optional()?;
    if status.as_deref() == Some("archived") {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "archived",
            "团队已归档",
        ));
    }

    let Some(draft) = load_draft_by_id(&db, draft_id)? else {
        return Err(HandoffError::new(
            StatusCode::NOT_FOUND,
            "draft_not_found",
            "找不到对应的交接说明草稿",
        ));
    };
    if draft.team_id != team_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    let view = leadership::effective_leader(&db, team_id).map_err(HandoffError::from)?;
    if draft.author_session_id != caller_session_id
        || !view.is_effective(caller_session_id)
        || view.leadership_epoch != draft.epoch
    {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    if draft.state != DraftState::Writing {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "交接内容已变化，请刷新后重试",
        ));
    }
    if draft.revision != revision {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "交接内容已变化，请刷新后重试",
        ));
    }
    if draft.is_undelivered_expired(at) {
        // CLI 可能在終端寫入回呼落盤前就寫回；只放行仍有該提示寫入中的競態。
        if !draft_prompt_sending(&db, &draft)? {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "撰写请求已超时，请重新发起",
            ));
        }
    }

    let next_rev = draft.revision + 1;
    let tx = db.transaction()?;
    tx.execute(
        "UPDATE team_leader_handoff_drafts
         SET state='ready', revision=?2, text=?3, error=NULL, expires_at=NULL, updated_at=?4
         WHERE draft_id=?1 AND state='writing' AND revision=?5",
        params![draft_id, next_rev, trimmed, at, revision],
    )?;
    insert_event(
        &tx,
        team_id,
        "leader_handoff_draft_updated",
        Some(caller_session_id),
        None,
        json!({
            "termId": draft.term_id,
            "draftId": draft_id,
            "direction": draft.direction.as_str(),
            "epoch": draft.epoch,
            "revision": next_rev,
            "state": "ready",
            "text": "统筹已写回交接说明草稿",
        }),
    )?;
    tx.commit()?;
    drop(db);
    bump_revision();

    Ok(DraftSubmitResult {
        draft_id: draft_id.to_string(),
        state: DraftState::Ready,
        revision: next_rev,
    })
}

/// 將仍在 `writing` 的草稿標記為 `failed`，並**完整保留先前的人工文字**（不覆寫 `text`）。
pub(crate) fn fail_writing_draft(
    store: &Store,
    team_id: &str,
    draft_id: &str,
    reason: &str,
    at: u64,
) -> Result<Option<HandoffDraft>, HandoffError> {
    let locks = team_locks(team_id);
    let _write = hold(&locks.write);
    let mut db = store.0.lock().unwrap();
    let Some(mut draft) = load_draft_by_id(&db, draft_id)? else {
        return Ok(None);
    };
    if draft.team_id != team_id || draft.state != DraftState::Writing {
        return Ok(None);
    }
    let next_rev = draft.revision + 1;
    let tx = db.transaction()?;
    tx.execute(
        "UPDATE team_leader_handoff_drafts
         SET state='failed', revision=?2, error=?3, expires_at=NULL, updated_at=?4
         WHERE draft_id=?1 AND state='writing'",
        params![draft_id, next_rev, reason, at],
    )?;
    insert_event(
        &tx,
        team_id,
        "leader_handoff_draft_updated",
        Some(&draft.author_session_id),
        None,
        json!({
            "termId": draft.term_id,
            "draftId": draft_id,
            "direction": draft.direction.as_str(),
            "epoch": draft.epoch,
            "revision": next_rev,
            "state": "failed",
            "reason": reason,
        }),
    )?;
    tx.commit()?;
    drop(db);
    bump_revision();

    draft.state = DraftState::Failed;
    draft.revision = next_rev;
    draft.error = Some(reason.to_string());
    draft.updated_at = at;
    Ok(Some(draft.into_public()))
}

/// 當值會話被中斷、遇到額度錯誤、退出或回合結束未寫回時收尾 `writing` 草稿，避免永久卡住。
pub(crate) fn reconcile_writing_draft(
    state: &AppState,
    team_id: &str,
    at: u64,
) -> Result<bool, HandoffError> {
    reconcile_writing_draft_with(&state.sessions, &state.store, &state.quota, team_id, at)
}

pub(crate) fn reconcile_writing_draft_with(
    sessions: &Manager,
    store: &Store,
    quota_state: &crate::quota::Quota,
    team_id: &str,
    at: u64,
) -> Result<bool, HandoffError> {
    let writing_rows: Vec<DraftRow> = {
        let db = store.0.lock().unwrap();
        let mut stmt = db.prepare(
            "SELECT draft_id, team_id, direction, term_id, author_session_id, epoch,
                    state, revision, text, error, prompt_queue_id, delivered_at, expires_at, created_at, updated_at
             FROM team_leader_handoff_drafts
             WHERE team_id=?1 AND state='writing'",
        )?;
        let collected = stmt
            .query_map([team_id], decode_draft_row)?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        collected
    };
    let mut changed = false;
    for row in writing_rows {
        let runtime = running_runtime(sessions, &row.author_session_id);
        let Some(rt) = runtime else {
            if fail_writing_draft(
                store,
                team_id,
                &row.draft_id,
                "统筹会话已退出，未能完成交接说明",
                at,
            )?
            .is_some()
            {
                changed = true;
            }
            continue;
        };

        // 1. 檢查額度是否已耗盡。
        let agent = rt.info.lock().unwrap().agent.clone();
        if quota::MemberQuota::of(&quota_state.exhausted(at), &agent).is_some() {
            withdraw_unsent_draft_prompt(&rt, row.prompt_queue_id.as_deref());
            if fail_writing_draft(
                store,
                team_id,
                &row.draft_id,
                "当前额度不足，未能完成交接说明，可手动填写或留空",
                at,
            )?
            .is_some()
            {
                changed = true;
            }
            continue;
        }

        // 2. 檢查佇列中的固定提示狀態。
        let prompt_state = row.prompt_queue_id.as_deref().and_then(|qid| {
            rt.queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .find(|item| item.id == qid)
                .map(|item| item.state)
        });
        match prompt_state {
            Some(Delivery::Failed) => {
                withdraw_unsent_draft_prompt(&rt, row.prompt_queue_id.as_deref());
                if fail_writing_draft(
                    store,
                    team_id,
                    &row.draft_id,
                    "撰写交接说明的提示发送失败，可重试或手动填写",
                    at,
                )?
                .is_some()
                {
                    changed = true;
                }
            }
            Some(Delivery::Pending) => {
                if row.is_undelivered_expired(at) {
                    withdraw_unsent_draft_prompt(&rt, row.prompt_queue_id.as_deref());
                    if fail_writing_draft(
                        store,
                        team_id,
                        &row.draft_id,
                        "撰写交接说明的请求已超时，可重试或手动填写",
                        at,
                    )?
                    .is_some()
                    {
                        changed = true;
                    }
                }
            }
            Some(Delivery::Sending) => {}
            None => {
                let Some(delivered_at) = row.delivered_at else {
                    if rt.sending.load(Ordering::Acquire) == 0 {
                        // 回呼可能剛好在讀取 writing 清單後落盤；以目前的收據為準。
                        let latest = load_draft_by_id(&store.0.lock().unwrap(), &row.draft_id)?;
                        if latest.is_some_and(|draft| draft.delivered_at.is_none())
                            && fail_writing_draft(
                                store,
                                team_id,
                                &row.draft_id,
                                "未能确认撰写交接说明的提示已送达，可重试或手动填写",
                                at,
                            )?
                            .is_some()
                        {
                            changed = true;
                        }
                    }
                    continue;
                };
                // 已送進 CLI 後不再套用 120 秒期限；且避免剛送出尚未回報 Busy 的空檔誤判失敗：
                // 只有在「CLI 於送達之後重新回到 Idle（idle_since > delivered_at）」或「超過接手寬限期仍保持 Idle」
                // 且無待批、無發送中時，才判定本輪已結束卻未寫回。
                let cli_state = *rt.cli.lock().unwrap();
                let has_approvals = rt.approvals.lock().unwrap().iter().any(|p| p.open());
                let sending = rt.sending.load(Ordering::Acquire) > 0;
                let turn_ended_without_writeback = match cli_state {
                    Some((CliState::Idle, idle_since)) if !has_approvals && !sending => {
                        idle_since > delivered_at
                            || at >= delivered_at.saturating_add(DRAFT_PICKUP_GRACE_MS)
                    }
                    _ => false,
                };
                if turn_ended_without_writeback {
                    if fail_writing_draft(
                        store,
                        team_id,
                        &row.draft_id,
                        "本轮已结束但未收到交接说明，可重试或手动填写",
                        at,
                    )?
                    .is_some()
                    {
                        changed = true;
                    }
                }
            }
        }
    }
    Ok(changed)
}

fn withdraw_unsent_draft_prompt(rt: &Runtime, queue_id: Option<&str>) {
    let Some(qid) = queue_id else {
        return;
    };
    let mut q = rt.queue.lock().unwrap();
    let is_removable = q
        .items()
        .iter()
        .find(|item| item.id == qid)
        .is_some_and(|item| matches!(item.state, Delivery::Pending | Delivery::Failed));
    if is_removable {
        let _ = q.remove(qid);
    }
}

// ============================================================================
// 3. `team handoff show` 與 `team handoff accept` 服務與權限
// ============================================================================

struct TermSeats {
    team_id: String,
    primary_session_id: String,
    deputy_session_id: Option<String>,
    phase: String,
    epoch: u64,
    handoff_revision: u64,
    ended_at: Option<u64>,
    error_code: Option<String>,
}

fn load_term_seats(db: &Connection, term_id: &str) -> rusqlite::Result<Option<TermSeats>> {
    db.query_row(
        "SELECT team_id, primary_session_id, deputy_session_id, phase, epoch, handoff_revision, ended_at, error_code
         FROM team_leader_terms WHERE term_id=?1",
        [term_id],
        |r| {
            Ok(TermSeats {
                team_id: r.get(0)?,
                primary_session_id: r.get(1)?,
                deputy_session_id: r.get(2)?,
                phase: r.get(3)?,
                epoch: r.get(4)?,
                handoff_revision: r.get(5)?,
                ended_at: r.get(6)?,
                error_code: r.get(7)?,
            })
        },
    )
    .optional()
}

/// 分頁讀取指定任期的交接包快照與 `seq > asOfSeq` 增量事件（支援 `offset:<n>` 清單分頁與 `delta:<seq>` 增量分頁）。
/// - `caller_session_id = Some(sid)` 時（`team handoff show`）：僅放行本任期活躍階段的當值或候任會話。
/// - `caller_session_id = None` 時（供已驗證配對權限的 `GET L/{termId}`）：直接讀取該團隊任期詳情（含歷史任期）。
pub(crate) fn show_handoff_page(
    store: &Store,
    team_id: &str,
    caller_session_id: Option<&str>,
    term_id: &str,
    cursor: Option<&str>,
) -> Result<HandoffPage, HandoffError> {
    let db = store.0.lock().unwrap();
    show_handoff_page_conn(&db, team_id, caller_session_id, term_id, cursor)
}

pub(super) fn show_handoff_page_conn(
    db: &Connection,
    team_id: &str,
    caller_session_id: Option<&str>,
    term_id: &str,
    cursor: Option<&str>,
) -> Result<HandoffPage, HandoffError> {
    let Some(term) = load_term_seats(&db, term_id)? else {
        return Err(HandoffError::new(
            StatusCode::NOT_FOUND,
            "leave_not_found",
            "找不到对应的交接任期",
        ));
    };
    if term.team_id != team_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    if let Some(caller) = caller_session_id {
        let allowed = match (term.ended_at, term.phase.as_str()) {
            (None, "handingOver" | "returning") => {
                caller == term.primary_session_id
                    || term.deputy_session_id.as_deref() == Some(caller)
            }
            (None, "active") => term.deputy_session_id.as_deref() == Some(caller),
            _ => false,
        };
        if !allowed {
            return Err(HandoffError::new(
                StatusCode::FORBIDDEN,
                "not_effective_leader",
                "当前会话没有此项交接权限",
            ));
        }
    }

    let preferred_dir = match term.phase.as_str() {
        "returning" => Some(HandoffDirection::Inbound),
        "handingOver" => Some(HandoffDirection::Outbound),
        _ => None,
    };
    let preferred_rev = (term.handoff_revision > 0).then_some(term.handoff_revision);
    let pkg = load_handoff_package(&db, team_id, term_id, preferred_dir, preferred_rev)?
        .or(load_handoff_package(
            &db,
            team_id,
            term_id,
            preferred_dir,
            None,
        )?)
        .or(load_handoff_package(&db, team_id, term_id, None, None)?)
        .ok_or_else(|| {
            HandoffError::new(
                StatusCode::NOT_FOUND,
                "leave_not_found",
                "该任期尚未生成交接包快照",
            )
        })?;

    let all_items = flatten_inventory_items(&pkg.inventory);
    let total_items = all_items.len();

    let (offset, delta_after_seq) = match cursor.map(str::trim).filter(|c| !c.is_empty()) {
        None => (0usize, pkg.as_of_seq),
        Some(raw) if raw.starts_with("delta:") => {
            let seq = raw
                .strip_prefix("delta:")
                .unwrap_or_default()
                .parse::<i64>()
                .map_err(|_| {
                    HandoffError::new(StatusCode::BAD_REQUEST, "invalid_input", "分页游标格式有误")
                })?;
            (0usize, seq.max(pkg.as_of_seq))
        }
        Some(raw) => {
            let off = raw
                .strip_prefix("offset:")
                .unwrap_or(raw)
                .parse::<usize>()
                .map_err(|_| {
                    HandoffError::new(StatusCode::BAD_REQUEST, "invalid_input", "分页游标格式有误")
                })?;
            (off, pkg.as_of_seq)
        }
    };

    let page_items: Vec<HandoffShowItem> = all_items
        .into_iter()
        .skip(offset)
        .take(HANDOFF_PAGE_SIZE)
        .collect();
    let next_offset = offset + page_items.len();
    let next_cursor = (next_offset < total_items).then(|| format!("offset:{next_offset}"));

    let (delta, delta_total, delta_has_more) = load_handoff_delta_page_conn(
        &db,
        team_id,
        pkg.as_of_seq,
        delta_after_seq,
        HANDOFF_DELTA_PAGE_SIZE,
    )?;
    let delta_next_cursor = if delta_has_more {
        delta.last().map(|last| format!("delta:{}", last.seq))
    } else {
        None
    };

    Ok(HandoffPage {
        term_id: pkg.term_id,
        direction: pkg.direction,
        revision: pkg.revision,
        as_of_seq: pkg.as_of_seq,
        source_session_id: pkg.source_session_id,
        source_label: pkg.compact_summary.source_label.clone(),
        note: pkg.note,
        items: page_items,
        total_items,
        next_cursor,
        compact_summary: pkg.compact_summary,
        delta,
        delta_total,
        delta_has_more,
        delta_next_cursor,
    })
}

/// 於既有 SQLite 交易內核對指定交接包是否已完成末段送達與候任確認，且版本等於任期當前 `handoff_revision`（給⑤ `finish(..., authorize)` 使用）。
/// 重啟復原一律透過此函式核對資料庫中的 `accepted_at` 與 `last_segment_delivered_at`，不依賴記憶體中的 `ready_to_publish`。
pub(crate) fn verify_accepted_in_tx(
    tx: &Connection,
    team_id: &str,
    term_id: &str,
    direction: HandoffDirection,
    expected_revision: u64,
    expected_target_session_id: &str,
) -> Result<AcceptedReceipt, HandoffError> {
    let Some(term) = load_term_seats(tx, term_id)? else {
        return Err(HandoffError::new(
            StatusCode::NOT_FOUND,
            "leave_not_found",
            "找不到对应的交接任期",
        ));
    };
    if term.team_id != team_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    if term.handoff_revision != expected_revision || expected_revision == 0 {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "交接内容已变化，请刷新后重试",
        ));
    }
    let Some(pkg) = load_handoff_package(
        tx,
        team_id,
        term_id,
        Some(direction),
        Some(expected_revision),
    )?
    else {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "找不到对应版本的交接包快照",
        ));
    };
    if pkg.target_session_id != expected_target_session_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    let Some(delivered_at) = pkg.last_segment_delivered_at else {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "交接包末段尚未送达，暂不能完成交接",
        ));
    };
    let (Some(accepted_at), Some(accepted_by)) = (pkg.accepted_at, pkg.accepted_by) else {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "stale_revision",
            "候任统筹尚未确认该版本交接包",
        ));
    };
    if accepted_by != expected_target_session_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }
    Ok(AcceptedReceipt {
        term_id: pkg.term_id,
        direction: pkg.direction,
        revision: pkg.revision,
        last_segment_delivered_at: delivered_at,
        accepted_at,
        accepted_by,
    })
}

/// 對應 `team handoff accept --term <id> --revision <n>`：
/// - 同一 SQLite 交易內嚴格核對 `revision == team_leader_terms.handoff_revision` 且階段與方向相符；
/// - 僅限該方向的候任會話（去程=臨時統籌、回程=原統籌）；
/// - 末段已有送達收據才接受；
/// - 重複 accept 冪等回傳 `already_accepted: true`、`ready_to_publish: false`，不再次交割；
/// - 真正發布當值者與新 epoch 由步驟⑥呼叫⑤ `finish(..., authorize)` 完成（重啟復原請看 `accepted_at`）。
pub(crate) fn accept_handoff(
    store: &Store,
    team_id: &str,
    caller_session_id: &str,
    term_id: &str,
    revision: u64,
    at: u64,
) -> Result<AcceptHandoffResult, HandoffError> {
    let locks = team_locks(team_id);
    let _write = hold(&locks.write);
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;

    let status: Option<String> = tx
        .query_row("SELECT status FROM teams WHERE id=?1", [team_id], |r| {
            r.get(0)
        })
        .optional()?;
    if status.as_deref() == Some("archived") {
        return Err(HandoffError::new(
            StatusCode::CONFLICT,
            "archived",
            "团队已归档",
        ));
    }

    let Some(term) = load_term_seats(&tx, term_id)? else {
        return Err(HandoffError::new(
            StatusCode::NOT_FOUND,
            "leave_not_found",
            "找不到对应的交接任期",
        ));
    };
    if term.team_id != team_id {
        return Err(HandoffError::new(
            StatusCode::FORBIDDEN,
            "not_effective_leader",
            "当前会话没有此项交接权限",
        ));
    }

    let active_dir_and_candidate = match (term.ended_at, term.phase.as_str()) {
        (None, "handingOver") => Some((
            HandoffDirection::Outbound,
            term.deputy_session_id.as_deref(),
        )),
        (None, "returning") => Some((
            HandoffDirection::Inbound,
            Some(term.primary_session_id.as_str()),
        )),
        _ => None,
    };

    if let Some((dir, candidate)) = active_dir_and_candidate {
        if candidate != Some(caller_session_id) {
            return Err(HandoffError::new(
                StatusCode::FORBIDDEN,
                "not_effective_leader",
                "当前会话没有此项交接权限",
            ));
        }
        // 同一交易內嚴格核對要求確認的版本必須等於目前任期的 `handoff_revision`，拒絕過期舊版本。
        if revision == 0 || term.handoff_revision != revision {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接内容已变化，请刷新后重试",
            ));
        }
        let Some(pkg) = load_handoff_package(&tx, team_id, term_id, Some(dir), Some(revision))?
        else {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接内容已变化，请刷新后重试",
            ));
        };
        if pkg.target_session_id != caller_session_id {
            return Err(HandoffError::new(
                StatusCode::FORBIDDEN,
                "not_effective_leader",
                "当前会话没有此项交接权限",
            ));
        }
        if let Some(prev_at) = pkg.accepted_at {
            return Ok(AcceptHandoffResult {
                term_id: pkg.term_id,
                direction: pkg.direction,
                revision: pkg.revision,
                accepted_at: prev_at,
                accepted_by: pkg
                    .accepted_by
                    .unwrap_or_else(|| caller_session_id.to_string()),
                already_accepted: true,
                ready_to_publish: false,
            });
        }
        if pkg.last_segment_delivered_at.is_none() {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接包末段尚未送达，暂不能确认",
            ));
        }

        if pkg
            .last_segment_delivered_at
            .is_some_and(|delivered| at.saturating_sub(delivered) >= super::leader_leave::ACCEPT_MS)
        {
            return Err(HandoffError::new(
                StatusCode::CONFLICT,
                "stale_revision",
                "交接确认已超时，请重新发起交接",
            ));
        }
        tx.execute(
            "UPDATE team_leader_handoffs
             SET accepted_at=?4, accepted_by=?5
             WHERE term_id=?1 AND direction=?2 AND revision=?3 AND accepted_at IS NULL",
            params![term_id, dir.as_str(), revision, at, caller_session_id],
        )?;
        insert_event(
            &tx,
            team_id,
            "leader_handoff_ready",
            Some(caller_session_id),
            None,
            json!({
                "termId": term_id,
                "direction": dir.as_str(),
                "epoch": term.epoch,
                "revision": revision,
                "text": "候任统筹已确认收到完整交接包",
            }),
        )?;
        tx.commit()?;
        drop(db);
        bump_revision();
        return Ok(AcceptHandoffResult {
            term_id: term_id.to_string(),
            direction: dir,
            revision,
            accepted_at: at,
            accepted_by: caller_session_id.to_string(),
            already_accepted: false,
            ready_to_publish: true,
        });
    }

    // 非交接階段：僅當同一候任對當前已生效版本曾成功確認時回傳冪等成功，不再次交割；舊版、遲到或他人一律拒絕。
    if revision > 0 && term.handoff_revision == revision && term.error_code.is_none() {
        if let Some(pkg) = load_handoff_package(&tx, team_id, term_id, None, Some(revision))? {
            if pkg.accepted_at.is_some() && pkg.accepted_by.as_deref() == Some(caller_session_id) {
                return Ok(AcceptHandoffResult {
                    term_id: pkg.term_id,
                    direction: pkg.direction,
                    revision: pkg.revision,
                    accepted_at: pkg.accepted_at.unwrap(),
                    accepted_by: caller_session_id.to_string(),
                    already_accepted: true,
                    ready_to_publish: false,
                });
            }
            if pkg.target_session_id != caller_session_id {
                return Err(HandoffError::new(
                    StatusCode::FORBIDDEN,
                    "not_effective_leader",
                    "当前会话没有此项交接权限",
                ));
            }
        }
    }
    Err(HandoffError::new(
        StatusCode::CONFLICT,
        "stale_revision",
        "当前交接已结束或已失效，无法确认",
    ))
}

// ============================================================================
// 4. `team handoff` IPC 與 CLI 入口
// ============================================================================

pub(super) fn ipc(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let action = req
        .get("action")
        .and_then(Value::as_str)
        .context("缺少 handoff 子命令")?;
    let at = now();
    match action {
        "draft" => {
            let draft_id = req
                .get("draftId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("缺少 --id 草稿编号")?;
            let revision = req
                .get("revision")
                .and_then(Value::as_u64)
                .context("缺少 --revision 版本号")?;
            let text = req
                .get("text")
                .and_then(Value::as_str)
                .context("缺少交接说明正文")?;
            let res = submit_draft_from_cli(
                store,
                &team.id,
                &me.session_id,
                draft_id,
                revision,
                text,
                at,
            )?;
            Ok(json!({
                "ok": true,
                "draftId": res.draft_id,
                "state": res.state,
                "revision": res.revision,
            }))
        }
        "show" => {
            let term_id = req
                .get("term")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("缺少 --term 任期编号")?;
            let cursor = req.get("cursor").and_then(Value::as_str);
            let page = show_handoff_page(store, &team.id, Some(&me.session_id), term_id, cursor)?;
            if req.get("json").and_then(Value::as_bool) == Some(true) {
                return Ok(json!({ "ok": true, "handoff": page }));
            }
            let text = render_show_page_text(&page, shell_of_agent(&me.agent));
            Ok(json!({ "ok": true, "text": text, "handoff": page }))
        }
        "accept" => {
            let term_id = req
                .get("term")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("缺少 --term 任期编号")?;
            let revision = req
                .get("revision")
                .and_then(Value::as_u64)
                .context("缺少 --revision 版本号")?;
            let res = accept_handoff(store, &team.id, &me.session_id, term_id, revision, at)?;
            Ok(json!({
                "ok": true,
                "termId": res.term_id,
                "direction": res.direction,
                "revision": res.revision,
                "acceptedAt": res.accepted_at,
                "alreadyAccepted": res.already_accepted,
                "readyToPublish": res.ready_to_publish,
            }))
        }
        other => bail!("未知的 team handoff 子命令：{other}"),
    }
}

fn render_show_page_text(page: &HandoffPage, shell: Shell) -> String {
    let mut lines = vec![format!(
        "交接包详情（任期 {} | {} | 版本 r{} | 快照 seq={}）",
        page.term_id,
        page.direction.label_zh(),
        page.revision,
        page.as_of_seq
    )];
    lines.push(format!(
        "清单条目：本页 {} 条 / 共 {} 条",
        page.items.len(),
        page.total_items
    ));
    for item in &page.items {
        // 文字輸出顯式列出完整 ID，方便接任者直接帶入命令。
        lines.push(format!(
            "  [{}] (id={}) {}",
            item.category, item.id, item.text
        ));
    }
    if let Some(next) = &page.next_cursor {
        lines.push(format!(
            "下一页：`{} team handoff show --term {} --cursor {}`",
            shell.server_env(),
            page.term_id,
            next
        ));
    }
    if !page.note.is_empty() {
        lines.push(format!("\n交接说明：\n{}", page.note));
    }
    lines.push(format!(
        "\n压缩摘要（来源：{}；背景资料，以当前任务清单为准）：{}",
        page.source_label,
        format_summary_meta_line(&page.compact_summary)
    ));
    if let Some(text) = &page.compact_summary.text {
        lines.push(text.clone());
    }
    lines.push(format!(
        "\n{}",
        format_handoff_delta_text(
            page.as_of_seq,
            &page.delta,
            page.delta_total,
            page.delta_has_more,
            page.delta_next_cursor.as_deref(),
            Some(&page.term_id),
            shell,
        )
    ));
    lines.join("\n")
}

/// CLI：`tap-code-server team handoff draft --id <draftId> --revision <n> --stdin`
pub fn cli_draft(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    draft_id: &str,
    revision: u64,
    from_stdin: bool,
) -> Result<()> {
    anyhow::ensure!(
        from_stdin,
        "请使用 --stdin 通过标准输入传入交接说明正文，避免将正文拼进命令参数"
    );
    use std::io::Read;
    let mut buf = Vec::new();
    std::io::stdin()
        .take(STDIN_MAX_BYTES + 1)
        .read_to_end(&mut buf)
        .context("读取标准输入失败")?;
    anyhow::ensure!(
        buf.len() as u64 <= STDIN_MAX_BYTES,
        "标准输入内容超过上限（64 KiB）"
    );
    let text = String::from_utf8(buf).context("交接说明必须为有效的 UTF-8 文本")?;
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "handoff",
            "action": "draft",
            "teamId": team_id,
            "draftId": draft_id,
            "revision": revision,
            "text": text,
        }),
        "保存交接说明草稿失败",
    )?;
    println!(
        "{}",
        serde_json::to_string(&json!({
            "draftId": reply["draftId"],
            "state": reply["state"],
            "revision": reply["revision"],
        }))?
    );
    Ok(())
}

/// CLI：`tap-code-server team handoff show --term <id> [--cursor …] [--json]`
pub fn cli_show(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    term: &str,
    cursor: Option<&str>,
    as_json: bool,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "handoff",
            "action": "show",
            "teamId": team_id,
            "term": term,
            "cursor": cursor,
            "json": as_json,
        }),
        "读取交接包失败",
    )?;
    if as_json {
        println!("{}", serde_json::to_string_pretty(&reply["handoff"])?);
    } else if let Some(text) = reply.get("text").and_then(Value::as_str) {
        println!("{text}");
    } else {
        println!("{}", serde_json::to_string_pretty(&reply)?);
    }
    Ok(())
}

/// CLI：`tap-code-server team handoff accept --term <id> --revision <n>`
pub fn cli_accept(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    term: &str,
    revision: u64,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "handoff",
            "action": "accept",
            "teamId": team_id,
            "term": term,
            "revision": revision,
        }),
        "确认交接包失败",
    )?;
    if reply["alreadyAccepted"] == true {
        println!("已确认过任期 {term} 版本 {revision} 的交接包，未重复交割");
    } else {
        println!("已确认收到任期 {term} 版本 {revision} 的完整交接包");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, team, temp_store};

    fn test_auth() -> DraftInputAuth {
        DraftInputAuth {
            credential_id: "cred-1".into(),
            page: Some("page-1".into()),
            owner_key: Some("owner-1".into()),
        }
    }

    fn seed_team_with_term(
        store: &Store,
        team_id: &str,
        phase: &str,
        epoch: u64,
        ended_at: Option<u64>,
    ) {
        seed_team_with_term_rev(store, team_id, phase, epoch, 1, 0, ended_at);
    }

    fn seed_team_with_term_rev(
        store: &Store,
        team_id: &str,
        phase: &str,
        epoch: u64,
        handoff_revision: u64,
        checkpoint_seq: i64,
        ended_at: Option<u64>,
    ) {
        insert_team(store, &team(team_id)).unwrap();
        insert_member(
            store,
            &sample_member(team_id, "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        insert_member(
            store,
            &sample_member(team_id, "deputy", "临时统筹", "acting_leader", false, 1),
        )
        .unwrap();
        insert_member(
            store,
            &sample_member(team_id, "dev-a", "后端A", "member", true, 2),
        )
        .unwrap();
        let holder = if phase == "active" {
            Some("deputy")
        } else {
            None
        };
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO team_leader_terms(
                    term_id, team_id, primary_session_id, deputy_session_id,
                    phase, effective_holder_id, epoch, start_request_id, checkpoint_seq,
                    created_at, started_at, ended_at, handoff_revision
                 ) VALUES ('term-1', ?1, 'primary', 'deputy', ?2, ?3, ?4, 'req-start', ?5, 1000, 1100, ?6, ?7)",
                params![
                    team_id,
                    phase,
                    holder,
                    epoch,
                    checkpoint_seq,
                    ended_at,
                    handoff_revision
                ],
            )
            .unwrap();
    }

    #[test]
    fn handoff_commands_follow_the_receivers_shell() {
        // Unix 照舊；Windows 的 PowerShell 與 cmd 各照自己的環境變數寫法。
        assert_eq!(
            accept_command_text("term", 2, Shell::Posix),
            "\"$TAP_CODE_SERVER\" team handoff accept --term term --revision 2"
        );
        assert_eq!(
            accept_command_text("term", 2, Shell::PowerShell),
            "& $env:TAP_CODE_SERVER team handoff accept --term term --revision 2"
        );
        assert!(draft_prompt_text("d", 1, Shell::Posix)
            .contains("`\"$TAP_CODE_SERVER\" team handoff draft --id d --revision 1 --stdin`"));
        assert!(draft_prompt_text("d", 1, Shell::Cmd)
            .contains("`@\"%TAP_CODE_SERVER%\" team handoff draft --id d --revision 1 --stdin`"));
        let delta =
            format_handoff_delta_text(0, &[], 3, true, Some("c"), Some("term"), Shell::PowerShell);
        assert!(delta.contains("`& $env:TAP_CODE_SERVER team handoff show --term term --cursor c`"));
    }

    #[test]
    fn handoff_package_segments_within_limit_and_handles_missing_or_truncated_summary() {
        let store = temp_store();
        seed_team_with_term(&store, "t1", "handingOver", 1, None);

        // 1. 缺摘要且清單為空時：顯示各類 0 項、單段 <= 8000、末段附 accept 命令。
        let pkg_empty = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Outbound,
                revision: 1,
                as_of_seq: 0,
                source_session_id: "primary".into(),
                target_session_id: "deputy".into(),
                note: String::new(),
                accepted_pending_deliveries: Vec::new(),
            },
            CompactSummary::not_found(),
            Vec::new(),
            2000,
        )
        .unwrap();
        assert_eq!(pkg_empty.segments.len(), 1);
        assert!(pkg_empty.segments[0].chars().count() <= MAX_SEGMENT_CHARS);
        assert!(pkg_empty.segments[0].contains("未结束任务 0 项"));
        assert!(pkg_empty.segments[0].contains("在可读取的记录范围内未找到摘要"));
        assert!(pkg_empty.segments[0].contains("来源：原统筹会话；背景资料，以当前任务清单为准"));
        assert!(pkg_empty.segments[0].contains("team handoff accept --term term-1 --revision 1"));

        // 2. 滿載 4000 字單行補充說明 + 5000 字壓縮摘要（須截斷保留頭尾）+ 大量任務（須折疊為計數且不切斷任務 ID）。
        {
            let db = store.0.lock().unwrap();
            for i in 1..=180 {
                db.execute(
                    "INSERT INTO team_tasks(id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at)
                     VALUES (?1, 't1', ?2, 'dev-a', ?3, 'running', 'team/feat', 1000, 1500)",
                    params![
                        format!("task-{i}"),
                        format!("T{i:03}"),
                        format!("任务详情第 {i} 项：{}", "工作内容".repeat(25))
                    ],
                )
                .unwrap();
            }
        }
        let long_note = format!("说明开头：{}说明结尾。", "人工注意事项；".repeat(560));
        assert!(long_note.chars().count() <= MAX_NOTE_CHARS);
        let long_summary = format!(
            "摘要开头🧭{}摘要结尾✅",
            "阶段背景与历史决策记录。".repeat(450)
        );
        let pkg_big = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Outbound,
                revision: 2,
                as_of_seq: 10,
                source_session_id: "primary".into(),
                target_session_id: "deputy".into(),
                note: long_note,
                accepted_pending_deliveries: Vec::new(),
            },
            CompactSummary {
                status: CompactSummaryStatus::Available,
                text: Some(long_summary),
                at: Some(1_765_000_000_000),
                uncovered_turns: Some(3),
                count_exact: true,
                truncated: false,
            },
            Vec::new(),
            3000,
        )
        .unwrap();

        assert!((1..=MAX_SEGMENTS).contains(&pkg_big.segments.len()));
        assert!(pkg_big.compact_summary.truncated);
        assert!(pkg_big
            .compact_summary
            .text
            .as_deref()
            .unwrap()
            .contains("〔摘要已截短〕"));
        assert!(pkg_big.note.chars().count() <= MAX_NOTE_CHARS);
        let total = pkg_big.segments.len();
        for (idx, seg) in pkg_big.segments.iter().enumerate() {
            assert!(
                seg.chars().count() <= MAX_SEGMENT_CHARS,
                "第 {} 段超出 8000 字元：{}",
                idx + 1,
                seg.chars().count()
            );
            assert!(seg.contains(&format!("分段：{}/{total}", idx + 1)));
            // 確認沒有半截任務編號（任何含 `- T` 開頭的行皆保持完整的 `Txxx [`）。
            for line in seg.lines().filter(|l| l.starts_with("- T")) {
                assert!(
                    line.len() >= 7 && line.as_bytes()[6] == b' ',
                    "任务 ID 被切断：{line}"
                );
            }
        }
        let joined = pkg_big.segments.join("\n");
        assert!(joined.contains("team handoff show --term term-1"));
        assert!(joined.contains("之后有 3 轮未包含"));
        // 確認說明頭尾與摘要頭尾都在最終段落中，絕不無聲截斷。
        assert!(joined.contains("说明开头："));
        assert!(joined.contains("说明结尾。"));
        assert!(joined.contains("摘要开头🧭"));
        assert!(joined.contains("〔摘要已截短〕"));
        assert!(joined.contains("摘要结尾✅"));
        assert!(pkg_big
            .segments
            .last()
            .unwrap()
            .contains("team handoff accept --term term-1 --revision 2"));

        // 不可變快照：同 (term, direction, revision) 不可覆寫。
        let dup = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Outbound,
                revision: 2,
                as_of_seq: 10,
                source_session_id: "primary".into(),
                target_session_id: "deputy".into(),
                note: "试图覆盖".into(),
                accepted_pending_deliveries: Vec::new(),
            },
            CompactSummary::not_found(),
            Vec::new(),
            3100,
        );
        assert_eq!(dup.unwrap_err().code, "stale_revision");
    }

    #[test]
    fn single_line_4000_char_note_never_truncates_summary_tail_silently_s2() {
        // 矩陣測試：4000 字無換行單行說明 + 5000 字摘要 + 多組長短標題任務數量，
        // 確保任何組合都不超 8000 字元、不超 3 段、說明完整、摘要必含頭尾＋〔摘要已截短〕（或明確省略標記）。
        let single_line_note =
            format!("单行说明起点{}单行说明终点", "甲乙丙丁戊己庚辛".repeat(498));
        assert!(single_line_note.chars().count() <= MAX_NOTE_CHARS);
        assert!(!single_line_note.contains('\n'));
        let summary_text = format!(
            "摘要首段标记🧭{}摘要末段标记✅",
            "历史上下文决策与验证记录。".repeat(380)
        );
        let summary = HandoffCompactSummary {
            source_session_id: "primary".into(),
            source_label: "原统筹会话".into(),
            status: CompactSummaryStatus::Available,
            text: Some(summary_text),
            at: Some(1_765_000_000_000),
            uncovered_turns: Some(4),
            count_exact: true,
            truncated: false,
        };

        for &(task_count, long_title) in &[
            (0usize, false),
            (50, false),
            (95, true),
            (105, true),
            (135, false),
            (165, false),
            (180, true),
        ] {
            let mut inv = HandoffInventory::default();
            for i in 1..=task_count {
                let title = if long_title {
                    format!("长标题任务第 {i} 项：{}", "详细需求描述".repeat(14))
                } else {
                    format!("短任务 {i}")
                };
                inv.tasks.push(TaskSnapshotItem {
                    code: format!("T{i:03}"),
                    task_id: format!("task-{i}"),
                    title,
                    status: "running".into(),
                    assignee_session_id: Some("dev-a".into()),
                    assignee_name: Some("后端A".into()),
                    worktree_branch: Some("team/feat".into()),
                    attempt_id: Some(format!("attempt-uuid-{i:04}-0000-0000-000000000000")),
                    attempt_kind: Some("assign".into()),
                    write_state: Some("written".into()),
                    confirmed_at: Some(1000),
                });
            }
            let segs = render_handoff_segments(
                "t1",
                "矩阵测试组",
                "term-s2",
                HandoffDirection::Outbound,
                1,
                99,
                &inv,
                &single_line_note,
                &summary,
                "",
                Shell::Posix,
            );
            assert!(
                (1..=MAX_SEGMENTS).contains(&segs.len()),
                "case ({task_count},{long_title}) 段数越界：{}",
                segs.len()
            );
            for (idx, seg) in segs.iter().enumerate() {
                assert!(
                    seg.chars().count() <= MAX_SEGMENT_CHARS,
                    "case ({task_count},{long_title}) 第 {} 段超长：{}",
                    idx + 1,
                    seg.chars().count()
                );
            }
            let joined = segs.join("\n");
            assert!(
                joined.contains("单行说明起点") && joined.contains("单行说明终点"),
                "case ({task_count},{long_title}) 人工说明未完整保留"
            );
            assert!(
                joined.contains("之后有 4 轮未包含"),
                "case ({task_count},{long_title}) 摘要元信息缺失"
            );
            let has_both_ends = joined.contains("摘要首段标记🧭")
                && joined.contains("摘要末段标记✅")
                && joined.contains("〔摘要已截短〕");
            let has_explicit_omit = joined.contains("因交接包长度上限已省略摘要正文");
            assert!(
                has_both_ends || has_explicit_omit,
                "case ({task_count},{long_title}) 摘要尾段被无声截断"
            );
            assert!(
                segs.last()
                    .unwrap()
                    .contains("team handoff accept --term term-s2 --revision 1"),
                "case ({task_count},{long_title}) 末段缺少 accept 命令"
            );
        }
    }

    #[test]
    fn handoff_delta_pagination_inbound_direction_and_redaction_s3() {
        let store = temp_store();
        seed_team_with_term(&store, "t1", "returning", 2, None);
        // 快照前事件 seq=1
        let pre = append_event(
            &store,
            "t1",
            "member_update",
            Some("dev-a"),
            None,
            json!({"text": "快照前汇报"}),
        )
        .unwrap();

        let pkg = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Inbound,
                revision: 1,
                as_of_seq: pre.seq,
                source_session_id: "deputy".into(),
                target_session_id: "primary".into(),
                note: "回程说明包含密钥 sk-proj-1234567890abcdef 與路径 /root/.claude/projects/p/aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.jsonl".into(),
                accepted_pending_deliveries: Vec::new(),
            },
            CompactSummary {
                status: CompactSummaryStatus::Available,
                text: Some("代理对话摘要".into()),
                at: Some(1_765_000_000_000),
                uncovered_turns: Some(2),
                count_exact: false,
                truncated: false,
            },
            Vec::new(),
            4000,
        )
        .unwrap();

        assert_eq!(pkg.direction, HandoffDirection::Inbound);
        assert_eq!(pkg.as_of_seq, pre.seq);
        assert_eq!(pkg.source_session_id, "deputy");
        assert_eq!(pkg.compact_summary.source_label, "临时统筹会话");
        assert!(!pkg.note.contains("sk-proj-1234567890abcdef"));
        assert!(!pkg.note.contains("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"));
        assert!(pkg.segments[0].contains("来源：临时统筹会话；背景资料，以当前任务清单为准"));
        assert!(pkg.segments[0].contains("之后至少有 2 轮未包含"));

        // 快照後新增 65 筆事件（超過單頁 50 筆上限），驗證分頁與 hasMore／nextCursor。
        for idx in 1..=65 {
            append_event(
                &store,
                "t1",
                "member_update",
                Some("dev-a"),
                None,
                json!({"text": format!("快照后增量事件 #{idx}")}),
            )
            .unwrap();
        }

        let page1 = show_handoff_page(&store, "t1", Some("primary"), "term-1", None).unwrap();
        assert_eq!(page1.direction, HandoffDirection::Inbound);
        assert_eq!(page1.delta.len(), HANDOFF_DELTA_PAGE_SIZE);
        assert_eq!(page1.delta_total, 65);
        assert!(page1.delta_has_more);
        let cursor = page1.delta_next_cursor.as_deref().unwrap();
        assert!(cursor.starts_with("delta:"));
        let rendered1 = render_show_page_text(&page1, Shell::Posix);
        assert!(rendered1.contains(cursor));

        let page2 =
            show_handoff_page(&store, "t1", Some("primary"), "term-1", Some(cursor)).unwrap();
        assert_eq!(page2.delta.len(), 15);
        assert_eq!(page2.delta_total, 65);
        assert!(!page2.delta_has_more);
        assert!(page2.delta_next_cursor.is_none());
        assert!(page2.delta.last().unwrap().summary.contains("#65"));
    }

    #[test]
    fn draft_lifecycle_manual_put_cli_writeback_failure_and_auth() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let native = Arc::new(crate::native::Native::new(
            dir.path().join("claude"),
            dir.path().join("codex"),
        ));
        let sessions = Manager::new(dir.path().join("replay"), store.clone(), native);
        insert_team(&store, &team("t1")).unwrap();
        insert_member(
            &store,
            &sample_member("t1", "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        insert_member(
            &store,
            &sample_member("t1", "dev-a", "后端A", "member", true, 1),
        )
        .unwrap();

        // 1. 空草稿手填（revision 0 -> 1）
        let d1 = put_current_draft_with(
            &sessions,
            &store,
            "t1",
            PutDraftRequest {
                request_id: "req-1".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "人工第一版交接说明".into(),
                auth: test_auth(),
            },
            1000,
        )
        .unwrap();
        assert_eq!(d1.state, DraftState::Ready);
        assert_eq!(d1.revision, 1);
        assert_eq!(d1.text, "人工第一版交接说明");

        // 同 requestId 重送冪等
        let d1_dup = put_current_draft_with(
            &sessions,
            &store,
            "t1",
            PutDraftRequest {
                request_id: "req-1".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "人工第一版交接说明".into(),
                auth: test_auth(),
            },
            1001,
        )
        .unwrap();
        assert_eq!(d1_dup, d1);

        // 版本衝突拒絕
        let stale = put_current_draft_with(
            &sessions,
            &store,
            "t1",
            PutDraftRequest {
                request_id: "req-stale".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "旧版本覆盖".into(),
                auth: test_auth(),
            },
            1002,
        );
        assert_eq!(stale.unwrap_err().code, "stale_revision");

        // 2. 模擬進入 writing 狀態（保留先前人工文字）
        let writing_id = "draft-writing-1";
        let future_exp = now() + 300_000;
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "UPDATE team_leader_handoff_drafts
                 SET draft_id=?1, state='writing', revision=2, delivered_at=NULL, expires_at=?2
                 WHERE team_id='t1' AND direction='outbound'",
                params![writing_id, future_exp],
            )
            .unwrap();
        }
        // leadership::load 投影出 leader_handoff_draft（不含正文）
        let view = leadership::load(&store, "t1").unwrap();
        let proj = view.leader_handoff_draft.unwrap();
        assert_eq!(proj["id"], writing_id);
        assert_eq!(proj["state"], "writing");
        assert!(proj.get("text").is_none());

        // writing 期間禁止 PUT 競寫
        let conflict = put_current_draft_with(
            &sessions,
            &store,
            "t1",
            PutDraftRequest {
                request_id: "req-race".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 2,
                text: "竞写".into(),
                auth: test_auth(),
            },
            2000,
        );
        assert_eq!(conflict.unwrap_err().code, "leader_busy");

        // 非受邀成員會話試圖寫回被拒（403）
        let denied =
            submit_draft_from_cli(&store, "t1", "dev-a", writing_id, 2, "冒名顶替的正文", 2100);
        assert_eq!(denied.unwrap_err().code, "not_effective_leader");

        // 錯誤修訂號寫回被拒（409 stale_revision）
        let wrong_rev =
            submit_draft_from_cli(&store, "t1", "primary", writing_id, 1, "旧版本正文", 2100);
        assert_eq!(wrong_rev.unwrap_err().code, "stale_revision");

        // 失敗收尾保留上次人工文字（不清空、不卡在 writing）
        let failed =
            fail_writing_draft(&store, "t1", writing_id, "本轮已结束但未收到交接说明", 2200)
                .unwrap()
                .unwrap();
        assert_eq!(failed.state, DraftState::Failed);
        assert_eq!(failed.text, "人工第一版交接说明");
        assert_eq!(failed.error.as_deref(), Some("本轮已结束但未收到交接说明"));

        // 失敗後遲到寫回被拒
        let late =
            submit_draft_from_cli(&store, "t1", "primary", writing_id, 2, "迟到的正文", 2300);
        assert_eq!(late.unwrap_err().code, "stale_revision");

        // 再次進入 writing 並由受邀原統籌以正確 draftId + revision 寫回成功 -> ready
        let writing_id2 = "draft-writing-2";
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "UPDATE team_leader_handoff_drafts
                 SET draft_id=?1, state='writing', revision=4, error=NULL, delivered_at=NULL, expires_at=?2
                 WHERE team_id='t1' AND direction='outbound'",
                params![writing_id2, future_exp],
            )
            .unwrap();
        }
        let ok = submit_draft_from_cli(
            &store,
            "t1",
            "primary",
            writing_id2,
            4,
            "1. 进度与关键决定：T01 已完成。",
            3000,
        )
        .unwrap();
        assert_eq!(ok.draft_id, writing_id2);
        assert_eq!(ok.state, DraftState::Ready);
        assert_eq!(ok.revision, 5);

        let fetched = get_current_draft(&store, "t1", HandoffDirection::Outbound, None, 3100)
            .unwrap()
            .unwrap();
        assert_eq!(fetched.state, DraftState::Ready);
        assert_eq!(fetched.text, "1. 进度与关键决定：T01 已完成。");

        // 手動清空草稿（不喚醒 CLI）
        let cleared = put_current_draft_with(
            &sessions,
            &store,
            "t1",
            PutDraftRequest {
                request_id: "req-clear".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 5,
                text: "   ".into(),
                auth: test_auth(),
            },
            3200,
        )
        .unwrap();
        assert_eq!(cleared.state, DraftState::Ready);
        assert_eq!(cleared.text, "");
        assert_eq!(cleared.revision, 6);
    }

    #[test]
    fn show_and_accept_enforce_seat_permissions_current_revision_and_verify_tx_b3_s8() {
        let store = temp_store();
        // 任期當前 handoff_revision=3, checkpoint_seq=120（模擬回程 r2 回滾後重試 r3）。
        seed_team_with_term_rev(&store, "t1", "returning", 2, 3, 120, None);
        {
            let db = store.0.lock().unwrap();
            for i in 1..=25 {
                db.execute(
                    "INSERT INTO team_tasks(id, team_id, code, assignee_session_id, title, status, created_at, updated_at)
                     VALUES (?1, 't1', ?2, 'dev-a', '子任务', 'running', 1000, 1000)",
                    params![format!("tk-{i}"), format!("T{i:02}")],
                )
                .unwrap();
            }
        }
        // 建立舊版 r2（as_of_seq=100）與當前新版 r3（as_of_seq=120，帶⑤傳入的已交割待送項）。
        let staged = vec![AcceptedDeliveryItem {
            source: "transfer_items".into(),
            id: "transfer-msg-9999-aaaa-bbbb-ccccdddd".into(),
            session_id: Some("deputy".into()),
            state: "held".into(),
            summary: "冻结交割中的成员汇报".into(),
        }];
        create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Inbound,
                revision: 2,
                as_of_seq: 100,
                source_session_id: "deputy".into(),
                target_session_id: "primary".into(),
                note: "旧版 r2".into(),
                accepted_pending_deliveries: Vec::new(),
            },
            CompactSummary::not_found(),
            Vec::new(),
            2000,
        )
        .unwrap();
        let pkg_r3 = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Inbound,
                revision: 3,
                as_of_seq: 120,
                source_session_id: "deputy".into(),
                target_session_id: "primary".into(),
                note: "当前版 r3".into(),
                accepted_pending_deliveries: staged,
            },
            CompactSummary::not_found(),
            Vec::new(),
            2050,
        )
        .unwrap();
        // 驗證建立快照絕未改寫 team_leader_terms.handoff_revision 與 checkpoint_seq。
        let (saved_rev, saved_seq): (u64, i64) = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT handoff_revision, checkpoint_seq FROM team_leader_terms WHERE term_id='term-1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((saved_rev, saved_seq), (3, 120));
        assert!(pkg_r3
            .inventory
            .accepted_pending_deliveries
            .iter()
            .any(|d| d.id == "transfer-msg-9999-aaaa-bbbb-ccccdddd"));

        // show 權限：returning 階段原統籌與代理可分頁讀；普通成員被拒（403）。
        let page1 = show_handoff_page(&store, "t1", Some("deputy"), "term-1", None).unwrap();
        assert_eq!(page1.revision, 3);
        assert_eq!(page1.items.len(), HANDOFF_PAGE_SIZE);
        assert_eq!(page1.total_items, 26); // 25 tasks + 1 staged delivery
        assert_eq!(page1.next_cursor.as_deref(), Some("offset:20"));

        let page2 = show_handoff_page(
            &store,
            "t1",
            Some("primary"),
            "term-1",
            page1.next_cursor.as_deref(),
        )
        .unwrap();
        assert_eq!(page2.items.len(), 6);
        assert!(page2.next_cursor.is_none());

        let member_show = show_handoff_page(&store, "t1", Some("dev-a"), "term-1", None);
        assert_eq!(member_show.unwrap_err().code, "not_effective_leader");

        // 舊版 r2 即使末段已送達，在當前 handoff_revision=3 時確認必須被拒！
        mark_last_segment_delivered(&store, "term-1", HandoffDirection::Inbound, 2, "q-r2", 2060)
            .unwrap();
        let old_err = accept_handoff(&store, "t1", "primary", "term-1", 2, 2070).unwrap_err();
        assert_eq!(old_err.code, "stale_revision");

        // accept 權限：回程僅原統籌可確認；代理與普通成員被拒。
        assert_eq!(
            accept_handoff(&store, "t1", "deputy", "term-1", 3, 2100)
                .unwrap_err()
                .code,
            "not_effective_leader"
        );
        assert_eq!(
            accept_handoff(&store, "t1", "dev-a", "term-1", 3, 2100)
                .unwrap_err()
                .code,
            "not_effective_leader"
        );

        // 末段尚未有送達收據前，候任 accept r3 被拒，verify_accepted_in_tx 亦被拒。
        assert_eq!(
            accept_handoff(&store, "t1", "primary", "term-1", 3, 2100)
                .unwrap_err()
                .code,
            "stale_revision"
        );
        {
            let db = store.0.lock().unwrap();
            assert_eq!(
                verify_accepted_in_tx(&db, "t1", "term-1", HandoffDirection::Inbound, 3, "primary")
                    .unwrap_err()
                    .code,
                "stale_revision"
            );
        }

        // 寫入末段收據後，首次 accept r3 成功（ready_to_publish = true），且交易內 verify_accepted_in_tx 通過！
        assert!(mark_last_segment_delivered(
            &store,
            "term-1",
            HandoffDirection::Inbound,
            3,
            "q-r3-last",
            2200
        )
        .unwrap());
        let expired = accept_handoff(
            &store,
            "t1",
            "primary",
            "term-1",
            3,
            2200 + super::super::leader_leave::ACCEPT_MS,
        )
        .unwrap_err();
        assert_eq!(expired.code, "stale_revision");
        assert!(expired.message.contains("超时"));
        let first = accept_handoff(&store, "t1", "primary", "term-1", 3, 2300).unwrap();
        assert!(!first.already_accepted);
        assert!(first.ready_to_publish);
        assert_eq!(first.accepted_at, 2300);

        {
            let db = store.0.lock().unwrap();
            let receipt =
                verify_accepted_in_tx(&db, "t1", "term-1", HandoffDirection::Inbound, 3, "primary")
                    .unwrap();
            assert_eq!(receipt.revision, 3);
            assert_eq!(receipt.last_segment_delivered_at, 2200);
            assert_eq!(receipt.accepted_at, 2300);
            // 舊版 r2 與錯誤目標皆被拒絕。
            assert_eq!(
                verify_accepted_in_tx(&db, "t1", "term-1", HandoffDirection::Inbound, 2, "primary")
                    .unwrap_err()
                    .code,
                "stale_revision"
            );
            assert_eq!(
                verify_accepted_in_tx(&db, "t1", "term-1", HandoffDirection::Inbound, 3, "deputy")
                    .unwrap_err()
                    .code,
                "not_effective_leader"
            );
        }

        // 重複 accept 冪等回傳，不再次交割（ready_to_publish = false）。
        let second = accept_handoff(&store, "t1", "primary", "term-1", 3, 2400).unwrap();
        assert!(second.already_accepted);
        assert!(!second.ready_to_publish);
        assert_eq!(second.accepted_at, 2300);
    }

    #[test]
    fn inventory_collects_all_six_categories_preserves_full_ids_and_ipc_roundtrip_s4() {
        let store = temp_store();
        seed_team_with_term(&store, "t1", "handingOver", 1, None);
        let full_attempt = "attempt-11111111-2222-4333-8444-555555555555";
        let full_job = "verifyjob-aaaa1111-bbbb-4ccc-8ddd-eeee22223333";
        let full_review_req = "reviewreq-99998888-7777-4666-8555-444433332222";
        let full_incident = "incident-abcdef01-2345-4678-89ab-cdef01234567";
        {
            let db = store.0.lock().unwrap();
            // 1. 任務 + attempt（含阻塞任務與已完成計數）
            db.execute(
                "INSERT INTO team_tasks(id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at)
                 VALUES ('tk-run', 't1', 'T01', 'dev-a', '实作接口', 'running', 'team/api', 1000, 1200),
                        ('tk-blk', 't1', 'T02', 'dev-a', '等待确认', 'blocked', NULL, 1000, 1200),
                        ('tk-done', 't1', 'T03', 'dev-a', '已完成项', 'done', NULL, 1000, 1200)",
                [],
            )
            .unwrap();
            db.execute(
                "INSERT INTO team_task_attempts(id, team_id, task_id, session_id, queue_id, kind, digest, queued_at, write_state, confirmed_at)
                 VALUES (?1, 't1', 'tk-run', 'dev-a', 'q-task-1', 'assign', 'dig', 1000, 'written', 1050)",
                [full_attempt],
            )
            .unwrap();
            // 2. 運行中驗證
            db.execute(
                "INSERT INTO team_verify(id, team, name, tree, resource, status, finished, data)
                 VALUES (?1, 't1', '后端测试', 'abc', 'cpu', 'running', NULL, '{}')",
                [full_job],
            )
            .unwrap();
            // 3. 未處理評價請求
            db.execute(
                "INSERT INTO team_review_requests(team_id, member_session_id, request_id, created_at)
                 VALUES ('t1', 'dev-a', ?1, 1100)",
                [full_review_req],
            )
            .unwrap();
            // 4. 未處理看守事故 + 待送匣
            db.execute(
                "INSERT INTO team_watchdog_incidents(id, team_id, task_id, attempt_id, kind, since, data, episode)
                 VALUES (?1, 't1', 'tk-run', ?2, 'noProgress', 1150, '{}', 1)",
                params![full_incident, full_attempt],
            )
            .unwrap();
            db.execute(
                "INSERT INTO team_watchdog_outbox(incident_id, team_id, created_at, phase, delivery_no)
                 VALUES (?1, 't1', 1150, 'pending', 0)",
                [full_incident],
            )
            .unwrap();
            // 5. 原統籌佇列中已接受的待送項（由呼叫端收集並傳入）
            let queued = vec![crate::queue::Queued {
                id: "q-lead-1".into(),
                text: "成员「后端A」回报进度".into(),
                at: 1180,
                state: Delivery::Pending,
                origin: Some(QueueOrigin::Team {
                    kind: TeamKind::Notice,
                }),
                group: None,
                group_started: false,
                error: None,
                partial: false,
                team_notice: Some(TeamNoticeDelivery {
                    team_id: "t1".into(),
                    payload: json!({"notice": true}),
                }),
                leader_route: None,
                delivery_origin: None,
                progress_reminder: None,
            }];
            db.execute(
                "INSERT INTO session_queues(id, data) VALUES ('primary', ?1)",
                [serde_json::to_string(&queued).unwrap()],
            )
            .unwrap();
        }
        let queued_deliveries = {
            let db = store.0.lock().unwrap();
            collect_session_queue_deliveries(&db, "t1", "primary").unwrap()
        };

        let live_approval = PendingApprovalItem {
            kind: "approval".into(),
            session_id: "dev-a".into(),
            member_name: "后端A".into(),
            ref_id: "apr-1".into(),
            summary: "Bash: cargo test".into(),
        };
        let pkg = create_handoff_snapshot_with_summary(
            &store,
            CreateHandoffRequest {
                team_id: "t1".into(),
                term_id: "term-1".into(),
                direction: HandoffDirection::Outbound,
                revision: 1,
                as_of_seq: 0,
                source_session_id: "primary".into(),
                target_session_id: "deputy".into(),
                note: "交接重点".into(),
                accepted_pending_deliveries: queued_deliveries,
            },
            CompactSummary::not_found(),
            vec![live_approval],
            2000,
        )
        .unwrap();

        assert_eq!(pkg.inventory.tasks.len(), 2);
        assert_eq!(pkg.inventory.completed_task_count, 1);
        assert_eq!(pkg.inventory.pending_approvals.len(), 2); // live approval + blocked task
        assert_eq!(pkg.inventory.running_verifications.len(), 1);
        assert_eq!(pkg.inventory.pending_reviews.len(), 1);
        assert_eq!(pkg.inventory.watchdog_incidents.len(), 1);
        assert_eq!(pkg.inventory.accepted_pending_deliveries.len(), 2); // session_queue + watchdog_outbox

        // 交接包段落與 show 文字輸出皆完整保留長 ID，不截短。
        let pkg_text = pkg.segments.join("\n");
        for full_id in [full_attempt, full_job, full_review_req, full_incident] {
            assert!(pkg_text.contains(full_id), "交接包段落截短了 ID：{full_id}");
        }

        // IPC 端到端驗證 show（文字與 JSON）與 accept（末段送達後）
        let t_rec = load_team(&store, "t1").unwrap().unwrap();
        let deputy = load_members(&store, "t1")
            .unwrap()
            .into_iter()
            .find(|m| m.session_id == "deputy")
            .unwrap();
        let show_txt = ipc(
            &store,
            &t_rec,
            &deputy,
            &json!({"action": "show", "term": "term-1"}),
        )
        .unwrap();
        assert_eq!(show_txt["ok"], true);
        let rendered = show_txt["text"].as_str().unwrap();
        for full_id in [full_attempt, full_job, full_review_req, full_incident] {
            assert!(
                rendered.contains(full_id),
                "show 文字输出截短了 ID：{full_id}\n{rendered}"
            );
        }

        mark_last_segment_delivered(
            &store,
            "term-1",
            HandoffDirection::Outbound,
            1,
            "q-end",
            now(),
        )
        .unwrap();
        let acc_res = ipc(
            &store,
            &t_rec,
            &deputy,
            &json!({"action": "accept", "term": "term-1", "revision": 1}),
        )
        .unwrap();
        assert_eq!(acc_res["ok"], true);
        assert_eq!(acc_res["alreadyAccepted"], false);
        assert_eq!(acc_res["readyToPublish"], true);
    }

    #[tokio::test]
    async fn blocking_summary_reads_primary_for_outbound_and_deputy_for_inbound() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let app_dir = dir.path().join("repo");
        std::fs::create_dir_all(&app_dir).unwrap();
        let project = store
            .add_project("测试项目", app_dir.to_str().unwrap())
            .unwrap();
        let native = Arc::new(crate::native::Native::new(
            dir.path().join("claude"),
            dir.path().join("codex"),
        ));
        let sessions = Arc::new(Manager::new(
            dir.path().join("replay"),
            store.clone(),
            native.clone(),
        ));
        let folder = native
            .projects_dir()
            .join(crate::native::encode_cwd(&project.path));
        std::fs::create_dir_all(&folder).unwrap();

        let write_claude_log = |conv: &str, text: &str| {
            let path = folder.join(format!("{conv}.jsonl"));
            let content = [
                json!({"type":"user","isCompactSummary":true,"uuid":"sum-1","timestamp":"2026-12-07T01:00:00Z","message":{"role":"user","content":text}}),
                json!({"type":"user","uuid":"u-1","parentUuid":"sum-1","timestamp":"2026-12-07T01:05:00Z","message":{"role":"user","content":"压后第一轮"}}),
            ]
            .iter()
            .map(|v| format!("{v}\n"))
            .collect::<String>();
            std::fs::write(path, content).unwrap();
        };

        for (sid, conv, summary_text) in [
            (
                "primary",
                "11111111-1111-4111-8111-111111111111",
                "原统筹的离线压缩摘要",
            ),
            (
                "deputy",
                "22222222-2222-4222-8222-222222222222",
                "临时统筹的离线压缩摘要",
            ),
        ] {
            write_claude_log(conv, summary_text);
            let mut info = crate::teams::tests::session_info(sid, None, 1000);
            info.project_id = project.id.clone();
            info.agent = "claude".into();
            info.title = sid.into();
            info.status = "ended".into();
            info.agent_session_id = Some(conv.into());
            store.save_session(&info).unwrap();
        }

        let outbound =
            read_session_compact_summary_from(Arc::clone(&sessions), Arc::clone(&store), "primary")
                .await;
        assert_eq!(outbound.status, CompactSummaryStatus::Available);
        assert_eq!(outbound.text.as_deref(), Some("原统筹的离线压缩摘要"));
        assert_eq!(outbound.uncovered_turns, Some(1));
        assert!(outbound.count_exact);

        let inbound =
            read_session_compact_summary_from(Arc::clone(&sessions), Arc::clone(&store), "deputy")
                .await;
        assert_eq!(inbound.status, CompactSummaryStatus::Available);
        assert_eq!(inbound.text.as_deref(), Some("临时统筹的离线压缩摘要"));
        assert_eq!(inbound.uncovered_turns, Some(1));
        assert!(inbound.count_exact);
    }

    #[test]
    fn generate_draft_checks_quota_and_reconciles_exit_without_losing_manual_text() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let app_dir = dir.path().join("repo");
        std::fs::create_dir_all(&app_dir).unwrap();
        let project = store
            .add_project("草稿项目", app_dir.to_str().unwrap())
            .unwrap();
        let native = Arc::new(crate::native::Native::new(
            dir.path().join("claude"),
            dir.path().join("codex"),
        ));
        let sessions = Manager::new(dir.path().join("replay"), store.clone(), native);
        insert_team(&store, &team("t-draft")).unwrap();
        insert_member(
            &store,
            &sample_member("t-draft", "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        let mut primary_info = crate::teams::tests::session_info("primary", None, 1000);
        primary_info.project_id = project.id;
        primary_info.agent = "claude".into();
        primary_info.title = "原统筹".into();
        primary_info.status = "ended".into();
        store.save_session(&primary_info).unwrap();

        // 1. 額度已耗盡時直接回 409 quota_exhausted，不啟動 CLI。
        let quota = crate::quota::Quota::default();
        quota.set_reading_for_test(crate::quota::Reading {
            agent: "claude".into(),
            kind: "five_hour".into(),
            used: 100.0,
            resets_at: Some(9_000_000),
            at: 1000,
            window_minutes: Some(300),
        });
        let q_err = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-draft",
            GenerateDraftRequest {
                request_id: "req-q".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(0),
                auth: test_auth(),
            },
            2000,
        )
        .unwrap_err();
        assert_eq!(q_err.code, "quota_exhausted");

        // 2. 會話未運行（無法確認空閒）時回 409 leader_busy 帶 blocker unknown。
        let empty_quota = crate::quota::Quota::default();
        let busy_err = generate_draft_with(
            &sessions,
            &store,
            &empty_quota,
            "t-draft",
            GenerateDraftRequest {
                request_id: "req-busy".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(0),
                auth: test_auth(),
            },
            2000,
        )
        .unwrap_err();
        assert_eq!(busy_err.code, "leader_busy");
        assert!(busy_err.blockers.iter().any(|b| b.code == "unknown"));

        // 3. 先有人工文字，進入 writing 後若統籌會話已退出，reconcile_writing_draft 立即收尾成 failed 並保留人工文字。
        put_current_draft_with(
            &sessions,
            &store,
            "t-draft",
            PutDraftRequest {
                request_id: "req-manual".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "保留的人工交接文字".into(),
                auth: test_auth(),
            },
            2100,
        )
        .unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_handoff_drafts SET state='writing', revision=2, delivered_at=NULL, expires_at=90000 WHERE team_id='t-draft'",
                [],
            )
            .unwrap();
        assert!(
            reconcile_writing_draft_with(&sessions, &store, &empty_quota, "t-draft", 3000).unwrap()
        );
        let after = get_current_draft(&store, "t-draft", HandoffDirection::Outbound, None, 3100)
            .unwrap()
            .unwrap();
        assert_eq!(after.state, DraftState::Failed);
        assert_eq!(after.text, "保留的人工交接文字");
        assert!(after.error.as_deref().unwrap().contains("退出"));
    }

    // 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
    #[cfg(unix)]
    #[test]
    fn live_runtime_draft_generate_race_timeout_grace_and_input_control_b1_b2_s1_s6_s7() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let app_dir = dir.path().join("repo");
        std::fs::create_dir_all(&app_dir).unwrap();
        let project = store
            .add_project("实机草稿测试", app_dir.to_str().unwrap())
            .unwrap();
        let native = Arc::new(crate::native::Native::new(
            dir.path().join("claude"),
            dir.path().join("codex"),
        ));
        let sessions = Manager::new(dir.path().join("replay"), store.clone(), native);
        let mut t_rec = team("t-live");
        t_rec.project_id = project.id.clone();
        insert_team(&store, &t_rec).unwrap();
        let mut lead = sample_member(
            "t-live",
            &new_pending_session_id(),
            "原统筹",
            "leader",
            false,
            0,
        );
        let fake = dir.path().join("agy");
        std::fs::write(
            &fake,
            "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1.5.25; exit; fi\nexec sleep 60\n",
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
        sessions.set_executable("agy", fake.to_str()).unwrap();
        lead.agent = "agy".into();
        insert_member(&store, &lead).unwrap();

        let (lead_sid, _) = ensure_member_running(&sessions, &store, &t_rec, &mut lead).unwrap();
        let rt = running_runtime(&sessions, &lead_sid).unwrap();
        let statusline = sessions.statusline_dir().unwrap();
        std::fs::create_dir_all(&statusline).unwrap();
        std::fs::write(statusline.join(format!("{lead_sid}.json")),json!({"at":now(),"product":"antigravity","conversation_id":Uuid::new_v4().to_string(),"agent_state":"idle"}).to_string()).unwrap();
        struct Stop<'a>(&'a Manager, &'a str);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                let _ = self.0.terminate(self.1);
            }
        }
        let _stop = Stop(&sessions, &lead_sid);
        *rt.cli.lock().unwrap() = Some((CliState::Idle, 5_000));
        let quota = crate::quota::Quota::default();

        // 另一裝置持有該會話輸入權時，服務層強制拒絕 PUT 與 generate（409 control_required）。
        rt.attend(crate::sessions::Attendee {
            id: "att-other".into(),
            device: "cred-other".into(),
            name: "其他设备".into(),
            agent: None,
            client: None,
            active: true,
            since: 8_000,
            page: Some("page-other".into()),
            owner_key: Some("owner-other".into()),
        });
        rt.claim_control("att-other", true);
        let denied_put = put_current_draft_with(
            &sessions,
            &store,
            "t-live",
            PutDraftRequest {
                request_id: "req-denied-put".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "无权写入".into(),
                auth: test_auth(),
            },
            9_000,
        )
        .unwrap_err();
        assert_eq!(denied_put.code, "control_required");
        let denied_gen = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-denied-gen".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(0),
                auth: test_auth(),
            },
            9_000,
        )
        .unwrap_err();
        assert_eq!(denied_gen.code, "control_required");

        // 切換為本裝置取得輸入權。
        rt.attend(crate::sessions::Attendee {
            id: "att-1".into(),
            device: "cred-1".into(),
            name: "当前设备".into(),
            agent: None,
            client: None,
            active: true,
            since: 9_100,
            page: Some("page-1".into()),
            owner_key: Some("owner-1".into()),
        });
        rt.claim_control("att-1", true);
        put_current_draft_with(
            &sessions,
            &store,
            "t-live",
            PutDraftRequest {
                request_id: "req-seed".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: 0,
                text: "上次人工草稿".into(),
                auth: test_auth(),
            },
            9_500,
        )
        .unwrap();

        // 競態測試：另一處正持有 runtime.queue 鎖時，generate 透過 try_lock 立即返回 busy，不阻塞、不死鎖。
        {
            let _held_q = rt.queue.lock().unwrap();
            let err = generate_draft_with(
                &sessions,
                &store,
                &quota,
                "t-live",
                GenerateDraftRequest {
                    request_id: "req-qlock".into(),
                    direction: HandoffDirection::Outbound,
                    term_id: None,
                    expected_epoch: 0,
                    expected_draft_revision: Some(1),
                    auth: test_auth(),
                },
                9_800,
            )
            .unwrap_err();
            assert_eq!(err.code, "leader_busy");
            assert!(err.blockers.iter().any(|b| b.code == "unknown"));
        }

        // 競態測試：佇列中已有 Sending 項目時立即返回 busy 且絕不重入死鎖。
        {
            let mut q = rt.queue.lock().unwrap();
            let item = q.push("占用的消息", 9_850).unwrap();
            let _ = q.start(&item.id).unwrap();
        }
        let sending_err = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-sending".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(1),
                auth: test_auth(),
            },
            9_900,
        )
        .unwrap_err();
        assert_eq!(sending_err.code, "leader_busy");
        assert!(sending_err.blockers.iter().any(|b| b.code == "sending"));
        {
            let mut q = rt.queue.lock().unwrap();
            let ids: Vec<String> = q.items().iter().map(|i| i.id.clone()).collect();
            for id in ids {
                let _ = q.finish(&id, None);
            }
        }

        // 空閒執行中 runtime 成功產生草稿：只入列 1 份固定提示、狀態 writing、重送冪等。
        let g1 = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-gen-1".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(1),
                auth: test_auth(),
            },
            10_000,
        )
        .unwrap();
        assert_eq!(g1.state, DraftState::Writing);
        assert_eq!(g1.revision, 2);
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);
        let qid1 = rt.queue.lock().unwrap().items()[0].id.clone();

        // 同 requestId 重送冪等，不另排第二份提示。
        let g1_dup = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-gen-1".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(1),
                auth: test_auth(),
            },
            10_500,
        )
        .unwrap();
        assert_eq!(g1_dup, g1);
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);

        // 模擬提示於 12_000 送進 CLI（離開佇列並記下 delivered_at）。
        {
            let mut q = rt.queue.lock().unwrap();
            let _ = q.remove(&qid1).unwrap();
        }
        assert!(mark_draft_prompt_delivered(&store, "t-live", &g1.draft_id, 12_000).unwrap());

        // 剛送出 500ms 內，rt.cli 仍是送出前的舊 Idle (5_000)，reconcile 絕不誤判為本輪已結束！
        assert!(
            !reconcile_writing_draft_with(&sessions, &store, &quota, "t-live", 12_500).unwrap()
        );

        // CLI 進入 Busy 撰寫超過 120 秒（直到 300_000，已歷時近 5 分鐘），GET 與 reconcile 皆保持 writing！
        *rt.cli.lock().unwrap() = Some((CliState::Busy, 13_000));
        assert!(
            !reconcile_writing_draft_with(&sessions, &store, &quota, "t-live", 300_000).unwrap()
        );
        let still_writing =
            get_current_draft(&store, "t-live", HandoffDirection::Outbound, None, 300_000)
                .unwrap()
                .unwrap();
        assert_eq!(still_writing.state, DraftState::Writing);
        // 撰寫超過 120 秒後呼叫 team handoff draft 依然成功寫回！
        let submitted = submit_draft_from_cli(
            &store,
            "t-live",
            &lead_sid,
            &g1.draft_id,
            g1.revision,
            "1. 进度与关键决定：耗时超过两分钟后正常写回。",
            310_000,
        )
        .unwrap();
        assert_eq!(submitted.state, DraftState::Ready);
        assert_eq!(submitted.revision, 3);

        // 未接手超時測試：重新產生一筆草稿（400_000），提示留在佇列 Pending 超過 120 秒（530_000）：
        *rt.cli.lock().unwrap() = Some((CliState::Idle, 315_000));
        let g2 = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-gen-2".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(3),
                auth: test_auth(),
            },
            400_000,
        )
        .unwrap();
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);
        // 未接手超過 120 秒：寫回被拒。
        assert_eq!(
            submit_draft_from_cli(
                &store,
                "t-live",
                &lead_sid,
                &g2.draft_id,
                g2.revision,
                "迟到",
                530_000
            )
            .unwrap_err()
            .code,
            "stale_revision"
        );
        // 未接手過期後重新產生：必須撤回舊提示，佇列嚴格只留 1 份新提示！
        let g3 = generate_draft_with(
            &sessions,
            &store,
            &quota,
            "t-live",
            GenerateDraftRequest {
                request_id: "req-gen-3".into(),
                direction: HandoffDirection::Outbound,
                term_id: None,
                expected_epoch: 0,
                expected_draft_revision: Some(g2.revision),
                auth: test_auth(),
            },
            530_000,
        )
        .unwrap();
        assert_ne!(g3.draft_id, g2.draft_id);
        assert_eq!(
            rt.queue.lock().unwrap().items().len(),
            1,
            "过期重产时必须先撤回旧提示，不得同时存在两份"
        );
        let qid3 = rt.queue.lock().unwrap().items()[0].id.clone();

        // 本輪真的結束未寫回：送進 CLI（535_000），之後 CLI 回到新 Idle（540_000 > 535_000）→ 立即轉 failed 且保留上次文字！
        {
            let mut q = rt.queue.lock().unwrap();
            let _ = q.remove(&qid3).unwrap();
        }
        mark_draft_prompt_delivered(&store, "t-live", &g3.draft_id, 535_000).unwrap();
        *rt.cli.lock().unwrap() = Some((CliState::Idle, 540_000));
        assert!(
            reconcile_writing_draft_with(&sessions, &store, &quota, "t-live", 540_500).unwrap()
        );
        let ended = get_current_draft(&store, "t-live", HandoffDirection::Outbound, None, 541_000)
            .unwrap()
            .unwrap();
        assert_eq!(ended.state, DraftState::Failed);
        assert_eq!(ended.text, "1. 进度与关键决定：耗时超过两分钟后正常写回。");

        let _ = sessions.terminate(&lead_sid);
    }
}
