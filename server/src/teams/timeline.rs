//! 團隊時間線的只讀投影（`GET /api/v1/teams/{id}/timeline`）。
//!
//! - 在一個讀取交易裡讀出投影所需的資料列（`load_timeline_input`），絕不讀取對話紀錄全文、任務 `prompt`、
//!   派送 `body`、審批 `detail` 或驗證 `tail`；
//! - `project` 是純函式，只依已記錄的結構化資料算出時間線快照，沒有結束時間就不補；
//! - `text` 與 `summary` 一律去除換行並截斷至最多 200 字。

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use axum::extract::rejection::QueryRejection;
use rusqlite::types::ValueRef;
use sha2::{Digest, Sha256};

use super::*;

pub(super) const TIMELINE_SCHEMA: u32 = 1;
const DAY_MS: u64 = 86_400_000;
const MAX_SPAN_MS: u64 = 31 * DAY_MS;
const MAX_ITEMS: usize = 2_000;
const TEXT_MAX_CHARS: usize = 200;
const REPORT_DEDUP_LOOKBACK_MS: u64 = watchdog::REPORTED_TURN_WINDOW_MS;
const LEFT_MEMBER_FALLBACK: &str = "已离开的成员";

// ───────────────────────────── SQL 查詢常數 ─────────────────────────────

pub(super) const SQL_LAST_SEQ: &str =
    "SELECT COALESCE(MAX(seq), 0) FROM team_events WHERE team_id = ?1";

pub(super) const SQL_EARLIEST_EVENT: &str =
    "SELECT MIN(created_at) FROM team_events WHERE team_id = ?1";

pub(super) const SQL_SESSION_ALIASES: &str =
    "SELECT previous_id, current_id FROM team_review_session_aliases WHERE team_id = ?1";

pub(super) const SQL_TASKS: &str =
    "SELECT id, code, title, status, assignee_session_id, rework_of, finished_at, stage, review_of
     FROM team_tasks
     WHERE team_id = ?1
     ORDER BY created_at ASC, rowid ASC";

pub(super) const SQL_ATTEMPTS: &str =
    "SELECT a.id, a.task_id, a.session_id, a.written_at, a.confirmed_at, w.concluded_at
     FROM team_task_attempts a
     LEFT JOIN team_watchdog_work w ON w.attempt_id = a.id
     WHERE a.team_id = ?1
     ORDER BY a.rowid ASC";

pub(super) const SQL_LINK_EVENTS: &str =
    "SELECT seq, kind, session_id, task_id, created_at, payload_json
     FROM team_events
     WHERE team_id = ?1
       AND kind IN ('dispatch', 'task_done', 'task_progress', 'task_blocked', 'member_update', 'user_msg')
       AND created_at >= ?2 AND created_at <= ?3";

pub(super) const SQL_APPROVAL_EVENTS: &str =
    "SELECT seq, session_id, created_at,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.approvalId') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.tool') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.summary') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.questions[0].question') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.resolved') END,
            CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.resolvedAt') END
     FROM team_events
     WHERE team_id = ?1 AND kind = 'approval' AND created_at <= ?2";

pub(super) const SQL_SHARED_WAITS: &str =
    "SELECT id, question, source_session_id, state, created_at, resolved_at
     FROM team_waits
     WHERE team_id = ?1";

pub(super) const SQL_VERIFIES: &str = "SELECT id, name, status, finished,
            CASE WHEN json_valid(data) THEN json_extract(data, '$.queuedAt') END,
            CASE WHEN json_valid(data) THEN json_extract(data, '$.startedAt') END,
            CASE WHEN json_valid(data) THEN json_extract(data, '$.finishedAt') END
     FROM team_verify
     WHERE team = ?1 AND json_valid(data) = 1";

pub(super) const SQL_BATCHES: &str = "SELECT id, title, status, started_at, ended_at
     FROM team_batches
     WHERE team_id = ?1";

pub(super) const SQL_REQUIREMENTS: &str = "SELECT id, title, status, created_at, finished_at
     FROM team_requirements
     WHERE team_id = ?1";

pub(super) const SQL_LEADER_TERMS: &str =
    "SELECT primary_session_id, deputy_session_id, started_at, ended_at
     FROM team_leader_terms
     WHERE team_id = ?1";

pub(super) const SQL_HISTORICAL_NAME_EVENTS: &str = "SELECT kind, session_id, payload_json
     FROM team_events
     WHERE team_id = ?1 AND kind IN ('system', 'dispatch', 'user_msg')
     ORDER BY created_at ASC, seq ASC";

// ───────────────────────────── 輸入（原始資料列） ─────────────────────────────

#[derive(Debug, Clone, Default)]
pub(super) struct TimelineInput {
    pub team_id: String,
    pub revision: u64,
    pub last_seq: i64,
    pub earliest_event_at: Option<u64>,
    pub primary_leader: Option<String>,
    pub effective_leader: Option<String>,
    pub leader_sessions: HashSet<String>,
    pub leader_terms: Vec<TimelineLeaderTerm>,
    pub session_aliases: HashMap<String, String>,
    pub members: Vec<TimelineMemberInput>,
    pub historical_members: BTreeMap<String, HistoricalMember>,
    pub tasks: Vec<TimelineTaskRow>,
    pub attempts: Vec<TimelineAttemptRow>,
    pub link_events: Vec<TimelineEventRow>,
    pub approvals: Vec<TimelineApprovalRow>,
    pub shared_waits: Vec<TimelineSharedWaitRow>,
    pub verifies: Vec<TimelineVerifyRow>,
    pub batches: Vec<TimelineBatchRow>,
    pub requirements: Vec<TimelineRequirementRow>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineLeaderTerm {
    pub primary_session_id: String,
    pub deputy_session_id: Option<String>,
    pub started_at: Option<u64>,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineMemberInput {
    pub session_id: String,
    pub name: String,
    pub role: String,
    pub agent: String,
    pub color_index: Option<u8>,
}

#[derive(Debug, Clone, Default)]
pub(super) struct HistoricalMember {
    pub name: Option<String>,
    pub role: String,
    pub agent: String,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineTaskRow {
    pub id: String,
    pub code: String,
    pub title: String,
    pub status: String,
    pub assignee: Option<String>,
    pub rework_of: Option<String>,
    pub finished_at: Option<u64>,
    pub stage: Option<String>,
    pub review_of: Option<String>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineAttemptRow {
    pub id: String,
    pub task_id: String,
    pub session_id: String,
    pub written_at: Option<u64>,
    pub confirmed_at: Option<u64>,
    pub concluded_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineEventRow {
    pub seq: i64,
    pub kind: String,
    pub session_id: Option<String>,
    pub task_id: Option<String>,
    pub created_at: u64,
    pub target_session_id: Option<String>,
    pub task_code: Option<String>,
    pub text: String,
    pub work_kind: Option<String>,
    pub attempt_id: Option<String>,
    pub conclusion_key: Option<String>,
    pub reply_key: Option<String>,
    pub incident_id: Option<String>,
    pub auto_projected: bool,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineApprovalRow {
    pub seq: i64,
    pub approval_id: String,
    pub session_id: Option<String>,
    pub kind: &'static str,
    pub summary: String,
    pub created_at: u64,
    pub resolved: bool,
    pub resolved_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineSharedWaitRow {
    pub id: String,
    pub question: String,
    pub source_session_id: Option<String>,
    pub state: String,
    pub created_at: u64,
    pub resolved_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineVerifyRow {
    pub id: String,
    pub name: String,
    pub status: String,
    pub queued_at: Option<u64>,
    pub started_at: Option<u64>,
    pub finished_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineBatchRow {
    pub id: String,
    pub title: String,
    pub status: String,
    pub started_at: u64,
    pub ended_at: Option<u64>,
}

#[derive(Debug, Clone)]
pub(super) struct TimelineRequirementRow {
    pub id: String,
    pub title: String,
    pub status: String,
    pub created_at: u64,
    pub finished_at: Option<u64>,
}

// ───────────────────────────── 輸出（JSON 協議） ─────────────────────────────

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineSnapshot {
    pub schema: u32,
    pub team_id: String,
    pub as_of: u64,
    pub revision: u64,
    pub last_seq: i64,
    pub digest: String,
    pub from: u64,
    pub to: u64,
    pub earliest: Option<u64>,
    pub truncated: bool,
    pub members: Vec<TimelineMember>,
    pub segments: Vec<TimelineSegment>,
    pub links: Vec<TimelineLink>,
    pub waits: Vec<TimelineWait>,
    pub verifies: Vec<TimelineVerify>,
    pub marks: Vec<TimelineMark>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineMember {
    pub session_id: String,
    pub name: String,
    pub role: String,
    pub agent: String,
    pub color_index: Option<u8>,
    pub left: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineSegment {
    pub id: String,
    pub session_id: String,
    pub task_id: String,
    pub task_code: String,
    pub title: String,
    pub stage: Option<&'static str>,
    pub rework_of: Option<String>,
    pub start: u64,
    pub end: Option<u64>,
    pub open: bool,
    pub task_status: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineLink {
    pub seq: i64,
    pub kind: &'static str,
    pub from: String,
    pub to: String,
    pub at: u64,
    pub task_code: Option<String>,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineWait {
    pub id: String,
    pub kind: &'static str,
    pub session_id: Option<String>,
    pub start: u64,
    pub end: Option<u64>,
    pub open: bool,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineVerify {
    pub id: String,
    pub name: String,
    pub status: String,
    pub start: u64,
    pub end: Option<u64>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineMark {
    pub kind: &'static str,
    #[serde(rename = "ref")]
    pub ref_id: String,
    pub title: String,
    pub at: u64,
}

// ───────────────────────────── 純函式投影 ─────────────────────────────

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct TimelineQuery {
    pub from: Option<u64>,
    pub to: Option<u64>,
}

pub(super) fn resolve_window(
    query: &TimelineQuery,
    now_ms: u64,
) -> std::result::Result<(u64, u64), ApiError> {
    let to = query.to.unwrap_or(now_ms);
    let from = query.from.unwrap_or_else(|| to.saturating_sub(DAY_MS));
    if from >= to || to - from > MAX_SPAN_MS {
        return Err(ApiError::bad("查询参数无效"));
    }
    Ok((from, to))
}

/// 去除換行並摺疊連續空白，超過 `max_chars` 字時截短並於尾端補「…」，總字數不超過 `max_chars`。
pub(super) fn clip_one_line(raw: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    let flat = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= max_chars {
        return flat;
    }
    if max_chars == 1 {
        return "…".to_string();
    }
    let mut clipped: String = flat.chars().take(max_chars - 1).collect();
    clipped.truncate(clipped.trim_end().len());
    clipped.push('…');
    clipped
}

fn nonempty(value: &Option<String>) -> Option<&str> {
    value.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

fn resolve_alias<'a>(aliases: &'a HashMap<String, String>, raw: &'a str) -> &'a str {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "user" {
        return trimmed;
    }
    let mut cur = trimmed;
    for _ in 0..8 {
        match aliases.get(cur) {
            Some(next) if next != cur => cur = next.as_str(),
            _ => break,
        }
    }
    cur
}

fn interval_intersects(
    start: u64,
    end: Option<u64>,
    open: bool,
    from: u64,
    to: u64,
    now_ms: u64,
) -> bool {
    if let Some(end) = end {
        start <= to && end >= from
    } else if open {
        start <= to && now_ms.max(start) >= from
    } else {
        start >= from && start <= to
    }
}

fn task_stage(task: &TimelineTaskRow) -> Option<&'static str> {
    if let Some(stage) = flow_records::stored_stage(task.stage.as_deref()) {
        return Some(stage);
    }
    nonempty(&task.review_of).map(|_| "review")
}

fn leader_at<'a>(input: &'a TimelineInput, at: u64) -> Option<&'a str> {
    for term in &input.leader_terms {
        if term.started_at.is_some_and(|start| start <= at)
            && term.ended_at.map_or(true, |end| at <= end)
        {
            if let Some(deputy) = nonempty(&term.deputy_session_id) {
                return Some(resolve_alias(&input.session_aliases, deputy));
            }
        }
    }
    nonempty(&input.primary_leader)
        .or_else(|| nonempty(&input.effective_leader))
        .map(|sid| resolve_alias(&input.session_aliases, sid))
        .or_else(|| {
            input
                .members
                .iter()
                .find(|m| m.role == "leader")
                .map(|m| m.session_id.as_str())
        })
}

fn note_earliest(earliest: &mut Option<u64>, candidate: Option<u64>) {
    if let Some(ts) = candidate {
        *earliest = Some(match *earliest {
            Some(cur) => cur.min(ts),
            None => ts,
        });
    }
}

struct WindowProjection {
    earliest: Option<u64>,
    truncated: bool,
    segments: Vec<TimelineSegment>,
    links: Vec<TimelineLink>,
    waits: Vec<TimelineWait>,
}

fn project_window(input: &TimelineInput, from: u64, to: u64, now_ms: u64) -> WindowProjection {
    let mut earliest = input.earliest_event_at;
    let norm = |sid: &str| -> String { resolve_alias(&input.session_aliases, sid).to_string() };

    let mut leader_set: HashSet<String> = input.leader_sessions.iter().map(|s| norm(s)).collect();
    for m in &input.members {
        if m.role == "leader" {
            leader_set.insert(norm(&m.session_id));
        }
    }

    let tasks_by_id: HashMap<&str, &TimelineTaskRow> = input
        .tasks
        .iter()
        .map(|task| (task.id.as_str(), task))
        .collect();

    // 1. segments：一次送達一段，按任務分組決定每段的終點。
    let mut delivered_by_task: HashMap<&str, Vec<(u64, usize, &TimelineAttemptRow)>> =
        HashMap::new();
    for (order, attempt) in input.attempts.iter().enumerate() {
        let Some(start) = attempt.confirmed_at.or(attempt.written_at) else {
            continue;
        };
        note_earliest(&mut earliest, Some(start));
        delivered_by_task
            .entry(attempt.task_id.as_str())
            .or_default()
            .push((start, order, attempt));
    }
    for list in delivered_by_task.values_mut() {
        list.sort_by_key(|(start, order, _)| (*start, *order));
    }

    let mut segments = Vec::new();
    for task in &input.tasks {
        let Some(delivered) = delivered_by_task.get(task.id.as_str()) else {
            continue;
        };
        let stage = task_stage(task);
        let rework_of = nonempty(&task.rework_of).map(str::to_string);
        let title = clip_one_line(&task.title, TEXT_MAX_CHARS);
        let in_progress = matches!(task.status.as_str(), "running" | "waiting_approval");
        let task_finished_at = matches!(task.status.as_str(), "done" | "cancelled")
            .then_some(task.finished_at)
            .flatten();

        for (idx, &(start, _, attempt)) in delivered.iter().enumerate() {
            let is_last = idx + 1 == delivered.len();
            let next_start = (!is_last).then(|| delivered[idx + 1].0);
            let raw_end = attempt
                .concluded_at
                .or(next_start)
                .or_else(|| is_last.then_some(task_finished_at).flatten());
            let end = raw_end.map(|e| e.max(start));
            let open = end.is_none() && is_last && in_progress;
            if !interval_intersects(start, end, open, from, to, now_ms) {
                continue;
            }
            segments.push(TimelineSegment {
                id: attempt.id.clone(),
                session_id: norm(&attempt.session_id),
                task_id: task.id.clone(),
                task_code: task.code.clone(),
                title: title.clone(),
                stage,
                rework_of: rework_of.clone(),
                start,
                end,
                open,
                task_status: task.status.clone(),
            });
        }
    }

    let mut truncated = false;
    if segments.len() > MAX_ITEMS {
        truncated = true;
        // 超過上限時保留較新的時段（進行中優先，其次看終點與起點）。
        segments.sort_by(|a, b| {
            let recency = |seg: &TimelineSegment| -> (u64, u64) {
                let edge = if seg.open {
                    u64::MAX
                } else {
                    seg.end.unwrap_or(seg.start)
                };
                (edge, seg.start)
            };
            recency(a).cmp(&recency(b)).then_with(|| a.id.cmp(&b.id))
        });
        let keep_from = segments.len() - MAX_ITEMS;
        segments = segments.split_off(keep_from);
    }
    segments.sort_by(|a, b| {
        a.start
            .cmp(&b.start)
            .then_with(|| a.end.unwrap_or(u64::MAX).cmp(&b.end.unwrap_or(u64::MAX)))
            .then_with(|| a.id.cmp(&b.id))
    });

    // 2. links：dispatch、去重後的 report、user。
    let mut events_sorted: Vec<&TimelineEventRow> = input.link_events.iter().collect();
    events_sorted.sort_by_key(|ev| (ev.created_at, ev.seq));

    let mut explicit_conclusion_keys: HashSet<&str> = HashSet::new();
    let mut explicit_reply_keys: HashSet<&str> = HashSet::new();
    let mut unkeyed_attempt_times: HashMap<&str, Vec<u64>> = HashMap::new();
    let mut unkeyed_done_times: HashMap<(String, String), Vec<u64>> = HashMap::new();
    let mut dispatch_times_by_task: HashMap<&str, Vec<u64>> = HashMap::new();

    for ev in &events_sorted {
        note_earliest(&mut earliest, Some(ev.created_at));
        if ev.kind == "dispatch" {
            if let Some(tid) = nonempty(&ev.task_id) {
                dispatch_times_by_task
                    .entry(tid)
                    .or_default()
                    .push(ev.created_at);
            }
            continue;
        }
        let is_explicit_report =
            matches!(
                ev.kind.as_str(),
                "task_done" | "task_progress" | "task_blocked"
            ) || (ev.kind == "member_update" && !ev.auto_projected && is_conclusion_event(ev));
        if !is_explicit_report {
            continue;
        }
        let mut has_key = false;
        if let Some(key) = nonempty(&ev.conclusion_key) {
            explicit_conclusion_keys.insert(key);
            has_key = true;
        }
        if let Some(key) = nonempty(&ev.reply_key) {
            explicit_reply_keys.insert(key);
            has_key = true;
        }
        // 舊事件未帶 conclusionKey／replyKey 時，才退回按時間窗配對其後第一筆自動投影回合結論。
        if !has_key {
            if matches!(ev.kind.as_str(), "task_done" | "member_update") {
                if let Some(aid) = nonempty(&ev.attempt_id) {
                    unkeyed_attempt_times
                        .entry(aid)
                        .or_default()
                        .push(ev.created_at);
                }
            }
            if ev.kind == "task_done" {
                if let (Some(sid), Some(tid)) = (nonempty(&ev.session_id), nonempty(&ev.task_id)) {
                    unkeyed_done_times
                        .entry((norm(sid), tid.to_string()))
                        .or_default()
                        .push(ev.created_at);
                }
            }
        }
    }

    let mut seen_conclusion_keys: HashSet<&str> = HashSet::new();
    let mut seen_reply_keys: HashSet<&str> = HashSet::new();
    let mut seen_incident_ids: HashSet<&str> = HashSet::new();
    let mut links = Vec::new();

    for ev in events_sorted {
        let task_row = nonempty(&ev.task_id).and_then(|tid| tasks_by_id.get(tid).copied());
        let task_code = nonempty(&ev.task_code)
            .map(str::to_string)
            .or_else(|| task_row.map(|t| t.code.clone()));

        match ev.kind.as_str() {
            "dispatch" => {
                if ev.created_at < from || ev.created_at > to {
                    continue;
                }
                let from_actor = nonempty(&ev.session_id)
                    .map(|s| norm(s))
                    .or_else(|| leader_at(input, ev.created_at).map(str::to_string))
                    .unwrap_or_else(|| "user".to_string());
                let Some(to_actor) = nonempty(&ev.target_session_id)
                    .or_else(|| task_row.and_then(|t| nonempty(&t.assignee)))
                    .map(|s| norm(s))
                    .filter(|target| !target.is_empty() && target != &from_actor)
                else {
                    continue;
                };
                links.push(TimelineLink {
                    seq: ev.seq,
                    kind: "dispatch",
                    from: from_actor,
                    to: to_actor,
                    at: ev.created_at,
                    task_code,
                    text: clip_one_line(&ev.text, TEXT_MAX_CHARS),
                });
            }
            "user_msg" => {
                if ev.created_at < from || ev.created_at > to {
                    continue;
                }
                let Some(to_actor) = nonempty(&ev.target_session_id)
                    .or_else(|| nonempty(&ev.session_id))
                    .map(|s| norm(s))
                    .or_else(|| leader_at(input, ev.created_at).map(str::to_string))
                    .filter(|target| !target.is_empty() && target != "user")
                else {
                    continue;
                };
                links.push(TimelineLink {
                    seq: ev.seq,
                    kind: "user",
                    from: "user".to_string(),
                    to: to_actor,
                    at: ev.created_at,
                    task_code,
                    text: clip_one_line(&ev.text, TEXT_MAX_CHARS),
                });
            }
            "task_done" | "task_progress" | "task_blocked" | "member_update" => {
                if ev.kind == "member_update" && !is_conclusion_event(ev) {
                    continue;
                }
                let Some(raw_from) = nonempty(&ev.session_id) else {
                    continue;
                };
                let from_sid = norm(raw_from);
                if leader_set.contains(&from_sid) {
                    continue;
                }
                let Some(to_sid) = leader_at(input, ev.created_at)
                    .map(str::to_string)
                    .filter(|lead| lead != &from_sid)
                else {
                    continue;
                };

                // 去重：同一結論（含顯式回報與緊接其後的自動投影回合結論）只保留一筆。
                if ev.auto_projected {
                    if nonempty(&ev.conclusion_key)
                        .is_some_and(|k| explicit_conclusion_keys.contains(k))
                        || nonempty(&ev.reply_key).is_some_and(|k| explicit_reply_keys.contains(k))
                    {
                        continue;
                    }
                    let consumed_unkeyed_attempt = nonempty(&ev.attempt_id).is_some_and(|aid| {
                        unkeyed_attempt_times.get_mut(aid).is_some_and(|times| {
                            if let Some(pos) = times.iter().position(|&t| {
                                t <= ev.created_at
                                    && ev.created_at.saturating_sub(t) <= REPORT_DEDUP_LOOKBACK_MS
                            }) {
                                times.remove(pos);
                                true
                            } else {
                                false
                            }
                        })
                    });
                    if consumed_unkeyed_attempt {
                        continue;
                    }
                    if let Some(tid) = nonempty(&ev.task_id) {
                        let key = (from_sid.clone(), tid.to_string());
                        let consumed_unkeyed_done =
                            unkeyed_done_times.get_mut(&key).is_some_and(|times| {
                                if let Some(pos) = times.iter().position(|&t_done| {
                                    if t_done > ev.created_at
                                        || ev.created_at.saturating_sub(t_done)
                                            > REPORT_DEDUP_LOOKBACK_MS
                                    {
                                        return false;
                                    }
                                    !dispatch_times_by_task.get(tid).is_some_and(|dispatches| {
                                        dispatches.iter().any(|&d| d > t_done && d <= ev.created_at)
                                    })
                                }) {
                                    times.remove(pos);
                                    true
                                } else {
                                    false
                                }
                            });
                        if consumed_unkeyed_done {
                            continue;
                        }
                    }
                }

                if let Some(key) = nonempty(&ev.conclusion_key) {
                    if !seen_conclusion_keys.insert(key) {
                        continue;
                    }
                }
                if let Some(key) = nonempty(&ev.reply_key) {
                    if !seen_reply_keys.insert(key) {
                        continue;
                    }
                }
                if ev.kind == "task_blocked" {
                    if let Some(inc) = nonempty(&ev.incident_id) {
                        if !seen_incident_ids.insert(inc) {
                            continue;
                        }
                    }
                }

                if ev.created_at < from || ev.created_at > to {
                    continue;
                }
                links.push(TimelineLink {
                    seq: ev.seq,
                    kind: "report",
                    from: from_sid,
                    to: to_sid,
                    at: ev.created_at,
                    task_code,
                    text: clip_one_line(&ev.text, TEXT_MAX_CHARS),
                });
            }
            _ => {}
        }
    }

    links.sort_by_key(|link| (link.at, link.seq));
    if links.len() > MAX_ITEMS {
        truncated = true;
        let keep_from = links.len() - MAX_ITEMS;
        links = links.split_off(keep_from);
    }

    // 3. waits：審批與提問（approval 事件）＋共同等待（team_waits）。
    let mut latest_approvals: BTreeMap<&str, &TimelineApprovalRow> = BTreeMap::new();
    for ap in &input.approvals {
        if ap.approval_id.is_empty() {
            continue;
        }
        note_earliest(&mut earliest, Some(ap.created_at));
        match latest_approvals.get(ap.approval_id.as_str()) {
            Some(prev) if prev.seq >= ap.seq => {}
            _ => {
                latest_approvals.insert(ap.approval_id.as_str(), ap);
            }
        }
    }

    let mut waits = Vec::new();
    for ap in latest_approvals.into_values() {
        let start = ap.created_at;
        let (end, open) = if ap.resolved {
            (ap.resolved_at.map(|t| t.max(start)), false)
        } else {
            (None, true)
        };
        if !interval_intersects(start, end, open, from, to, now_ms) {
            continue;
        }
        waits.push(TimelineWait {
            id: format!("approval:{}", ap.approval_id),
            kind: ap.kind,
            session_id: nonempty(&ap.session_id).map(|s| norm(s)),
            start,
            end,
            open,
            summary: clip_one_line(&ap.summary, TEXT_MAX_CHARS),
        });
    }

    for sw in &input.shared_waits {
        let start = sw.created_at;
        note_earliest(&mut earliest, Some(start));
        let (end, open) = if sw.state == "open" {
            (None, true)
        } else {
            (sw.resolved_at.map(|t| t.max(start)), false)
        };
        if !interval_intersects(start, end, open, from, to, now_ms) {
            continue;
        }
        waits.push(TimelineWait {
            id: format!("wait:{}", sw.id),
            kind: "decision",
            session_id: nonempty(&sw.source_session_id).map(|s| norm(s)),
            start,
            end,
            open,
            summary: clip_one_line(&sw.question, TEXT_MAX_CHARS),
        });
    }
    waits.sort_by(|a, b| a.start.cmp(&b.start).then_with(|| a.id.cmp(&b.id)));

    WindowProjection {
        earliest,
        truncated,
        segments,
        links,
        waits,
    }
}

/// 收集此查詢範圍內 `segments`、`links`、`waits` 實際出現的已離開成員會話 ID（維持出現順序且去重）。
fn referenced_left_sessions(input: &TimelineInput, win: &WindowProjection) -> Vec<String> {
    let mut seen_sessions: HashSet<String> = input
        .members
        .iter()
        .map(|m| resolve_alias(&input.session_aliases, &m.session_id).to_string())
        .collect();
    let mut referenced_left: Vec<String> = Vec::new();
    let mut consider_session = |sid: &str| {
        let trimmed = sid.trim();
        if trimmed.is_empty() || trimmed == "user" {
            return;
        }
        if seen_sessions.insert(trimmed.to_string()) {
            referenced_left.push(trimmed.to_string());
        }
    };
    for seg in &win.segments {
        consider_session(&seg.session_id);
    }
    for link in &win.links {
        consider_session(&link.from);
        consider_session(&link.to);
    }
    for wait in &win.waits {
        if let Some(sid) = wait.session_id.as_deref() {
            consider_session(sid);
        }
    }
    referenced_left
}

/// 只讀投影：依輸入資料列與範圍 `[from, to]` 計算時間線快照，不碰資料庫與即時執行緒狀態。
pub(super) fn project(input: &TimelineInput, from: u64, to: u64, now_ms: u64) -> TimelineSnapshot {
    let norm = |sid: &str| -> String { resolve_alias(&input.session_aliases, sid).to_string() };
    let WindowProjection {
        mut earliest,
        truncated,
        segments,
        links,
        waits,
    } = project_window(input, from, to, now_ms);

    // 4. verifies：團隊驗證工作。
    let mut verifies = Vec::new();
    for job in &input.verifies {
        let Some(start) = job.started_at.or(job.queued_at) else {
            continue;
        };
        note_earliest(&mut earliest, Some(start));
        let active = matches!(job.status.as_str(), "queued" | "running");
        let end = (!active)
            .then_some(job.finished_at)
            .flatten()
            .map(|t| t.max(start));
        let open = end.is_none() && active;
        if !interval_intersects(start, end, open, from, to, now_ms) {
            continue;
        }
        verifies.push(TimelineVerify {
            id: job.id.clone(),
            name: clip_one_line(&job.name, TEXT_MAX_CHARS),
            status: job.status.clone(),
            start,
            end,
        });
    }
    verifies.sort_by(|a, b| a.start.cmp(&b.start).then_with(|| a.id.cmp(&b.id)));

    // 5. marks：批次開始、批次合入、需求完成。
    let mut marks = Vec::new();
    for batch in &input.batches {
        if batch.status != "cancelled" {
            note_earliest(&mut earliest, Some(batch.started_at));
            if batch.started_at >= from && batch.started_at <= to {
                marks.push(TimelineMark {
                    kind: "batchStarted",
                    ref_id: batch.id.clone(),
                    title: clip_one_line(&batch.title, TEXT_MAX_CHARS),
                    at: batch.started_at,
                });
            }
        }
        if batch.status == "merged" {
            if let Some(ended_at) = batch.ended_at {
                note_earliest(&mut earliest, Some(ended_at));
                if ended_at >= from && ended_at <= to {
                    marks.push(TimelineMark {
                        kind: "batchMerged",
                        ref_id: batch.id.clone(),
                        title: clip_one_line(&batch.title, TEXT_MAX_CHARS),
                        at: ended_at,
                    });
                }
            }
        }
    }
    for req in &input.requirements {
        note_earliest(&mut earliest, Some(req.created_at));
        if req.status == "done" {
            if let Some(finished_at) = req.finished_at {
                note_earliest(&mut earliest, Some(finished_at));
                if finished_at >= from && finished_at <= to {
                    marks.push(TimelineMark {
                        kind: "requirementDone",
                        ref_id: req.id.clone(),
                        title: clip_one_line(&req.title, TEXT_MAX_CHARS),
                        at: finished_at,
                    });
                }
            }
        }
    }
    let mark_order = |kind: &str| match kind {
        "batchStarted" => 0u8,
        "batchMerged" => 1u8,
        "requirementDone" => 2u8,
        _ => 3u8,
    };
    marks.sort_by(|a, b| {
        a.at.cmp(&b.at)
            .then_with(|| mark_order(a.kind).cmp(&mark_order(b.kind)))
            .then_with(|| a.ref_id.cmp(&b.ref_id))
    });

    // 6. members：現任成員（照團隊順序）＋此範圍內實際出現過的已離開成員（`left: true`）。
    let win_ref = WindowProjection {
        earliest,
        truncated,
        segments,
        links,
        waits,
    };
    let referenced_left = referenced_left_sessions(input, &win_ref);
    let WindowProjection {
        segments,
        links,
        waits,
        ..
    } = win_ref;

    let mut members = Vec::with_capacity(input.members.len() + referenced_left.len());
    let mut seen_sessions: HashSet<String> = HashSet::with_capacity(input.members.len());
    for member in &input.members {
        let sid = norm(&member.session_id);
        if !seen_sessions.insert(sid.clone()) {
            continue;
        }
        members.push(TimelineMember {
            session_id: sid,
            name: member.name.clone(),
            role: member.role.clone(),
            agent: member.agent.clone(),
            color_index: member.color_index,
            left: false,
        });
    }

    for sid in referenced_left {
        let hist = input.historical_members.get(&sid);
        let name = hist
            .and_then(|h| nonempty(&h.name))
            .unwrap_or(LEFT_MEMBER_FALLBACK)
            .to_string();
        let role = hist
            .map(|h| h.role.as_str())
            .filter(|r| !r.is_empty())
            .unwrap_or("member")
            .to_string();
        let agent = hist.map(|h| h.agent.clone()).unwrap_or_default();
        members.push(TimelineMember {
            session_id: sid,
            name,
            role,
            agent,
            color_index: None,
            left: true,
        });
    }

    let mut snapshot = TimelineSnapshot {
        schema: TIMELINE_SCHEMA,
        team_id: input.team_id.clone(),
        as_of: 0,
        revision: 0,
        last_seq: input.last_seq,
        digest: String::new(),
        from,
        to,
        earliest,
        truncated,
        members,
        segments,
        links,
        waits,
        verifies,
        marks,
    };
    let bytes = serde_json::to_vec(&snapshot).unwrap_or_default();
    snapshot.digest = format!("sha256:{:x}", Sha256::digest(&bytes));
    snapshot.as_of = now_ms;
    snapshot.revision = input.revision;
    snapshot
}

fn is_conclusion_event(ev: &TimelineEventRow) -> bool {
    ev.work_kind.as_deref() == Some("conclusion") || nonempty(&ev.conclusion_key).is_some()
}

// ───────────────────────────── 單一讀取交易 ─────────────────────────────

fn opt_u64(value: Option<i64>) -> Option<u64> {
    value.map(|v| v.max(0) as u64)
}

fn value_ref_u64(val: ValueRef<'_>) -> Option<u64> {
    match val {
        ValueRef::Integer(v) if v >= 0 => Some(v as u64),
        ValueRef::Real(v) if v >= 0.0 && v.is_finite() => Some(v as u64),
        _ => None,
    }
}

fn value_ref_str(val: ValueRef<'_>) -> Option<String> {
    match val {
        ValueRef::Text(bytes) => std::str::from_utf8(bytes)
            .ok()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        _ => None,
    }
}

fn value_ref_bool(val: ValueRef<'_>) -> bool {
    match val {
        ValueRef::Integer(v) => v != 0,
        ValueRef::Text(bytes) => bytes.eq_ignore_ascii_case(b"true") || bytes == b"1",
        _ => false,
    }
}

pub(super) fn load_timeline_input(
    conn: &Connection,
    team_id: &str,
    team_name: &str,
    from: u64,
    to: u64,
    now_ms: u64,
    booted_at: u64,
) -> Result<TimelineInput> {
    let tx = conn.unchecked_transaction()?;
    let mut input = TimelineInput {
        team_id: team_id.to_string(),
        ..Default::default()
    };

    input.last_seq = tx.query_row(SQL_LAST_SEQ, [team_id], |row| row.get(0))?;
    input.earliest_event_at = tx.query_row(SQL_EARLIEST_EVENT, [team_id], |row| {
        Ok(opt_u64(row.get(0)?))
    })?;
    input.session_aliases = read_session_aliases(&tx, team_id)?;

    let leadership = leadership::effective_leader(&tx, team_id)?;
    input.primary_leader = leadership.primary_leader_session_id.clone();
    input.effective_leader = leadership.effective_leader_session_id.clone();
    input.leader_terms = read_leader_terms(&tx, team_id)?;

    let raw_members = read_members(&tx, team_id)?;
    let mut archived_deputies: HashMap<String, HistoricalMember> = HashMap::new();
    let mut session_agent_stmt = tx.prepare(
        "SELECT CASE WHEN json_valid(data) THEN json_extract(data, '$.agent') END
         FROM sessions WHERE id = ?1",
    )?;
    for member in raw_members {
        if leadership::is_leadership_seat(&member.role) {
            input.leader_sessions.insert(member.session_id.clone());
        }
        let deputy = member.role == "acting_leader";
        let archived_seat = deputy && !leadership.is_current_deputy(&member.session_id);
        let stored_agent = if is_pending_session(&member.session_id) {
            None
        } else {
            session_agent_stmt
                .query_row([&member.session_id], |row| {
                    Ok(value_ref_str(row.get_ref(0)?))
                })
                .optional()?
                .flatten()
        };
        let agent = stored_agent.unwrap_or(member.agent);
        if archived_seat {
            let canonical = resolve_alias(&input.session_aliases, &member.session_id).to_string();
            archived_deputies.insert(
                canonical,
                HistoricalMember {
                    name: Some(member.display_name),
                    role: "member".to_string(),
                    agent,
                },
            );
            continue;
        }
        let effective = leadership.is_effective(&member.session_id);
        let role = if effective
            || (leadership.effective_leader_session_id.is_none() && member.role == "leader")
        {
            "leader".to_string()
        } else {
            member_effective_role(&member.role, effective)
        };
        let color_index = (!leadership::is_leadership_seat(&member.role) && !effective)
            .then_some(member.color_index)
            .flatten();
        input.members.push(TimelineMemberInput {
            session_id: member.session_id,
            name: member.display_name,
            role,
            agent,
            color_index,
        });
    }
    drop(session_agent_stmt);
    for term in &input.leader_terms {
        input
            .leader_sessions
            .insert(term.primary_session_id.clone());
        if let Some(deputy) = &term.deputy_session_id {
            input.leader_sessions.insert(deputy.clone());
        }
    }

    input.tasks = read_timeline_tasks(&tx, team_id)?;
    input.attempts = read_timeline_attempts(&tx, team_id)?;
    input.link_events = read_link_events(
        &tx,
        team_id,
        from.saturating_sub(REPORT_DEDUP_LOOKBACK_MS),
        to,
    )?;
    input.approvals = read_approval_events(&tx, team_id, to, booted_at)?;
    input.shared_waits = read_shared_waits(&tx, team_id)?;
    input.verifies = read_timeline_verifies(&tx, team_id)?;
    input.batches = read_timeline_batches(&tx, team_id)?;
    input.requirements = read_timeline_requirements(&tx, team_id)?;

    // 只針對此查詢範圍內實際會出現的已離開成員查詢歷史名稱；範圍內無已離開成員時完全不掃事件表。
    let win = project_window(&input, from, to, now_ms);
    let missing_sids: BTreeSet<String> =
        referenced_left_sessions(&input, &win).into_iter().collect();
    if !missing_sids.is_empty() {
        input.historical_members = resolve_historical_members(
            &tx,
            team_id,
            team_name,
            &input.session_aliases,
            &missing_sids,
            archived_deputies,
        )?;
    }

    tx.commit()?;
    Ok(input)
}

fn read_session_aliases(conn: &Connection, team_id: &str) -> Result<HashMap<String, String>> {
    let mut stmt = conn.prepare(SQL_SESSION_ALIASES)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<HashMap<_, _>>>()?;
    Ok(rows)
}

fn read_leader_terms(conn: &Connection, team_id: &str) -> Result<Vec<TimelineLeaderTerm>> {
    let mut stmt = conn.prepare(SQL_LEADER_TERMS)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineLeaderTerm {
                primary_session_id: row.get(0)?,
                deputy_session_id: row.get(1)?,
                started_at: opt_u64(row.get(2)?),
                ended_at: opt_u64(row.get(3)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_timeline_tasks(conn: &Connection, team_id: &str) -> Result<Vec<TimelineTaskRow>> {
    let mut stmt = conn.prepare(SQL_TASKS)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineTaskRow {
                id: row.get(0)?,
                code: row.get(1)?,
                title: row.get(2)?,
                status: row.get(3)?,
                assignee: row.get(4)?,
                rework_of: row.get(5)?,
                finished_at: opt_u64(row.get(6)?),
                stage: row.get(7)?,
                review_of: row.get(8)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_timeline_attempts(conn: &Connection, team_id: &str) -> Result<Vec<TimelineAttemptRow>> {
    let mut stmt = conn.prepare(SQL_ATTEMPTS)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineAttemptRow {
                id: row.get(0)?,
                task_id: row.get(1)?,
                session_id: row.get(2)?,
                written_at: opt_u64(row.get(3)?),
                confirmed_at: opt_u64(row.get(4)?),
                concluded_at: opt_u64(row.get(5)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_link_events(
    conn: &Connection,
    team_id: &str,
    min_at: u64,
    max_at: u64,
) -> Result<Vec<TimelineEventRow>> {
    let mut stmt = conn.prepare(SQL_LINK_EVENTS)?;
    let mut rows = stmt.query(params![team_id, min_at as i64, max_at as i64])?;
    let mut out = Vec::new();
    while let Some(row) = rows.next()? {
        let seq: i64 = row.get(0)?;
        let kind: String = row.get(1)?;
        let session_id: Option<String> = row.get(2)?;
        let task_id: Option<String> = row.get(3)?;
        let created_at = row.get::<_, i64>(4)?.max(0) as u64;
        let raw_payload: String = row.get(5)?;
        let payload: Value = serde_json::from_str(&raw_payload).unwrap_or(Value::Null);

        let first_assignment = payload
            .get("assignments")
            .and_then(Value::as_array)
            .and_then(|items| items.first());
        let target_session_id = payload
            .get("targetSessionId")
            .and_then(Value::as_str)
            .or_else(|| {
                first_assignment
                    .and_then(|item| item.get("sessionId"))
                    .and_then(Value::as_str)
            })
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let task_code = payload
            .get("taskCode")
            .and_then(Value::as_str)
            .or_else(|| {
                first_assignment
                    .and_then(|item| item.get("code"))
                    .and_then(Value::as_str)
            })
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let raw_text = if kind == "dispatch" || kind == "user_msg" {
            payload
                .get("text")
                .and_then(Value::as_str)
                .or_else(|| payload.get("summary").and_then(Value::as_str))
                .unwrap_or("")
        } else {
            payload
                .get("summary")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .or_else(|| payload.get("text").and_then(Value::as_str))
                .unwrap_or("")
        };
        let text = clip_one_line(raw_text, TEXT_MAX_CHARS);
        let str_opt = |key: &str| {
            payload
                .get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        out.push(TimelineEventRow {
            seq,
            kind,
            session_id,
            task_id,
            created_at,
            target_session_id,
            task_code,
            text,
            work_kind: str_opt("workKind"),
            attempt_id: str_opt("attemptId"),
            conclusion_key: str_opt("conclusionKey"),
            reply_key: str_opt("replyKey"),
            incident_id: str_opt("incidentId"),
            auto_projected: payload.get("autoProjected").and_then(Value::as_bool) == Some(true),
        });
    }
    Ok(out)
}

fn read_approval_events(
    conn: &Connection,
    team_id: &str,
    max_at: u64,
    booted_at: u64,
) -> Result<Vec<TimelineApprovalRow>> {
    let mut stmt = conn.prepare(SQL_APPROVAL_EVENTS)?;
    let mut rows = stmt.query(params![team_id, max_at as i64])?;
    let mut out = Vec::new();
    while let Some(row) = rows.next()? {
        let seq: i64 = row.get(0)?;
        let session_id: Option<String> = row.get(1)?;
        let created_at = row.get::<_, i64>(2)?.max(0) as u64;
        let Some(approval_id) = value_ref_str(row.get_ref(3)?) else {
            continue;
        };
        let tool = value_ref_str(row.get_ref(4)?).unwrap_or_default();
        let summary_raw = value_ref_str(row.get_ref(5)?).unwrap_or_default();
        let first_question = value_ref_str(row.get_ref(6)?);
        let explicitly_resolved = value_ref_bool(row.get_ref(7)?);
        let resolved_at = value_ref_u64(row.get_ref(8)?);

        let is_question = first_question.is_some() || tool == "AskUserQuestion";
        let kind = if is_question { "question" } else { "approval" };
        let summary_source = first_question
            .as_deref()
            .filter(|_| is_question)
            .or_else(|| Some(summary_raw.as_str()).filter(|s| !s.is_empty()))
            .unwrap_or(tool.as_str());
        // 本後端啟動前遺留且未收場的審批 hook 已斷開，不視為仍在開啟中。
        let resolved = explicitly_resolved || created_at < booted_at;
        out.push(TimelineApprovalRow {
            seq,
            approval_id,
            session_id,
            kind,
            summary: clip_one_line(summary_source, TEXT_MAX_CHARS),
            created_at,
            resolved,
            resolved_at: explicitly_resolved.then_some(resolved_at).flatten(),
        });
    }
    Ok(out)
}

fn read_shared_waits(conn: &Connection, team_id: &str) -> Result<Vec<TimelineSharedWaitRow>> {
    let mut stmt = conn.prepare(SQL_SHARED_WAITS)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineSharedWaitRow {
                id: row.get(0)?,
                question: clip_one_line(&row.get::<_, String>(1)?, TEXT_MAX_CHARS),
                source_session_id: row.get(2)?,
                state: row.get(3)?,
                created_at: row.get::<_, i64>(4)?.max(0) as u64,
                resolved_at: opt_u64(row.get(5)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_timeline_verifies(conn: &Connection, team_id: &str) -> Result<Vec<TimelineVerifyRow>> {
    let mut stmt = conn.prepare(SQL_VERIFIES)?;
    let rows = stmt
        .query_map([team_id], |row| {
            let finished_col = opt_u64(row.get(3)?);
            let queued_at = value_ref_u64(row.get_ref(4)?);
            let started_at = value_ref_u64(row.get_ref(5)?);
            let finished_json = value_ref_u64(row.get_ref(6)?);
            Ok(TimelineVerifyRow {
                id: row.get(0)?,
                name: row.get(1)?,
                status: row.get(2)?,
                queued_at,
                started_at,
                finished_at: finished_col.or(finished_json),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_timeline_batches(conn: &Connection, team_id: &str) -> Result<Vec<TimelineBatchRow>> {
    let mut stmt = conn.prepare(SQL_BATCHES)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineBatchRow {
                id: row.get(0)?,
                title: row.get(1)?,
                status: row.get(2)?,
                started_at: row.get::<_, i64>(3)?.max(0) as u64,
                ended_at: opt_u64(row.get(4)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn read_timeline_requirements(
    conn: &Connection,
    team_id: &str,
) -> Result<Vec<TimelineRequirementRow>> {
    let mut stmt = conn.prepare(SQL_REQUIREMENTS)?;
    let rows = stmt
        .query_map([team_id], |row| {
            Ok(TimelineRequirementRow {
                id: row.get(0)?,
                title: row.get(1)?,
                status: row.get(2)?,
                created_at: row.get::<_, i64>(3)?.max(0) as u64,
                finished_at: opt_u64(row.get(4)?),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 從封存席位、歷史團隊事件與 `sessions` 表查詢已移出或刪除成員的名稱與 CLI 類型。
fn resolve_historical_members(
    conn: &Connection,
    team_id: &str,
    team_name: &str,
    aliases: &HashMap<String, String>,
    missing: &BTreeSet<String>,
    mut known: HashMap<String, HistoricalMember>,
) -> Result<BTreeMap<String, HistoricalMember>> {
    for sid in missing {
        known
            .entry(sid.clone())
            .or_insert_with(|| HistoricalMember {
                name: None,
                role: "member".to_string(),
                agent: String::new(),
            });
    }

    if missing
        .iter()
        .any(|sid| known.get(sid).and_then(|h| h.name.as_ref()).is_none())
    {
        let mut stmt = conn.prepare(SQL_HISTORICAL_NAME_EVENTS)?;
        let mut rows = stmt.query([team_id])?;
        while let Some(row) = rows.next()? {
            let kind: String = row.get(0)?;
            let session_id: Option<String> = row.get(1)?;
            let raw: String = row.get(2)?;
            let Ok(payload) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            match kind.as_str() {
                "dispatch" => {
                    if let Some(items) = payload.get("assignments").and_then(Value::as_array) {
                        for item in items {
                            if let (Some(sid), Some(name)) = (
                                item.get("sessionId").and_then(Value::as_str),
                                item.get("memberName")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty()),
                            ) {
                                let canonical = resolve_alias(aliases, sid);
                                if let Some(entry) = known.get_mut(canonical) {
                                    entry.name = Some(name.to_string());
                                }
                            }
                        }
                    }
                }
                "user_msg" => {
                    let target = payload
                        .get("targetSessionId")
                        .and_then(Value::as_str)
                        .or(session_id.as_deref());
                    let name = payload
                        .get("targetName")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    if let (Some(sid), Some(name)) = (target, name) {
                        let canonical = resolve_alias(aliases, sid);
                        if let Some(entry) = known.get_mut(canonical) {
                            entry.name = Some(name.to_string());
                        }
                    }
                }
                "system" => {
                    let Some(sid) = session_id.as_deref() else {
                        continue;
                    };
                    let canonical = resolve_alias(aliases, sid);
                    let Some(entry) = known.get_mut(canonical) else {
                        continue;
                    };
                    if let Some(name) = payload
                        .get("memberName")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        entry.name = Some(name.to_string());
                    } else if let Some(text) = payload.get("text").and_then(Value::as_str) {
                        if let Some(extracted) = extract_system_member_name(text) {
                            entry.name = Some(extracted.to_string());
                        }
                    }
                }
                _ => {}
            }
        }
    }

    let prefix = format!("{team_name}-");
    let mut session_stmt = conn.prepare(
        "SELECT CASE WHEN json_valid(data) THEN json_extract(data, '$.agent') END,
                CASE WHEN json_valid(data) THEN json_extract(data, '$.memberName') END,
                CASE WHEN json_valid(data) THEN json_extract(data, '$.title') END
         FROM sessions WHERE id = ?1",
    )?;
    for sid in missing {
        let Some(entry) = known.get_mut(sid) else {
            continue;
        };
        if let Some((agent, member_name, title)) = session_stmt
            .query_row([sid], |row| {
                Ok((
                    value_ref_str(row.get_ref(0)?),
                    value_ref_str(row.get_ref(1)?),
                    value_ref_str(row.get_ref(2)?),
                ))
            })
            .optional()?
        {
            if entry.agent.is_empty() {
                if let Some(a) = agent {
                    entry.agent = a;
                }
            }
            if entry.name.is_none() {
                if let Some(m) = member_name {
                    entry.name = Some(m);
                } else if let Some(t) = title {
                    let stripped = t
                        .strip_prefix(&prefix)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(t.as_str());
                    entry.name = Some(stripped.to_string());
                }
            }
        }
    }

    Ok(known.into_iter().collect())
}

fn extract_system_member_name(text: &str) -> Option<&str> {
    if let Some((_, after_rename)) = text.split_once("已更名为「") {
        if let Some((name, _)) = after_rename.split_once('」') {
            let trimmed = name.trim();
            if !trimmed.is_empty() {
                return Some(trimmed);
            }
        }
    }
    for prefix in [
        "成员「",
        "已启动成员「",
        "已自动恢复成员「",
        "已强制唤醒成员「",
    ] {
        if let Some(rest) = text.strip_prefix(prefix) {
            if let Some((name, _)) = rest.split_once('」') {
                let trimmed = name.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed);
                }
            }
        }
    }
    None
}

fn build_timeline(
    state: &AppState,
    team_id: &str,
    from: u64,
    to: u64,
    now_ms: u64,
) -> Result<Option<TimelineSnapshot>> {
    let Some(team) = load_team(&state.store, team_id)? else {
        return Ok(None);
    };
    let revision = super::revision();
    let mut input = {
        let conn = state.store.0.lock().unwrap();
        load_timeline_input(&conn, &team.id, &team.name, from, to, now_ms, *BOOTED_AT)?
    };
    input.revision = revision;
    Ok(Some(project(&input, from, to, now_ms)))
}

/// `GET /teams/{id}/timeline`：權限、錯誤碼與 `GET /teams/{id}/flow` 相同。
pub(super) async fn timeline(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: std::result::Result<Query<TimelineQuery>, QueryRejection>,
) -> ApiResult<Json<TimelineSnapshot>> {
    let Query(query) = query.map_err(|_| ApiError::bad("查询参数无效"))?;
    let now_ms = now();
    let (from, to) = resolve_window(&query, now_ms)?;
    let snapshot = blocking(move || build_timeline(&state, &id, from, to, now_ms))
        .await?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(snapshot))
}

#[cfg(test)]
mod tests;
