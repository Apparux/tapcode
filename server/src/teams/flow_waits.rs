//! 共同等待記錄與處理接口（協議）。
//!
//! - 一項需要使用者決定的事項同時阻塞多項跨需求工作時，統籌用 `team wait open` 記下問題、選項與直接影響範圍。
//! - 使用者在流程頁選好後經 `POST /api/v1/teams/{id}/waits/{wid}/resolve` 提交：只記下結果、更新版本並通知統籌，
//!   絕不直接送給成員、也不自動改任務狀態；使用者已在對話裡口頭回答時，統籌用 `team wait resolve` 補記。

use axum::response::{IntoResponse, Response};
use sha2::{Digest, Sha256};

use super::dashboard::{
    find_requirement, next_prefixed_id, parse_prefixed_number, read_batches, read_requirements,
    TaskReviewResult,
};
use super::flow_records::{
    effective_head_requirement, ensure_active_team, find_task, read_dependencies, read_task_heads,
    require_leader, split_ref, stored_stage, str_field, strip_task_prefix, RefIndex, RefKind,
    TaskHead,
};
use super::*;

/// 問題最多幾個字。
const QUESTION_MAX_CHARS: usize = 200;
/// 補充說明與退回意見最多幾個字。
const DETAIL_MAX_CHARS: usize = 1000;
const GATE_COMMENT_MAX_CHARS: usize = 1000;
/// 方案 Markdown 文件最大位元組數（128 KiB）。
pub(super) const PLAN_DOC_MAX_BYTES: usize = 128 * 1024;
/// 方案顯示名稱最多幾個字。
const PLAN_NAME_MAX_CHARS: usize = 200;
/// 每個選項最多幾個字。
const OPTION_MAX_CHARS: usize = 120;
/// 選項數量下限與上限。
const MIN_OPTIONS: usize = 2;
const MAX_OPTIONS: usize = 10;
/// 冪等請求編號最多幾個字。
const REQUEST_ID_MAX_CHARS: usize = 128;

// ───────────────────────────── 資料列 ─────────────────────────────

/// 共同等待的一個選項（存在 `team_waits.options_json`）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WaitOption {
    pub(super) id: String,
    pub(super) label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) description: Option<String>,
}

/// 共同等待的處理結果（存在 `team_waits.resolution_json`）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WaitResolution {
    pub(super) option_id: String,
    pub(super) label: String,
    /// `page`（流程頁提交）或 `command`（統籌口頭確認後用命令補記）。
    pub(super) via: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) comment: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) member_id: Option<String>,
}

/// 一筆共同等待（`team_waits` 與 `team_wait_targets`）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct WaitRow {
    pub(super) id: String,
    pub(super) kind: String,
    pub(super) question: String,
    pub(super) detail: Option<String>,
    pub(super) options: Vec<WaitOption>,
    pub(super) source_session_id: Option<String>,
    pub(super) source_seq: Option<i64>,
    /// `open`、`resolved`、`cancelled`。
    pub(super) state: String,
    pub(super) resolution: Option<WaitResolution>,
    pub(super) revision: u64,
    pub(super) created_at: u64,
    pub(super) updated_at: u64,
    pub(super) resolved_at: Option<u64>,
    pub(super) resolved_by: Option<String>,
    pub(super) gate_json: Option<String>,
    /// 直接影響的目標引用（`team_wait_targets`，保留寫入順序）。
    pub(super) targets: Vec<String>,
}

fn number_order(id: &str, prefix: char) -> (u64, String) {
    (
        parse_prefixed_number(id, prefix).unwrap_or(u64::MAX),
        id.to_string(),
    )
}

/// 讀取團隊的全部共同等待與各自的直接目標。
pub(super) fn read_waits(conn: &Connection, team_id: &str) -> Result<Vec<WaitRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, kind, question, detail, options_json, source_session_id, source_seq,
                state, resolution_json, revision, created_at, updated_at, resolved_at, resolved_by, gate_json
         FROM team_waits WHERE team_id = ?1",
    )?;
    let mut rows = stmt
        .query_map([team_id], |row| {
            let options_raw: String = row.get(4)?;
            let resolution_raw: Option<String> = row.get(8)?;
            let options: Vec<WaitOption> = serde_json::from_str(&options_raw).unwrap_or_default();
            let resolution: Option<WaitResolution> = resolution_raw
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
    rows.sort_by_cached_key(|row| number_order(&row.id, 'D'));
    Ok(rows)
}

/// 剝除可選的 `wait:` 前綴（不分大小寫）。
fn strip_wait_prefix(hint: &str) -> &str {
    let trimmed = hint.trim();
    if let Some((prefix, rest)) = trimmed.split_once(':') {
        if prefix.trim().eq_ignore_ascii_case("wait") {
            return rest.trim();
        }
    }
    trimmed
}

/// 照編號（不分大小寫、可帶 `wait:` 前綴，或 `D1` 與 `D01` 相同）找共同等待。
pub(super) fn find_wait<'a>(waits: &'a [WaitRow], hint: &str) -> Option<&'a WaitRow> {
    let hint = strip_wait_prefix(hint);
    if hint.is_empty() {
        return None;
    }
    waits
        .iter()
        .find(|wait| wait.id.eq_ignore_ascii_case(hint))
        .or_else(|| {
            let num = parse_prefixed_number(hint, 'D')?;
            waits
                .iter()
                .find(|wait| parse_prefixed_number(&wait.id, 'D') == Some(num))
        })
}

fn find_option<'a>(options: &'a [WaitOption], hint: &str) -> Option<&'a WaitOption> {
    let hint = hint.trim();
    if hint.is_empty() {
        return None;
    }
    options
        .iter()
        .find(|option| option.id.eq_ignore_ascii_case(hint))
}

fn wait_json(row: &WaitRow) -> Value {
    let gate_meta = parse_gate_meta(row.gate_json.as_deref());
    let gate_type = gate_meta.as_ref().map(GateMeta::gate_type);
    let released = matches!(gate_meta, Some(GateMeta::Plan { released: true, .. }));
    let mut obj = json!({
        "id": format!("wait:{}", row.id),
        "waitId": row.id,
        "kind": row.kind,
        "gateType": gate_type,
        "question": row.question,
        "detail": row.detail,
        "options": row.options,
        "state": row.state,
        "resolution": row.resolution,
        "revision": row.revision,
        "targets": row.targets,
        "createdAt": row.created_at,
        "updatedAt": row.updated_at,
        "resolvedAt": row.resolved_at,
        "resolvedBy": row.resolved_by,
    });
    if released {
        obj["released"] = json!(true);
    }
    obj
}

// ───────────────────────────── 關卡元資料與退回鏈計算 ─────────────────────────────

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum GateMeta {
    Plan {
        name: Option<String>,
        markdown: Option<String>,
        released: bool,
    },
    Rework {
        task_id: Option<String>,
        review_id: Option<String>,
        prior_children: Option<usize>,
    },
}

impl GateMeta {
    pub(super) fn gate_type(&self) -> &'static str {
        match self {
            Self::Plan { .. } => "plan",
            Self::Rework { .. } => "rework",
        }
    }
}

pub(super) fn parse_gate_meta(raw: Option<&str>) -> Option<GateMeta> {
    let raw = raw?.trim();
    if raw.is_empty() {
        return None;
    }
    let val: Value = serde_json::from_str(raw).ok()?;
    match val.get("type")?.as_str()?.trim() {
        "plan" => Some(GateMeta::Plan {
            name: val
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            markdown: val
                .get("markdown")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string),
            released: val
                .get("released")
                .and_then(Value::as_bool)
                .unwrap_or(false),
        }),
        "rework" => Some(GateMeta::Rework {
            task_id: val
                .get("taskId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            review_id: val
                .get("reviewId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            prior_children: val
                .get("priorChildren")
                .and_then(Value::as_u64)
                .map(|v| v as usize),
        }),
        _ => None,
    }
}

pub(super) fn plan_gate_options() -> Vec<WaitOption> {
    vec![
        WaitOption {
            id: "o1".to_string(),
            label: "批准方案".to_string(),
            description: None,
        },
        WaitOption {
            id: "o2".to_string(),
            label: "附意见退回".to_string(),
            description: None,
        },
    ]
}

pub(super) fn rework_gate_options() -> Vec<WaitOption> {
    vec![
        WaitOption {
            id: "o1".to_string(),
            label: "再试一次".to_string(),
            description: None,
        },
        WaitOption {
            id: "o2".to_string(),
            label: "换人做".to_string(),
            description: None,
        },
        WaitOption {
            id: "o3".to_string(),
            label: "先停下".to_string(),
            description: None,
        },
    ]
}

pub(super) fn is_review_task_head(task: &TaskHead) -> bool {
    task.review_of
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty())
        || stored_stage(task.stage.as_deref()) == Some("review")
}

#[derive(Clone, Debug)]
pub(super) struct ConsecutiveReworkInfo {
    pub tip: TaskHead,
    /// 由舊到新的連續 `rework` 輪次 `(task, latest_review)`。
    pub rounds: Vec<(TaskHead, TaskReviewResult)>,
    /// `tip` 本身全部審查的 `(review_id -> ordinal)` 與最後一次 `pass` 的 `(ordinal, created_at)`。
    pub tip_review_ordinals: HashMap<String, usize>,
    pub last_pass_on_tip: Option<(usize, u64)>,
    /// 目前已存在且 `rework_of` 直接指向 `tip` 的子任務數（含已取消，取消不退還）。
    pub direct_children_count: usize,
}

pub(super) fn consecutive_rework_chain(
    conn: &Connection,
    team_id: &str,
    tip_hint: &str,
) -> Result<Option<ConsecutiveReworkInfo>> {
    let tasks = read_task_heads(conn, team_id)?;
    let Some(tip) = find_task(&tasks, strip_task_prefix(tip_hint)).cloned() else {
        return Ok(None);
    };
    if is_review_task_head(&tip) {
        return Ok(None);
    }
    let batches = read_batches(conn, team_id)?;
    let Some(req_id) = effective_head_requirement(&tasks, &batches, &tip) else {
        return Ok(None);
    };

    let mut stmt = conn.prepare(
        "SELECT task_id, id, must_count, should_count, optional_count, verdict, report_path, reason, created_at
         FROM team_task_reviews WHERE team_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt.query_map(params![team_id], |row| {
        Ok((
            row.get::<_, String>(0)?,
            TaskReviewResult {
                id: row.get(1)?,
                must: row.get::<_, i64>(2)?.max(0) as u64,
                should: row.get::<_, i64>(3)?.max(0) as u64,
                optional: row.get::<_, i64>(4)?.max(0) as u64,
                verdict: row.get(5)?,
                report_path: row.get(6)?,
                reason: row.get(7)?,
                created_at: row.get::<_, i64>(8)?.max(0) as u64,
            },
        ))
    })?;

    let mut latest_by_task: HashMap<String, TaskReviewResult> = HashMap::new();
    let mut tip_review_ordinals: HashMap<String, usize> = HashMap::new();
    let mut last_pass_on_tip: Option<(usize, u64)> = None;
    let mut tip_ord = 0usize;
    for item in rows {
        let (tid, rev) = item?;
        if tid == tip.id {
            if rev.verdict == "pass" {
                last_pass_on_tip = Some((tip_ord, rev.created_at));
            }
            tip_review_ordinals.insert(rev.id.clone(), tip_ord);
            tip_ord += 1;
        }
        latest_by_task.insert(tid, rev);
    }

    let mut rounds: Vec<(TaskHead, TaskReviewResult)> = Vec::new();
    let mut seen = HashSet::from([tip.code.to_ascii_uppercase()]);
    let mut cur = &tip;
    loop {
        if is_review_task_head(cur) {
            break;
        }
        let Some(rev) = latest_by_task.get(&cur.id) else {
            break;
        };
        if rev.verdict != "rework" {
            break;
        }
        rounds.push((cur.clone(), rev.clone()));
        let Some(pcode) = cur
            .rework_of
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            break;
        };
        let Some(parent) = find_task(&tasks, strip_task_prefix(pcode)) else {
            break;
        };
        if !seen.insert(parent.code.to_ascii_uppercase()) {
            break;
        }
        let Some(preq) = effective_head_requirement(&tasks, &batches, parent) else {
            break;
        };
        if !preq.eq_ignore_ascii_case(&req_id) {
            break;
        }
        cur = parent;
    }
    rounds.reverse();

    let direct_children_count = tasks
        .iter()
        .filter(|t| {
            t.id != tip.id
                && t.rework_of
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .and_then(|c| find_task(&tasks, strip_task_prefix(c)))
                    .is_some_and(|p| p.id == tip.id)
        })
        .count();

    Ok(Some(ConsecutiveReworkInfo {
        tip,
        rounds,
        tip_review_ordinals,
        last_pass_on_tip,
        direct_children_count,
    }))
}

pub(super) fn rework_wait_targets_task(wait: &WaitRow, tip: &TaskHead) -> bool {
    let Some(GateMeta::Rework { task_id, .. }) = parse_gate_meta(wait.gate_json.as_deref()) else {
        return false;
    };
    if let Some(tid) = task_id.as_deref() {
        if tid == tip.id || tid.eq_ignore_ascii_case(&tip.code) {
            return true;
        }
        if let (Some(a), Some(b)) = (
            parse_prefixed_number(tid, 'T'),
            parse_prefixed_number(&tip.code, 'T'),
        ) {
            if a == b {
                return true;
            }
        }
    }
    let tip_num = parse_prefixed_number(&tip.code, 'T');
    wait.targets.iter().any(|raw| {
        matches!(
            split_ref(raw),
            Some((RefKind::Task, code))
                if code.eq_ignore_ascii_case(&tip.code)
                    || (tip_num.is_some() && parse_prefixed_number(code, 'T') == tip_num)
        )
    })
}

/// 過濾出 `tip` 在最後一次 `pass` 之後（或從未 `pass`）仍有效的非取消返工關卡，按 `D` 編號升序排列。
pub(super) fn active_epoch_rework_gates<'a>(
    waits: &'a [WaitRow],
    info: &ConsecutiveReworkInfo,
) -> Vec<&'a WaitRow> {
    waits
        .iter()
        .filter(|w| w.state != "cancelled" && rework_wait_targets_task(w, &info.tip))
        .filter(|w| {
            let Some((pass_ord, pass_at)) = info.last_pass_on_tip else {
                return true;
            };
            if let Some(GateMeta::Rework {
                review_id: Some(rid),
                ..
            }) = parse_gate_meta(w.gate_json.as_deref())
            {
                if let Some(&rev_ord) = info.tip_review_ordinals.get(&rid) {
                    return rev_ord > pass_ord;
                }
            }
            w.created_at > pass_at
        })
        .collect()
}

pub(super) fn rework_gate_authorization_used(
    wait: &WaitRow,
    info: &ConsecutiveReworkInfo,
    all_tasks: &[TaskHead],
) -> bool {
    if let Some(GateMeta::Rework {
        prior_children: Some(prior),
        ..
    }) = parse_gate_meta(wait.gate_json.as_deref())
    {
        return info.direct_children_count > prior;
    }
    let since = wait.resolved_at.unwrap_or(wait.created_at);
    all_tasks.iter().any(|t| {
        t.id != info.tip.id
            && t.created_at >= since
            && t.rework_of
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .and_then(|c| find_task(all_tasks, strip_task_prefix(c)))
                .is_some_and(|p| p.id == info.tip.id)
    })
}

pub(super) fn insert_rework_gate_in_tx(
    tx: &Connection,
    team_id: &str,
    existing_waits: &[WaitRow],
    info: &ConsecutiveReworkInfo,
    custom_question: Option<String>,
    source_session_id: Option<&str>,
    now_ms: u64,
) -> Result<WaitRow> {
    let id = next_prefixed_id(existing_waits.iter().map(|w| &w.id), 'D');
    let count = info.rounds.len().max(1);
    let question = custom_question.unwrap_or_else(|| format!("同一任务已连续退回 {count} 次"));
    let options = rework_gate_options();
    let options_json = serde_json::to_string(&options)?;
    let latest_rev_id = info.rounds.last().map(|(_, rev)| rev.id.clone());
    let gate_obj = json!({
        "type": "rework",
        "taskId": info.tip.id,
        "reviewId": latest_rev_id,
        "priorChildren": info.direct_children_count,
    });
    let gate_json = serde_json::to_string(&gate_obj)?;
    let target_ref = format!("task:{}", info.tip.code);
    tx.execute(
        "INSERT INTO team_waits (
            team_id, id, kind, question, detail, options_json,
            source_session_id, source_seq, state, resolution_json, revision,
            created_at, updated_at, resolved_at, resolved_by, gate_json
         ) VALUES (?1, ?2, 'decision', ?3, NULL, ?4, ?5, NULL, 'open', NULL, 1, ?6, ?6, NULL, NULL, ?7)",
        params![
            team_id,
            id,
            question,
            options_json,
            source_session_id,
            now_ms as i64,
            gate_json,
        ],
    )?;
    tx.execute(
        "INSERT INTO team_wait_targets (team_id, wait_id, target_ref) VALUES (?1, ?2, ?3)",
        params![team_id, id, target_ref],
    )?;
    Ok(WaitRow {
        id,
        kind: "decision".to_string(),
        question,
        detail: None,
        options,
        source_session_id: source_session_id.map(str::to_string),
        source_seq: None,
        state: "open".to_string(),
        resolution: None,
        revision: 1,
        created_at: now_ms,
        updated_at: now_ms,
        resolved_at: None,
        resolved_by: None,
        gate_json: Some(gate_json),
        targets: vec![target_ref],
    })
}

/// `review-result` 寫入定案後在同一個交易同步返工關卡：
/// - 最新定案為 `pass`：取消該任務仍開啟的返工關卡（既有授權亦隨 `last_pass_on_tip` 自動失效）。
/// - 最新定案為 `rework` 且連續退回次數 ≥ `team.rework_limit`：若本輪尚無返工關卡則同交易建立返工 `D`。
pub(super) fn sync_rework_gate_after_review(
    tx: &Connection,
    team: &TeamRecord,
    task_id: &str,
    actor_session_id: &str,
    now_ms: u64,
) -> Result<Option<WaitRow>> {
    let tasks = read_task_heads(tx, &team.id)?;
    let Some(tip) = tasks.iter().find(|t| t.id == task_id) else {
        return Ok(None);
    };
    let latest_verdict: Option<String> = tx
        .query_row(
            "SELECT verdict FROM team_task_reviews
             WHERE team_id = ?1 AND task_id = ?2
             ORDER BY created_at DESC, rowid DESC LIMIT 1",
            params![team.id, task_id],
            |r| r.get(0),
        )
        .optional()?;
    let Some(verdict) = latest_verdict else {
        return Ok(None);
    };
    let waits = read_waits(tx, &team.id)?;
    if verdict == "pass" {
        for w in &waits {
            if w.state == "open" && rework_wait_targets_task(w, tip) {
                tx.execute(
                    "UPDATE team_waits
                     SET state = 'cancelled', revision = ?1, updated_at = ?2,
                         resolved_at = ?2, resolved_by = ?3
                     WHERE team_id = ?4 AND id = ?5",
                    params![
                        (w.revision + 1) as i64,
                        now_ms as i64,
                        actor_session_id,
                        team.id,
                        w.id,
                    ],
                )?;
            }
        }
        return Ok(None);
    }
    if verdict != "rework" {
        return Ok(None);
    }
    let Some(info) = consecutive_rework_chain(tx, &team.id, &tip.id)? else {
        return Ok(None);
    };
    if info.rounds.len() < team.rework_limit as usize {
        return Ok(None);
    }
    let epoch_gates = active_epoch_rework_gates(&waits, &info);
    if !epoch_gates.is_empty() {
        return Ok(None);
    }
    let opened = insert_rework_gate_in_tx(
        tx,
        &team.id,
        &waits,
        &info,
        None,
        Some(actor_session_id),
        now_ms,
    )?;
    Ok(Some(opened))
}

/// HTTP 接口（成功與 409 衝突）帶回的精簡等待狀態。
fn wait_state_json(row: &WaitRow) -> Value {
    json!({
        "id": format!("wait:{}", row.id),
        "waitId": row.id,
        "state": row.state,
        "revision": row.revision,
        "resolution": row.resolution,
        "resolvedAt": row.resolved_at,
    })
}

// ───────────────────────────── 驗證 ─────────────────────────────

fn validate_question(raw: &str) -> Result<String> {
    let text = raw.trim();
    if text.is_empty() {
        bail!("请填写问题（--question）");
    }
    if text.contains('\n') || text.contains('\r') {
        bail!("问题不能包含换行");
    }
    if text.chars().count() > QUESTION_MAX_CHARS {
        bail!("问题最多 {QUESTION_MAX_CHARS} 字");
    }
    Ok(text.to_string())
}

fn validate_detail(raw: Option<&str>) -> Result<Option<String>> {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    if text.chars().count() > DETAIL_MAX_CHARS {
        bail!("说明最多 {DETAIL_MAX_CHARS} 字");
    }
    Ok(Some(text.to_string()))
}

fn validate_options(raw: &[String]) -> Result<Vec<WaitOption>> {
    if raw.len() < MIN_OPTIONS {
        bail!("至少需要 {MIN_OPTIONS} 个选项（请重复使用 --option）");
    }
    if raw.len() > MAX_OPTIONS {
        bail!("最多支持 {MAX_OPTIONS} 个选项");
    }
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(raw.len());
    for (index, item) in raw.iter().enumerate() {
        let label = item.trim();
        if label.is_empty() {
            bail!("选项不能为空");
        }
        if label.contains('\n') || label.contains('\r') {
            bail!("选项不能包含换行");
        }
        if label.chars().count() > OPTION_MAX_CHARS {
            bail!("选项最多 {OPTION_MAX_CHARS} 字");
        }
        if !seen.insert(label.to_string()) {
            bail!("选项不能重复：「{label}」");
        }
        out.push(WaitOption {
            id: format!("o{}", index + 1),
            label: label.to_string(),
            description: None,
        });
    }
    Ok(out)
}

fn str_list_field(req: &Value, key: &str) -> Vec<String> {
    req.get(key)
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

// ───────────────────────────── IPC 命令（後端） ─────────────────────────────

/// `team wait open|cancel|resolve`。
pub(super) fn ipc_wait(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以管理共同等待")?;
    let action = str_field(req, "action").context("缺少 wait 子命令")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let now_ms = now();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let waits = read_waits(&tx, &team.id)?;

    let (wait, repeated) = match action {
        "open" => {
            let question =
                validate_question(str_field(req, "question").context("请填写问题（--question）")?)?;
            let detail = validate_detail(req.get("detail").and_then(Value::as_str))?;
            let options = validate_options(&str_list_field(req, "options"))?;
            let raw_targets = str_list_field(req, "targets");
            let mut targets = Vec::new();
            if !raw_targets.is_empty() {
                let index = RefIndex::load(&tx, &team.id)?;
                let mut seen = HashSet::new();
                for raw in &raw_targets {
                    let canonical = index.resolve(raw)?;
                    if matches!(split_ref(&canonical), Some((RefKind::Wait, _))) {
                        bail!("共同等待的目标不能是共同等待（{canonical}）");
                    }
                    let key = canonical.to_ascii_uppercase();
                    if seen.insert(key) {
                        targets.push(canonical);
                    }
                }
            }
            let id = next_prefixed_id(waits.iter().map(|w| &w.id), 'D');
            let options_json = serde_json::to_string(&options)?;
            tx.execute(
                "INSERT INTO team_waits (
                    team_id, id, kind, question, detail, options_json,
                    source_session_id, source_seq, state, resolution_json, revision,
                    created_at, updated_at, resolved_at, resolved_by
                 ) VALUES (?1, ?2, 'decision', ?3, ?4, ?5, ?6, NULL, 'open', NULL, 1, ?7, ?7, NULL, NULL)",
                params![
                    team.id,
                    id,
                    question,
                    detail,
                    options_json,
                    me.session_id,
                    now_ms as i64,
                ],
            )?;
            for target_ref in &targets {
                tx.execute(
                    "INSERT INTO team_wait_targets (team_id, wait_id, target_ref) VALUES (?1, ?2, ?3)",
                    params![team.id, id, target_ref],
                )?;
            }
            let row = WaitRow {
                id,
                kind: "decision".to_string(),
                question,
                detail,
                options,
                source_session_id: Some(me.session_id.clone()),
                source_seq: None,
                state: "open".to_string(),
                resolution: None,
                revision: 1,
                created_at: now_ms,
                updated_at: now_ms,
                resolved_at: None,
                resolved_by: None,
                gate_json: None,
                targets,
            };
            (row, false)
        }
        "cancel" => {
            let hint = str_field(req, "id").context("请指定共同等待编号（--id）")?;
            let mut row = find_wait(&waits, hint)
                .cloned()
                .with_context(|| format!("找不到共同等待 {hint}"))?;
            if parse_gate_meta(row.gate_json.as_deref()).is_some() {
                bail!(
                    "{} 是流程关卡，不能用普通 wait cancel 取消；请改用 team gate cancel --id {}",
                    row.id,
                    row.id
                );
            }
            match row.state.as_str() {
                "cancelled" => (row, true),
                "resolved" => bail!("共同等待 {} 已处理，不能取消", row.id),
                "open" => {
                    row.state = "cancelled".to_string();
                    row.revision += 1;
                    row.updated_at = now_ms;
                    row.resolved_at = Some(now_ms);
                    row.resolved_by = Some(me.session_id.clone());
                    tx.execute(
                        "UPDATE team_waits
                         SET state = 'cancelled', revision = ?1, updated_at = ?2,
                             resolved_at = ?2, resolved_by = ?3
                         WHERE team_id = ?4 AND id = ?5",
                        params![
                            row.revision as i64,
                            now_ms as i64,
                            me.session_id,
                            team.id,
                            row.id,
                        ],
                    )?;
                    (row, false)
                }
                other => bail!("共同等待 {} 状态异常：{other}", row.id),
            }
        }
        "resolve" => {
            let hint = str_field(req, "id").context("请指定共同等待编号（--id）")?;
            let opt_hint = str_field(req, "option").context("请指定选项编号（--option）")?;
            let mut row = find_wait(&waits, hint)
                .cloned()
                .with_context(|| format!("找不到共同等待 {hint}"))?;
            if parse_gate_meta(row.gate_json.as_deref()).is_some() {
                bail!(
                    "{} 是流程关卡，不能用普通 wait resolve 处理；请改用 team gate resolve --id {} --revision {} --option {}",
                    row.id,
                    row.id,
                    row.revision,
                    opt_hint
                );
            }
            let matched = find_option(&row.options, opt_hint)
                .cloned()
                .with_context(|| {
                    let ids = row
                        .options
                        .iter()
                        .map(|o| o.id.as_str())
                        .collect::<Vec<_>>()
                        .join("、");
                    format!(
                        "共同等待 {} 没有选项「{}」（可用：{}）",
                        row.id, opt_hint, ids
                    )
                })?;
            match row.state.as_str() {
                "resolved" => {
                    if row
                        .resolution
                        .as_ref()
                        .is_some_and(|res| res.option_id == matched.id)
                    {
                        (row, true)
                    } else {
                        let prev = row
                            .resolution
                            .as_ref()
                            .map(|res| format!("「{}」（{}）", res.label, res.option_id))
                            .unwrap_or_else(|| "其他选项".to_string());
                        bail!(
                            "共同等待 {} 已选定 {}，不能改为「{}」（{}）",
                            row.id,
                            prev,
                            matched.label,
                            matched.id
                        );
                    }
                }
                "cancelled" => bail!("共同等待 {} 已取消，不能处理", row.id),
                "open" => {
                    let resolution = WaitResolution {
                        option_id: matched.id.clone(),
                        label: matched.label.clone(),
                        via: "command".to_string(),
                        comment: None,
                        member_id: None,
                    };
                    let resolution_json = serde_json::to_string(&resolution)?;
                    row.state = "resolved".to_string();
                    row.resolution = Some(resolution);
                    row.revision += 1;
                    row.updated_at = now_ms;
                    row.resolved_at = Some(now_ms);
                    row.resolved_by = Some(me.session_id.clone());
                    tx.execute(
                        "UPDATE team_waits
                         SET state = 'resolved', resolution_json = ?1, revision = ?2,
                             updated_at = ?3, resolved_at = ?3, resolved_by = ?4
                         WHERE team_id = ?5 AND id = ?6",
                        params![
                            resolution_json,
                            row.revision as i64,
                            now_ms as i64,
                            me.session_id,
                            team.id,
                            row.id,
                        ],
                    )?;
                    (row, false)
                }
                other => bail!("共同等待 {} 状态异常：{other}", row.id),
            }
        }
        other => bail!("未知的 wait 子命令：{other}"),
    };
    tx.commit()?;
    drop(conn);
    if !repeated {
        bump_revision();
    }
    Ok(json!({"ok": true, "wait": wait_json(&wait), "repeated": repeated}))
}

// ───────────────────────────── 流程關卡命令（`team gate`） ─────────────────────────────

fn validate_plan_doc(name_raw: &str, markdown_raw: &str) -> Result<(String, String)> {
    let name = name_raw.trim();
    if name.is_empty() {
        bail!("方案文件名称不能为空");
    }
    if name.contains('\n') || name.contains('\r') || name.contains('\0') {
        bail!("方案文件名称格式有误");
    }
    if name.chars().count() > PLAN_NAME_MAX_CHARS {
        bail!("方案文件名称最多 {PLAN_NAME_MAX_CHARS} 字");
    }
    if markdown_raw.len() > PLAN_DOC_MAX_BYTES {
        bail!("方案文件不能超过 128 KiB");
    }
    if markdown_raw.contains('\0') {
        bail!("方案文件须为 UTF-8 纯文本");
    }
    if markdown_raw.trim().is_empty() {
        bail!("方案文件内容不能为空");
    }
    Ok((name.to_string(), markdown_raw.to_string()))
}

fn validate_gate_comment(raw: Option<&str>, required: bool) -> Result<Option<String>> {
    let trimmed = raw.map(str::trim).filter(|s| !s.is_empty());
    let Some(text) = trimmed else {
        if required {
            bail!("退回方案时请填写 1–{GATE_COMMENT_MAX_CHARS} 字的修改意见");
        }
        return Ok(None);
    };
    if text.contains('\0') {
        bail!("修改意见格式有误");
    }
    if text.chars().count() > GATE_COMMENT_MAX_CHARS {
        bail!("修改意见最多 {GATE_COMMENT_MAX_CHARS} 字");
    }
    Ok(Some(text.to_string()))
}

/// 查出這個團隊目前擔任統籌／代理統籌的會話 ID 集合（這些席位不作為返工「换人做」候選人）。
pub(super) fn effective_leader_set(
    conn: &Connection,
    team_id: &str,
    members: &[TeamMemberRecord],
) -> HashSet<String> {
    let mut leaders: HashSet<String> = members
        .iter()
        .filter(|m| leadership::is_leadership_seat(&m.role))
        .map(|m| m.session_id.clone())
        .collect();
    if let Ok(view) = leadership::effective_leader(conn, team_id) {
        if let Some(sid) = view.effective_leader_session_id {
            leaders.insert(sid);
        }
    }
    leaders
}

enum CandidateError {
    Missing,
    SameAsOriginal(String),
    NotInTeam,
    IsLeader(String),
    OnVacation(String),
}

fn verify_rework_candidate<'a>(
    conn: &Connection,
    team_id: &str,
    members: &'a [TeamMemberRecord],
    tip: &TaskHead,
    candidate_sid: Option<&str>,
) -> std::result::Result<&'a TeamMemberRecord, CandidateError> {
    let Some(sid) = candidate_sid.map(str::trim).filter(|s| !s.is_empty()) else {
        return Err(CandidateError::Missing);
    };
    let Some(member) = members.iter().find(|m| m.session_id == sid) else {
        return Err(CandidateError::NotInTeam);
    };
    if tip.assignee_session_id.as_deref() == Some(member.session_id.as_str()) {
        return Err(CandidateError::SameAsOriginal(member.display_name.clone()));
    }
    let leaders = effective_leader_set(conn, team_id, members);
    if leaders.contains(&member.session_id) {
        return Err(CandidateError::IsLeader(member.display_name.clone()));
    }
    if member.on_vacation() {
        return Err(CandidateError::OnVacation(member.display_name.clone()));
    }
    Ok(member)
}

fn gate_requirement_id(
    wait: &WaitRow,
    tasks: &[TaskHead],
    batches: &[dashboard::TeamBatch],
) -> Option<String> {
    for raw in &wait.targets {
        match split_ref(raw) {
            Some((RefKind::Requirement, id)) => return Some(id.to_ascii_uppercase()),
            Some((RefKind::Task, code)) => {
                if let Some(t) = find_task(tasks, code) {
                    if let Some(rid) = effective_head_requirement(tasks, batches, t) {
                        return Some(rid);
                    }
                }
            }
            _ => {}
        }
    }
    if let Some(GateMeta::Rework {
        task_id: Some(tid), ..
    }) = parse_gate_meta(wait.gate_json.as_deref())
    {
        if let Some(t) = find_task(tasks, &tid) {
            return effective_head_requirement(tasks, batches, t);
        }
    }
    None
}

/// `team gate open|cancel|resolve|list`。
pub(super) fn ipc_gate(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
    lang_cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<Value> {
    let action = str_field(req, "action").context("缺少 gate 子命令")?;
    if action == "list" {
        let conn = store.0.lock().unwrap();
        let reqs = read_requirements(&conn, &team.id)?;
        let filter_req = match str_field(req, "requirement") {
            Some(hint) => {
                let found =
                    find_requirement(&reqs, hint).with_context(|| format!("找不到需求 {hint}"))?;
                Some(found.id.clone())
            }
            None => None,
        };
        let waits = read_waits(&conn, &team.id)?;
        let tasks = read_task_heads(&conn, &team.id)?;
        let batches = read_batches(&conn, &team.id)?;
        let mut items = Vec::new();
        for w in &waits {
            let Some(meta) = parse_gate_meta(w.gate_json.as_deref()) else {
                continue;
            };
            let rid = gate_requirement_id(w, &tasks, &batches);
            if let Some(wanted) = filter_req.as_deref() {
                if rid
                    .as_deref()
                    .is_none_or(|r| !r.eq_ignore_ascii_case(wanted))
                {
                    continue;
                }
            }
            let mut val = wait_json(w);
            val["requirementId"] = json!(rid);
            if let GateMeta::Plan { name, .. } = meta {
                val["documentName"] = json!(name);
            }
            items.push(val);
        }
        return Ok(json!({"ok": true, "gates": items}));
    }

    let route = require_leader(store, team, me, "只有统筹可以管理流程关卡")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let active_team = load_team(store, &team.id)?
        .filter(|t| t.status != "archived")
        .context("团队不存在或已归档")?;
    let now_ms = now();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let waits = read_waits(&tx, &team.id)?;

    let (wait, repeated) = match action {
        "open" => {
            if req.get("file").is_some() && req.get("markdown").is_none() {
                bail!("方案正文须由命令行读取后传入，执行内核不直接按请求路径读取本地文件");
            }
            let req_hint = str_field(req, "requirement");
            let task_hint = str_field(req, "task");
            match (req_hint, task_hint) {
                (Some(_), Some(_)) => bail!("请只指定 --requirement（方案关卡）或 --task（重新开启返工决定）其中一项"),
                (None, None) => bail!("请指定 --requirement <需求编号>（方案关卡）或 --task <任务编号>（重新开启返工决定）"),
                (Some(rhint), None) => {
                    let reqs = read_requirements(&tx, &team.id)?;
                    let target_req = find_requirement(&reqs, rhint)
                        .with_context(|| format!("找不到需求 {rhint}"))?;
                    if target_req.status != "open" {
                        bail!("需求 {} 已结束，不能开启方案关卡", target_req.id);
                    }
                    let title = validate_question(
                        str_field(req, "title").context("请填写方案标题（--title）")?,
                    )?;
                    let doc_name = str_field(req, "name").context("缺少方案文件名称")?;
                    let markdown = req
                        .get("markdown")
                        .and_then(Value::as_str)
                        .context("缺少方案文件正文（--file）")?;
                    let (name, markdown) = validate_plan_doc(doc_name, markdown)?;
                    let target_ref = format!("requirement:{}", target_req.id);

                    if let Some(existing) = waits.iter().find(|w| {
                        w.state == "open"
                            && matches!(parse_gate_meta(w.gate_json.as_deref()), Some(GateMeta::Plan { .. }))
                            && w.targets.iter().any(|t| t.eq_ignore_ascii_case(&target_ref))
                    }) {
                        let same = existing.question == title
                            && matches!(
                                parse_gate_meta(existing.gate_json.as_deref()),
                                Some(GateMeta::Plan {
                                    name: Some(n),
                                    markdown: Some(m),
                                    ..
                                }) if n == name && m == markdown
                            );
                        if same {
                            (existing.clone(), true)
                        } else {
                            bail!(
                                "需求 {} 已有待确认的方案关卡 {}，请先取消（team gate cancel --id {}）后再提交新方案",
                                target_req.id,
                                existing.id,
                                existing.id
                            );
                        }
                    } else {
                        let id = next_prefixed_id(waits.iter().map(|w| &w.id), 'D');
                        let options = plan_gate_options();
                        let options_json = serde_json::to_string(&options)?;
                        let gate_json = serde_json::to_string(&json!({
                            "type": "plan",
                            "name": name,
                            "markdown": markdown,
                        }))?;
                        tx.execute(
                            "INSERT INTO team_waits (
                                team_id, id, kind, question, detail, options_json,
                                source_session_id, source_seq, state, resolution_json, revision,
                                created_at, updated_at, resolved_at, resolved_by, gate_json
                             ) VALUES (?1, ?2, 'decision', ?3, NULL, ?4, ?5, NULL, 'open', NULL, 1, ?6, ?6, NULL, NULL, ?7)",
                            params![
                                team.id,
                                id,
                                title,
                                options_json,
                                me.session_id,
                                now_ms as i64,
                                gate_json,
                            ],
                        )?;
                        tx.execute(
                            "INSERT INTO team_wait_targets (team_id, wait_id, target_ref) VALUES (?1, ?2, ?3)",
                            params![team.id, id, target_ref],
                        )?;
                        (
                            WaitRow {
                                id,
                                kind: "decision".to_string(),
                                question: title,
                                detail: None,
                                options,
                                source_session_id: Some(me.session_id.clone()),
                                source_seq: None,
                                state: "open".to_string(),
                                resolution: None,
                                revision: 1,
                                created_at: now_ms,
                                updated_at: now_ms,
                                resolved_at: None,
                                resolved_by: None,
                                gate_json: Some(gate_json),
                                targets: vec![target_ref],
                            },
                            false,
                        )
                    }
                }
                (None, Some(thint)) => {
                    let custom_title = str_field(req, "title")
                        .map(validate_question)
                        .transpose()?;
                    let info = consecutive_rework_chain(&tx, &team.id, thint)?
                        .with_context(|| format!("任务 {thint} 不存在、属于审查任务或未关联需求，无法开启返工关卡"))?;
                    if info.rounds.is_empty() {
                        bail!(
                            "任务 {} 最新审查结论不是退回（rework），无需开启返工关卡",
                            info.tip.code
                        );
                    }
                    let epoch_gates = active_epoch_rework_gates(&waits, &info);
                    if let Some(open_existing) = epoch_gates.iter().find(|w| w.state == "open") {
                        ((*open_existing).clone(), true)
                    } else {
                        let opened = insert_rework_gate_in_tx(
                            &tx,
                            &team.id,
                            &waits,
                            &info,
                            custom_title,
                            Some(&me.session_id),
                            now_ms,
                        )?;
                        (opened, false)
                    }
                }
            }
        }
        "cancel" => {
            let hint = str_field(req, "id").context("请指定关卡编号（--id）")?;
            let release = req.get("release").and_then(Value::as_bool).unwrap_or(false);
            let mut row = find_wait(&waits, hint)
                .cloned()
                .with_context(|| format!("找不到关卡 {hint}"))?;
            match parse_gate_meta(row.gate_json.as_deref()) {
                None => bail!("{} 是普通共同等待，请改用 team wait cancel --id {}", row.id, row.id),
                Some(GateMeta::Rework { .. }) => bail!(
                    "连续退回关卡 {} 不能手动取消；请等待用户决定，若用户在对话中已决定请用 team gate resolve 补记，若审查结论更正为通过请用 team review-result --verdict pass",
                    row.id
                ),
                Some(GateMeta::Plan {
                    released: already_released,
                    ..
                }) => {
                    if release {
                        let reqs = read_requirements(&tx, &team.id)?;
                        let target_req = row
                            .targets
                            .iter()
                            .find_map(|raw| match split_ref(raw)? {
                                (RefKind::Requirement, id) => find_requirement(&reqs, id),
                                _ => None,
                            });
                        if active_team.require_plan_approval
                            && target_req.is_some_and(|r| r.plan_required)
                        {
                            let rid = target_req.map(|r| r.id.as_str()).unwrap_or("该需求");
                            bail!(
                                "团队已启用方案必审，需求 {rid} 的方案关卡不能用 --release 解除限制；请修订方案后重新运行 team gate open 提交确认"
                            );
                        }
                    }
                    match row.state.as_str() {
                        "resolved" => bail!("方案关卡 {} 已处理，不能取消", row.id),
                        "cancelled" if !release || already_released => (row, true),
                        "open" | "cancelled" => {
                            let mut gate_val: Value = row
                                .gate_json
                                .as_deref()
                                .and_then(|s| serde_json::from_str(s).ok())
                                .unwrap_or_else(|| json!({"type": "plan"}));
                            if release {
                                gate_val["released"] = json!(true);
                            }
                            let new_gate_json = serde_json::to_string(&gate_val)?;
                            row.state = "cancelled".to_string();
                            row.revision += 1;
                            row.updated_at = now_ms;
                            if row.resolved_at.is_none() {
                                row.resolved_at = Some(now_ms);
                            }
                            row.resolved_by = Some(me.session_id.clone());
                            row.gate_json = Some(new_gate_json.clone());
                            tx.execute(
                                "UPDATE team_waits
                                 SET state = 'cancelled', revision = ?1, updated_at = ?2,
                                     resolved_at = COALESCE(resolved_at, ?2), resolved_by = ?3,
                                     gate_json = ?4
                                 WHERE team_id = ?5 AND id = ?6",
                                params![
                                    row.revision as i64,
                                    now_ms as i64,
                                    me.session_id,
                                    new_gate_json,
                                    team.id,
                                    row.id,
                                ],
                            )?;
                            (row, false)
                        }
                        other => bail!("方案关卡 {} 状态异常：{other}", row.id),
                    }
                }
            }
        }
        "resolve" => {
            let hint = str_field(req, "id").context("请指定关卡编号（--id）")?;
            let opt_hint = str_field(req, "option").context("请指定选项编号（--option）")?;
            let expected_rev = req
                .get("revision")
                .and_then(Value::as_u64)
                .filter(|&r| r > 0)
                .context("请提供有效的关卡版本号（--revision）")?;
            let raw_comment = req.get("comment").and_then(Value::as_str);
            let raw_member = str_field(req, "member");

            let mut row = find_wait(&waits, hint)
                .cloned()
                .with_context(|| format!("找不到关卡 {hint}"))?;
            let Some(gate_meta) = parse_gate_meta(row.gate_json.as_deref()) else {
                bail!(
                    "{} 是普通共同等待，请改用 team wait resolve --id {} --option {}",
                    row.id,
                    row.id,
                    opt_hint
                );
            };
            let matched = find_option(&row.options, opt_hint)
                .cloned()
                .with_context(|| {
                    let ids = row
                        .options
                        .iter()
                        .map(|o| o.id.as_str())
                        .collect::<Vec<_>>()
                        .join("、");
                    format!("关卡 {} 没有选项「{}」（可用：{}）", row.id, opt_hint, ids)
                })?;

            let members = read_members(&tx, &team.id)?;
            let tasks = read_task_heads(&tx, &team.id)?;
            let (comment, member_id) = match &gate_meta {
                GateMeta::Plan { .. } => {
                    if raw_member.is_some() {
                        bail!("方案关卡不支持指定 --member");
                    }
                    let c = validate_gate_comment(raw_comment, matched.id == "o2")?;
                    (c, None)
                }
                GateMeta::Rework { task_id, .. } => {
                    let tip = task_id
                        .as_deref()
                        .and_then(|tid| find_task(&tasks, tid))
                        .or_else(|| {
                            row.targets.iter().find_map(|raw| {
                                let (RefKind::Task, code) = split_ref(raw)? else {
                                    return None;
                                };
                                find_task(&tasks, code)
                            })
                        })
                        .context("找不到返工关卡关联的目标任务")?;
                    if matched.id == "o2" {
                        let mhint =
                            raw_member.context("选择换人做（o2）时请用 --member 指定接手成员")?;
                        let resolved_member =
                            resolve_member_by_target_with(&members, mhint, lang_cfg)
                                .map_err(|err| err.into_error(mhint, true))?;
                        match verify_rework_candidate(
                            &tx,
                            &team.id,
                            &members,
                            tip,
                            Some(&resolved_member.session_id),
                        ) {
                            Ok(valid) => (
                                validate_gate_comment(raw_comment, false)?,
                                Some(valid.session_id.clone()),
                            ),
                            Err(CandidateError::Missing) => {
                                bail!("选择换人做（o2）时请用 --member 指定接手成员")
                            }
                            Err(CandidateError::SameAsOriginal(name)) => {
                                bail!("换人做不能选择原负责成员「{name}」")
                            }
                            Err(CandidateError::NotInTeam) => {
                                bail!("所选接手成员不在团队中")
                            }
                            Err(CandidateError::IsLeader(name)) => {
                                bail!("成员「{name}」当前担任统筹，不能作为返工接手人")
                            }
                            Err(CandidateError::OnVacation(name)) => {
                                bail!("成员「{name}」正在休假，不能作为返工接手人")
                            }
                        }
                    } else {
                        if raw_member.is_some() {
                            bail!("只有选择换人做（o2）时才能指定 --member");
                        }
                        (validate_gate_comment(raw_comment, false)?, None)
                    }
                }
            };

            match row.state.as_str() {
                "resolved" => {
                    let same = row.resolution.as_ref().is_some_and(|res| {
                        res.option_id == matched.id
                            && res.comment == comment
                            && res.member_id == member_id
                    });
                    if same {
                        (row, true)
                    } else {
                        let prev = row
                            .resolution
                            .as_ref()
                            .map(|res| format!("「{}」（{}）", res.label, res.option_id))
                            .unwrap_or_else(|| "其他决定".to_string());
                        bail!(
                            "关卡 {} 已记录决定 {}，不能改为「{}」（{}）",
                            row.id,
                            prev,
                            matched.label,
                            matched.id
                        );
                    }
                }
                "cancelled" => bail!("关卡 {} 已取消，不能处理", row.id),
                "open" => {
                    if row.revision != expected_rev {
                        bail!(
                            "关卡 {} 版本已更新（当前 revision={}，传入 {}），请先用 team gate list 核对最新状态",
                            row.id,
                            row.revision,
                            expected_rev
                        );
                    }
                    let resolution = WaitResolution {
                        option_id: matched.id.clone(),
                        label: matched.label.clone(),
                        via: "command".to_string(),
                        comment,
                        member_id,
                    };
                    let resolution_json = serde_json::to_string(&resolution)?;
                    row.state = "resolved".to_string();
                    row.resolution = Some(resolution);
                    row.revision += 1;
                    row.updated_at = now_ms;
                    row.resolved_at = Some(now_ms);
                    row.resolved_by = Some(me.session_id.clone());
                    tx.execute(
                        "UPDATE team_waits
                         SET state = 'resolved', resolution_json = ?1, revision = ?2,
                             updated_at = ?3, resolved_at = ?3, resolved_by = ?4
                         WHERE team_id = ?5 AND id = ?6",
                        params![
                            resolution_json,
                            row.revision as i64,
                            now_ms as i64,
                            me.session_id,
                            team.id,
                            row.id,
                        ],
                    )?;
                    (row, false)
                }
                other => bail!("关卡 {} 状态异常：{other}", row.id),
            }
        }
        other => bail!("未知的 gate 子命令：{other}"),
    };
    tx.commit()?;
    drop(conn);
    if !repeated {
        bump_revision();
    }
    Ok(json!({"ok": true, "wait": wait_json(&wait), "repeated": repeated}))
}

fn display_plan_file_name(path: &std::path::Path) -> String {
    let has_parent_dir = path
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir));
    if path.is_relative() && !has_parent_dir {
        let rel = path.to_string_lossy().replace('\\', "/");
        let trimmed = rel.trim_start_matches("./").trim();
        if !trimmed.is_empty() && trimmed.chars().count() <= PLAN_NAME_MAX_CHARS {
            return trimmed.to_string();
        }
    }
    path.file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "plan.md".to_string())
}

pub fn read_cli_plan_markdown_file(path: &std::path::Path) -> Result<(String, String)> {
    use std::io::Read;
    let meta =
        std::fs::metadata(path).with_context(|| format!("无法读取方案文件 {}", path.display()))?;
    if !meta.is_file() {
        bail!("方案文件须为普通文件：{}", path.display());
    }
    if meta.len() > PLAN_DOC_MAX_BYTES as u64 {
        bail!("方案文件不能超过 128 KiB");
    }
    let file = std::fs::File::open(path)
        .with_context(|| format!("无法打开方案文件 {}", path.display()))?;
    let mut bytes = Vec::new();
    file.take(PLAN_DOC_MAX_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .with_context(|| format!("读取方案文件失败 {}", path.display()))?;
    if bytes.len() > PLAN_DOC_MAX_BYTES {
        bail!("方案文件不能超过 128 KiB");
    }
    let markdown =
        String::from_utf8(bytes).map_err(|_| anyhow::anyhow!("方案文件须为 UTF-8 编码文本"))?;
    let name = display_plan_file_name(path);
    validate_plan_doc(&name, &markdown)
}

pub fn cli_gate_open(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    requirement: Option<&str>,
    task: Option<&str>,
    title: Option<&str>,
    file: Option<&std::path::Path>,
) -> Result<()> {
    let payload = match (requirement, task) {
        (Some(_), Some(_)) => {
            bail!("请只指定 --requirement（方案关卡）或 --task（重新开启返工决定）其中一项")
        }
        (None, None) => {
            bail!("请指定 --requirement <需求编号>（方案关卡）或 --task <任务编号>（重新开启返工决定）")
        }
        (Some(req_id), None) => {
            let title = title.context("开启方案关卡请提供 --title <标题>")?;
            let path = file.context("开启方案关卡请提供 --file <方案文件路径>")?;
            let (name, markdown) = read_cli_plan_markdown_file(path)?;
            json!({
                "team": "gate",
                "action": "open",
                "teamId": team_id,
                "requirement": req_id,
                "title": title,
                "name": name,
                "markdown": markdown,
            })
        }
        (None, Some(task_code)) => {
            if file.is_some() {
                bail!("重新开启返工决定（--task）不能同时指定 --file");
            }
            json!({
                "team": "gate",
                "action": "open",
                "teamId": team_id,
                "task": task_code,
                "title": title,
            })
        }
    };
    let reply = ipc_call(data_dir, payload, "开启流程关卡失败")?;
    let wait = &reply["wait"];
    let wid = wait["waitId"].as_str().unwrap_or("D?");
    let rev = wait["revision"].as_u64().unwrap_or(1);
    let q = wait["question"].as_str().unwrap_or("");
    if reply["repeated"] == true {
        println!("流程关卡 {wid}（revision={rev}）已开启，未重复创建：{q}");
    } else {
        println!("已开启流程关卡 {wid}（revision={rev}）：{q}");
        if let Some(opts) = wait["options"].as_array() {
            for opt in opts {
                let oid = opt["id"].as_str().unwrap_or("o?");
                let label = opt["label"].as_str().unwrap_or("");
                println!("- {oid}：{label}");
            }
        }
    }
    Ok(())
}

pub fn cli_gate_cancel(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    release: bool,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "gate",
            "action": "cancel",
            "teamId": team_id,
            "id": id,
            "release": release,
        }),
        "取消流程关卡失败",
    )?;
    let wid = reply["wait"]["waitId"].as_str().unwrap_or(id);
    if reply["repeated"] == true {
        println!("方案关卡 {wid} 已处于取消状态");
    } else if release {
        println!("已取消方案关卡 {wid} 并解除自愿方案限制");
    } else {
        println!("已取消方案关卡 {wid}（重新提交方案并获批前仍暂缓开发；若不再需要自愿确认请加 --release）");
    }
    Ok(())
}

pub fn cli_gate_resolve(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    revision: u64,
    option: &str,
    comment: Option<&str>,
    member: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "gate",
            "action": "resolve",
            "teamId": team_id,
            "id": id,
            "revision": revision,
            "option": option,
            "comment": comment,
            "member": member,
        }),
        "记录流程关卡结果失败",
    )?;
    let wait = &reply["wait"];
    let wid = wait["waitId"].as_str().unwrap_or(id);
    let label = wait["resolution"]["label"].as_str().unwrap_or("");
    let oid = wait["resolution"]["optionId"].as_str().unwrap_or(option);
    if reply["repeated"] == true {
        println!("关卡 {wid} 已选定「{label}」（{oid}），未重复记录");
    } else {
        println!("已记录关卡 {wid} 的结果：「{label}」（{oid}）");
    }
    Ok(())
}

pub fn cli_gate_list(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    requirement: Option<&str>,
    as_json: bool,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "gate",
            "action": "list",
            "teamId": team_id,
            "requirement": requirement,
        }),
        "读取流程关卡列表失败",
    )?;
    let gates = reply["gates"].as_array().cloned().unwrap_or_default();
    if as_json {
        println!("{}", serde_json::to_string_pretty(&gates)?);
        return Ok(());
    }
    if gates.is_empty() {
        println!("暂无流程关卡");
        return Ok(());
    }
    for g in gates {
        let wid = g["waitId"].as_str().unwrap_or("D?");
        let gtype = g["gateType"].as_str().unwrap_or("gate");
        let state = g["state"].as_str().unwrap_or("open");
        let rev = g["revision"].as_u64().unwrap_or(1);
        let q = g["question"].as_str().unwrap_or("");
        let scope = g["requirementId"]
            .as_str()
            .map(|r| format!("需求 {r} · "))
            .unwrap_or_default();
        let mut line = format!("- {wid} [{gtype} · {state} · revision={rev}] {scope}{q}");
        if let Some(res) = g.get("resolution").filter(|v| !v.is_null()) {
            let label = res["label"].as_str().unwrap_or("");
            let oid = res["optionId"].as_str().unwrap_or("");
            line.push_str(&format!(" → {label}（{oid}）"));
        } else if g["released"] == true {
            line.push_str("（已解除自愿限制）");
        }
        println!("{line}");
    }
    Ok(())
}

pub fn cli_wait_open(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    question: &str,
    options: &[String],
    detail: Option<&str>,
    targets: &[String],
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "wait",
            "action": "open",
            "teamId": team_id,
            "question": question,
            "options": options,
            "detail": detail,
            "targets": targets,
        }),
        "创建共同等待失败",
    )?;
    let wait = &reply["wait"];
    let wid = wait["waitId"].as_str().unwrap_or("D?");
    let q = wait["question"].as_str().unwrap_or(question);
    println!("已创建共同等待 {wid}：{q}");
    if let Some(opts) = wait["options"].as_array() {
        for opt in opts {
            let oid = opt["id"].as_str().unwrap_or("o?");
            let label = opt["label"].as_str().unwrap_or("");
            println!("- {oid}：{label}");
        }
    }
    if let Some(tgts) = wait["targets"].as_array().filter(|a| !a.is_empty()) {
        let joined = tgts
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join("、");
        println!("直接影响：{joined}");
    }
    Ok(())
}

pub fn cli_wait_cancel(data_dir: &std::path::Path, team_id: Option<&str>, id: &str) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "wait", "action": "cancel", "teamId": team_id, "id": id}),
        "取消共同等待失败",
    )?;
    let wid = reply["wait"]["waitId"].as_str().unwrap_or(id);
    if reply["repeated"] == true {
        println!("共同等待 {wid} 已取消");
    } else {
        println!("已取消共同等待 {wid}");
    }
    Ok(())
}

pub fn cli_wait_resolve(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    option: &str,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({"team": "wait", "action": "resolve", "teamId": team_id, "id": id, "option": option}),
        "记录共同等待结果失败",
    )?;
    let wait = &reply["wait"];
    let wid = wait["waitId"].as_str().unwrap_or(id);
    let label = wait["resolution"]["label"].as_str().unwrap_or("");
    let oid = wait["resolution"]["optionId"].as_str().unwrap_or(option);
    if reply["repeated"] == true {
        println!("共同等待 {wid} 已选定「{label}」（{oid}），未重复记录");
    } else {
        println!("已记录共同等待 {wid} 的结果：「{label}」（{oid}）");
    }
    Ok(())
}

// ───────────────────────────── HTTP 處理接口 ─────────────────────────────

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ResolveWaitRequest {
    pub option_id: String,
    pub revision: u64,
    pub request_id: String,
    pub page: Option<String>,
    pub owner_key: Option<String>,
    #[serde(default)]
    pub comment: Option<String>,
    #[serde(default)]
    pub member_id: Option<String>,
}

/// 計算等待處理請求的冪等指紋：未帶 `comment` 與 `memberId` 時維持既有 `[wid, option, revision]` SHA-256 不變。
pub(super) fn wait_request_fingerprint(
    wid_norm: &str,
    option_id: &str,
    revision: u64,
    comment: Option<&str>,
    member_id: Option<&str>,
) -> std::result::Result<String, serde_json::Error> {
    let comment_norm = comment.map(str::trim).filter(|s| !s.is_empty());
    let member_norm = member_id.map(str::trim).filter(|s| !s.is_empty());
    let signature = if comment_norm.is_none() && member_norm.is_none() {
        json!([wid_norm, option_id.to_ascii_lowercase(), revision])
    } else {
        json!([
            wid_norm,
            option_id.to_ascii_lowercase(),
            revision,
            comment_norm.unwrap_or(""),
            member_norm.unwrap_or(""),
        ])
    };
    let sig_bytes = serde_json::to_vec(&signature)?;
    Ok(format!("{:x}", Sha256::digest(&sig_bytes)))
}

/// 處理共同等待接口的錯誤，帶結構化 `code`（衝突時另附最新的 `wait` 狀態）。
#[derive(Debug)]
struct WaitHttpError {
    status: StatusCode,
    body: Value,
}

impl WaitHttpError {
    fn simple(status: StatusCode, error: impl Into<String>) -> Self {
        Self {
            status,
            body: json!({"error": error.into()}),
        }
    }

    fn coded(status: StatusCode, code: &'static str, error: impl Into<String>) -> Self {
        Self {
            status,
            body: json!({"error": error.into(), "code": code}),
        }
    }

    fn wait_conflict(error: impl Into<String>, wait: &WaitRow) -> Self {
        Self {
            status: StatusCode::CONFLICT,
            body: json!({
                "error": error.into(),
                "code": "wait_conflict",
                "wait": wait_state_json(wait),
            }),
        }
    }

    fn internal(error: anyhow::Error) -> Self {
        Self::simple(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("团队数据读写失败：{}", describe(&error)),
        )
    }
}

impl IntoResponse for WaitHttpError {
    fn into_response(self) -> Response {
        (self.status, Json(self.body)).into_response()
    }
}

fn check_receipt(
    conn: &Connection,
    team_id: &str,
    request_id: &str,
    fingerprint: &str,
) -> std::result::Result<Option<Value>, WaitHttpError> {
    let row: Option<(String, String)> = conn
        .query_row(
            "SELECT fingerprint, response FROM team_wait_requests WHERE team_id = ?1 AND request_id = ?2",
            params![team_id, request_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(|e| WaitHttpError::internal(e.into()))?;
    match row {
        Some((saved, _)) if saved != fingerprint => Err(WaitHttpError::coded(
            StatusCode::CONFLICT,
            "request_conflict",
            "同一请求编号对应了不同的提交内容",
        )),
        Some((_, response)) => {
            let parsed: Value =
                serde_json::from_str(&response).map_err(|e| WaitHttpError::internal(e.into()))?;
            Ok(Some(parsed))
        }
        None => Ok(None),
    }
}

fn resolve_wait_sync(
    state: &AppState,
    credential: &Credential,
    team_id: &str,
    wid: &str,
    req: &ResolveWaitRequest,
) -> std::result::Result<Value, WaitHttpError> {
    let request_id = req.request_id.trim();
    if request_id.is_empty() || request_id.chars().count() > REQUEST_ID_MAX_CHARS {
        return Err(WaitHttpError::simple(
            StatusCode::BAD_REQUEST,
            format!("请提供 1–{REQUEST_ID_MAX_CHARS} 字的请求编号（requestId）"),
        ));
    }
    let option_id = req.option_id.trim();
    if option_id.is_empty() {
        return Err(WaitHttpError::simple(
            StatusCode::BAD_REQUEST,
            "请选择一个选项",
        ));
    }
    if req.revision == 0 {
        return Err(WaitHttpError::simple(StatusCode::BAD_REQUEST, "版本号无效"));
    }
    let wid_norm = strip_wait_prefix(wid).to_ascii_uppercase();
    if wid_norm.is_empty() {
        return Err(WaitHttpError::simple(
            StatusCode::BAD_REQUEST,
            "请指定共同等待编号",
        ));
    }
    let fingerprint = wait_request_fingerprint(
        &wid_norm,
        option_id,
        req.revision,
        req.comment.as_deref(),
        req.member_id.as_deref(),
    )
    .map_err(|e| WaitHttpError::internal(e.into()))?;

    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);

    let Some(team) = load_team(&state.store, team_id).map_err(WaitHttpError::internal)? else {
        return Err(WaitHttpError::simple(StatusCode::NOT_FOUND, "团队不存在"));
    };

    // 1. 冪等檢查（先查已存收據：同一 requestId 重試直接回原 200，不同內容回 409）。
    {
        let db = state.store.0.lock().unwrap();
        if let Some(reply) = check_receipt(&db, team_id, request_id, &fingerprint)? {
            return Ok(reply);
        }
    }

    // 2. 團隊未歸檔，並核對當值統籌（或交接凍結期間的原統籌）的輸入權。
    if team.status == "archived" {
        return Err(WaitHttpError::coded(
            StatusCode::CONFLICT,
            "archived",
            "团队已归档，无法处理共同等待",
        ));
    }
    let members = load_members(&state.store, team_id).map_err(WaitHttpError::internal)?;
    let duty = leadership::load(&state.store, team_id).map_err(WaitHttpError::internal)?;

    let (leader_member, verify_session_id) = if duty.is_frozen() {
        let transfer = leadership::handover::frozen(&state.store.0.lock().unwrap(), team_id)
            .map_err(WaitHttpError::internal)?
            .ok_or_else(|| {
                WaitHttpError::coded(StatusCode::CONFLICT, "stale_revision", "交接状态已变化")
            })?;
        let member = members
            .iter()
            .find(|m| m.session_id == transfer.source)
            .cloned()
            .ok_or_else(|| {
                WaitHttpError::coded(StatusCode::CONFLICT, "no_leader", "团队没有当值统筹")
            })?;
        (member, transfer.source)
    } else {
        let route = duty.route(team_id).ok_or_else(|| {
            WaitHttpError::coded(StatusCode::CONFLICT, "no_leader", "团队没有当值统筹")
        })?;
        let member = members
            .iter()
            .find(|m| m.session_id == route.session_id)
            .cloned()
            .ok_or_else(|| {
                WaitHttpError::coded(StatusCode::CONFLICT, "no_leader", "团队没有当值统筹")
            })?;
        let sid = member.session_id.clone();
        (member, sid)
    };

    // 釋放寫鎖前先等會話收尾（若有），避免在寫鎖裡等 I/O；真正寫入時會在寫鎖內再核對一次輸入權。
    if !is_pending_session(&verify_session_id) {
        wait_settled(&state.sessions, &verify_session_id);
    }
    let check_leader_control = || -> std::result::Result<(), WaitHttpError> {
        if is_pending_session(&verify_session_id) {
            return Ok(());
        }
        let current_id = latest_replacement(&state.store, &verify_session_id)
            .map(|next| next.id)
            .unwrap_or_else(|| verify_session_id.clone());
        if let Some(runtime) = running_runtime(&state.sessions, &current_id) {
            runtime
                .verify_team_leader_input(LeaderInputAuth {
                    credential_id: &credential.id,
                    page: req.page.as_deref(),
                    owner_key: req.owner_key.as_deref(),
                    freshly_woken: false,
                })
                .map_err(|denial| {
                    WaitHttpError::coded(StatusCode::CONFLICT, "control_required", denial.message())
                })?;
        }
        Ok(())
    };
    check_leader_control()?;

    // 3. 持寫鎖與資料庫交易：再核對收據與輸入權、檢查狀態與版本、寫入結果與收據。
    let _write = hold(&locks.write);
    check_leader_control()?;

    let now_ms = now();
    let (reply, notice_summary) = {
        let mut db = state.store.0.lock().unwrap();
        let tx = db
            .transaction()
            .map_err(|e| WaitHttpError::internal(e.into()))?;
        if let Some(reply) = check_receipt(&tx, team_id, request_id, &fingerprint)? {
            return Ok(reply);
        }
        let waits = read_waits(&tx, team_id).map_err(WaitHttpError::internal)?;
        let Some(mut row) = find_wait(&waits, wid).cloned() else {
            return Err(WaitHttpError::simple(
                StatusCode::NOT_FOUND,
                "找不到共同等待",
            ));
        };
        if row.state != "open" {
            let reason = match row.state.as_str() {
                "resolved" => "该共同等待已处理",
                "cancelled" => "该共同等待已取消",
                _ => "该共同等待当前无法处理",
            };
            return Err(WaitHttpError::wait_conflict(reason, &row));
        }
        if row.revision != req.revision {
            return Err(WaitHttpError::wait_conflict(
                "该共同等待已更新，请刷新后重试",
                &row,
            ));
        }
        let Some(matched) = find_option(&row.options, option_id).cloned() else {
            return Err(WaitHttpError::simple(StatusCode::BAD_REQUEST, "选项不存在"));
        };

        let gate_meta = parse_gate_meta(row.gate_json.as_deref());
        let tx_members = read_members(&tx, team_id).map_err(WaitHttpError::internal)?;
        let tx_tasks = read_task_heads(&tx, team_id).map_err(WaitHttpError::internal)?;
        let tx_batches = read_batches(&tx, team_id).map_err(WaitHttpError::internal)?;

        let (comment, resolved_member_id, gate_notice) = match &gate_meta {
            None => {
                if req
                    .member_id
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
                {
                    return Err(WaitHttpError::simple(
                        StatusCode::BAD_REQUEST,
                        "普通共同等待不支持指定接手成员",
                    ));
                }
                let comment = validate_gate_comment(req.comment.as_deref(), false)
                    .map_err(|e| WaitHttpError::simple(StatusCode::BAD_REQUEST, describe(&e)))?;
                (comment, None, None)
            }
            Some(GateMeta::Plan { .. }) => {
                if req
                    .member_id
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
                {
                    return Err(WaitHttpError::simple(
                        StatusCode::BAD_REQUEST,
                        "方案确认不支持指定接手成员",
                    ));
                }
                let comment = validate_gate_comment(req.comment.as_deref(), matched.id == "o2")
                    .map_err(|e| {
                        let code = if matched.id == "o2"
                            && req
                                .comment
                                .as_deref()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .is_none()
                        {
                            "comment_required"
                        } else {
                            "invalid_comment"
                        };
                        WaitHttpError::coded(StatusCode::BAD_REQUEST, code, describe(&e))
                    })?;
                let req_id = gate_requirement_id(&row, &tx_tasks, &tx_batches)
                    .unwrap_or_else(|| "R?".into());
                let notice = if matched.id == "o1" {
                    format!(
                        "用户在流程页批准了需求 {req_id} 的方案关卡 {}「{}」：选择「{}」（{}）。现在可按已批准方案分派开发任务。",
                        row.id, row.question, matched.label, matched.id
                    )
                } else {
                    format!(
                        "用户在流程页退回了需求 {req_id} 的方案关卡 {}「{}」：选择「{}」（{}）。\n修改意见：{}\n请修订方案后重新运行 team gate open --requirement {req_id} 提交确认，获批前暂勿分派开发任务。",
                        row.id,
                        row.question,
                        matched.label,
                        matched.id,
                        comment.as_deref().unwrap_or_default()
                    )
                };
                (comment, None, Some(notice))
            }
            Some(GateMeta::Rework { task_id, .. }) => {
                let tip = task_id
                    .as_deref()
                    .and_then(|tid| find_task(&tx_tasks, tid))
                    .or_else(|| {
                        row.targets.iter().find_map(|raw| {
                            let (RefKind::Task, code) = split_ref(raw)? else {
                                return None;
                            };
                            find_task(&tx_tasks, code)
                        })
                    })
                    .ok_or_else(|| {
                        WaitHttpError::coded(
                            StatusCode::CONFLICT,
                            "target_missing",
                            "返工关卡关联的目标任务不存在",
                        )
                    })?;
                let req_id = effective_head_requirement(&tx_tasks, &tx_batches, tip)
                    .unwrap_or_else(|| "R?".into());
                let orig_name = tip
                    .assignee_session_id
                    .as_deref()
                    .and_then(|sid| tx_members.iter().find(|m| m.session_id == sid))
                    .map(|m| m.display_name.as_str())
                    .unwrap_or("原负责成员");
                if matched.id == "o2" {
                    let cand = match verify_rework_candidate(
                        &tx,
                        team_id,
                        &tx_members,
                        tip,
                        req.member_id.as_deref(),
                    ) {
                        Ok(m) => m,
                        Err(CandidateError::Missing) => {
                            return Err(WaitHttpError::coded(
                                StatusCode::BAD_REQUEST,
                                "member_required",
                                "选择换人做时请选择接手成员",
                            ));
                        }
                        Err(CandidateError::SameAsOriginal(name)) => {
                            return Err(WaitHttpError::coded(
                                StatusCode::BAD_REQUEST,
                                "invalid_candidate",
                                format!("换人做不能选择原负责成员「{name}」"),
                            ));
                        }
                        Err(CandidateError::NotInTeam) => {
                            return Err(WaitHttpError {
                                status: StatusCode::CONFLICT,
                                body: json!({
                                    "error": "所选接手成员已不在团队中，请刷新后重新选择",
                                    "code": "candidate_invalid",
                                    "wait": wait_state_json(&row),
                                }),
                            });
                        }
                        Err(CandidateError::IsLeader(name)) => {
                            return Err(WaitHttpError {
                                status: StatusCode::CONFLICT,
                                body: json!({
                                    "error": format!("成员「{name}」当前担任统筹，不能作为返工接手人"),
                                    "code": "candidate_invalid",
                                    "wait": wait_state_json(&row),
                                }),
                            });
                        }
                        Err(CandidateError::OnVacation(name)) => {
                            return Err(WaitHttpError {
                                status: StatusCode::CONFLICT,
                                body: json!({
                                    "error": format!("所选接手成员「{name}」正在休假，请刷新后选择其他成员"),
                                    "code": "candidate_invalid",
                                    "wait": wait_state_json(&row),
                                }),
                            });
                        }
                    };
                    let comment =
                        validate_gate_comment(req.comment.as_deref(), false).map_err(|e| {
                            WaitHttpError::simple(StatusCode::BAD_REQUEST, describe(&e))
                        })?;
                    let resolved_branch = tip
                        .worktree_branch
                        .clone()
                        .filter(|s| !s.trim().is_empty())
                        .or_else(|| {
                            let sid = tip.assignee_session_id.as_deref()?;
                            let raw: String = tx
                                .query_row("SELECT data FROM sessions WHERE id = ?1", [sid], |r| {
                                    r.get(0)
                                })
                                .ok()?;
                            serde_json::from_str::<SessionInfo>(&raw)
                                .ok()?
                                .worktree
                                .map(|w| w.branch)
                                .filter(|b| !b.trim().is_empty())
                        });
                    let branch_desc = resolved_branch
                        .as_deref()
                        .unwrap_or("主项目目录（无独立分支）");
                    let mut notice = format!(
                        "用户在流程页处理了需求 {req_id} 的返工关卡 {}（目标任务 {}「{}」）：选择「{}」（o2），指定由「{}」（{}）接手。\n原任务分支：{branch_desc}（原负责人：{orig_name}）。系统不会自动切换分支或复制未提交改动，请在分派 --rework-of {} 给「{}」时一并说明原分支与交接信息。",
                        row.id,
                        tip.code,
                        tip.title,
                        matched.label,
                        cand.display_name,
                        cand.session_id,
                        tip.code,
                        cand.display_name
                    );
                    if let Some(c) = comment.as_deref() {
                        notice.push_str(&format!("\n补充意见：{c}"));
                    }
                    (comment, Some(cand.session_id.clone()), Some(notice))
                } else {
                    if req
                        .member_id
                        .as_deref()
                        .is_some_and(|s| !s.trim().is_empty())
                    {
                        return Err(WaitHttpError::simple(
                            StatusCode::BAD_REQUEST,
                            "只有选择换人做时才能指定接手成员",
                        ));
                    }
                    let comment =
                        validate_gate_comment(req.comment.as_deref(), false).map_err(|e| {
                            WaitHttpError::simple(StatusCode::BAD_REQUEST, describe(&e))
                        })?;
                    let mut notice = if matched.id == "o1" {
                        format!(
                            "用户在流程页处理了需求 {req_id} 的返工关卡 {}（目标任务 {}「{}」）：选择「{}」（o1）。已授权由原负责成员「{orig_name}」再执行一次返工（--rework-of {}）。",
                            row.id, tip.code, tip.title, matched.label, tip.code
                        )
                    } else {
                        format!(
                            "用户在流程页处理了需求 {req_id} 的返工关卡 {}（目标任务 {}「{}」）：选择「{}」（{}）。该返工链已暂停并保留现场，在用户要求恢复前请勿继续分派该链任务。",
                            row.id, tip.code, tip.title, matched.label, matched.id
                        )
                    };
                    if let Some(c) = comment.as_deref() {
                        notice.push_str(&format!("\n补充意见：{c}"));
                    }
                    (comment, None, Some(notice))
                }
            }
        };

        // 整理所有直接影響的目標（team_wait_targets + 尚未移除的 wait:D -> X 依賴），放進給統籌的通知。
        let mut direct_targets = row.targets.clone();
        let mut seen_targets: HashSet<String> = direct_targets
            .iter()
            .map(|r| r.to_ascii_uppercase())
            .collect();
        let deps = read_dependencies(&tx, team_id, false).map_err(WaitHttpError::internal)?;
        let self_ref = format!("wait:{}", row.id);
        for dep in &deps {
            if dep.before_ref.eq_ignore_ascii_case(&self_ref)
                && seen_targets.insert(dep.after_ref.to_ascii_uppercase())
            {
                direct_targets.push(dep.after_ref.clone());
            }
        }

        let resolution = WaitResolution {
            option_id: matched.id.clone(),
            label: matched.label.clone(),
            via: "page".to_string(),
            comment,
            member_id: resolved_member_id,
        };
        let resolution_json =
            serde_json::to_string(&resolution).map_err(|e| WaitHttpError::internal(e.into()))?;
        row.state = "resolved".to_string();
        row.resolution = Some(resolution);
        row.revision += 1;
        row.updated_at = now_ms;
        row.resolved_at = Some(now_ms);
        row.resolved_by = Some("page".to_string());

        tx.execute(
            "UPDATE team_waits
             SET state = 'resolved', resolution_json = ?1, revision = ?2,
                 updated_at = ?3, resolved_at = ?3, resolved_by = 'page'
             WHERE team_id = ?4 AND id = ?5",
            params![
                resolution_json,
                row.revision as i64,
                now_ms as i64,
                team_id,
                row.id,
            ],
        )
        .map_err(|e| WaitHttpError::internal(e.into()))?;

        bump_revision();
        let flow_revision = revision();
        let reply = json!({
            "ok": true,
            "wait": wait_state_json(&row),
            "flowRevision": flow_revision,
        });
        let reply_json =
            serde_json::to_string(&reply).map_err(|e| WaitHttpError::internal(e.into()))?;
        tx.execute(
            "INSERT INTO team_wait_requests (team_id, request_id, fingerprint, response, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![team_id, request_id, fingerprint, reply_json, now_ms as i64],
        )
        .map_err(|e| WaitHttpError::internal(e.into()))?;
        tx.commit().map_err(|e| WaitHttpError::internal(e.into()))?;

        let summary = if let Some(gate_notice) = gate_notice {
            gate_notice
        } else {
            let mut s = format!(
                "用户在流程页处理了共同等待 {}「{}」：选择「{}」（{}）。",
                row.id, row.question, matched.label, matched.id
            );
            if !direct_targets.is_empty() {
                s.push_str(&format!("\n直接影响：{}", direct_targets.join("、")));
            }
            s
        };
        (reply, summary)
    };

    // 4. 通知統籌（沿用既有通知管線；不送給成員、不改任務狀態）。
    queue_notice(
        &state.store,
        &team,
        &leader_member,
        Notice::wait_resolved(&leader_member, notice_summary),
    );

    Ok(reply)
}

/// `POST /api/v1/teams/{id}/waits/{wid}/resolve`
pub(super) async fn resolve_http(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((id, wid)): Path<(String, String)>,
    Json(req): Json<ResolveWaitRequest>,
) -> Response {
    let result = tokio::task::spawn_blocking(move || {
        resolve_wait_sync(&state, &credential, &id, &wid, &req)
    })
    .await;
    match result {
        Ok(Ok(body)) => (StatusCode::OK, Json(body)).into_response(),
        Ok(Err(err)) => err.into_response(),
        Err(err) => WaitHttpError::simple(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("处理共同等待失败：{err}"),
        )
        .into_response(),
    }
}
