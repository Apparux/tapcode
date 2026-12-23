//! 共同等待記錄與處理接口（協議）。
//!
//! - 一項需要使用者決定的事項同時阻塞多項跨需求工作時，統籌用 `team wait open` 記下問題、選項與直接影響範圍。
//! - 使用者在流程頁選好後經 `POST /api/v1/teams/{id}/waits/{wid}/resolve` 提交：只記下結果、更新版本並通知統籌，
//!   絕不直接送給成員、也不自動改任務狀態；使用者已在對話裡口頭回答時，統籌用 `team wait resolve` 補記。

use axum::response::{IntoResponse, Response};
use sha2::{Digest, Sha256};

use super::dashboard::{next_prefixed_id, parse_prefixed_number};
use super::flow_records::{
    ensure_active_team, read_dependencies, require_leader, split_ref, str_field, RefIndex, RefKind,
};
use super::*;

/// 問題最多幾個字。
const QUESTION_MAX_CHARS: usize = 200;
/// 補充說明最多幾個字。
const DETAIL_MAX_CHARS: usize = 1000;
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
                state, resolution_json, revision, created_at, updated_at, resolved_at, resolved_by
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
    json!({
        "id": format!("wait:{}", row.id),
        "waitId": row.id,
        "kind": row.kind,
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
    })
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
                targets,
            };
            (row, false)
        }
        "cancel" => {
            let hint = str_field(req, "id").context("请指定共同等待编号（--id）")?;
            let mut row = find_wait(&waits, hint)
                .cloned()
                .with_context(|| format!("找不到共同等待 {hint}"))?;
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

// ───────────────────────────── 命令（命令列端） ─────────────────────────────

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
    let signature = json!([wid_norm, option_id.to_ascii_lowercase(), req.revision]);
    let sig_bytes =
        serde_json::to_vec(&signature).map_err(|e| WaitHttpError::internal(e.into()))?;
    let fingerprint = format!("{:x}", Sha256::digest(&sig_bytes));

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

        let mut summary = format!(
            "用户在流程页处理了共同等待 {}「{}」：选择「{}」（{}）。",
            row.id, row.question, matched.label, matched.id
        );
        if !direct_targets.is_empty() {
            summary.push_str(&format!("\n直接影响：{}", direct_targets.join("、")));
        }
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
