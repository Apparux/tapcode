//! 團隊面板資料模型與協調命令：記錄「需求 › 批次 › 任務」層級、返工來源與任務審查結果。

use super::*;

const TITLE_MAX_CHARS: usize = 200;
const REPORT_PATH_MAX_CHARS: usize = 1024;
const REVIEW_REASON_MAX_CHARS: usize = 200;
const COMMIT_MIN_CHARS: usize = 7;
const COMMIT_MAX_CHARS: usize = 64;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamRequirement {
    pub id: String,
    pub team_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quote: Option<String>,
    pub status: String,
    pub created_at: u64,
    pub updated_at: u64,
    pub finished_at: Option<u64>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub plan_required: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamBatch {
    pub id: String,
    pub team_id: String,
    pub requirement_id: Option<String>,
    pub title: String,
    pub status: String,
    pub merged_commit: Option<String>,
    pub started_at: u64,
    pub updated_at: u64,
    pub ended_at: Option<u64>,
    /// 最近一次改成整合中的時刻（毫秒）：從其他狀態轉成 integrating 時寫入；已是整合中時改標題、需求不動它（`updated_at`
    /// 會跟著改，頁面照它認不出這批的驗證）；轉回 running 時清空（回到開發，之後再整合時重新記）；合入、取消時保留。
    /// 加這個欄位之前的批次沒有，頁面照開始時間退回舊的判斷。
    #[serde(default)]
    pub integrating_at: Option<u64>,
    /// 第幾次轉入整合中：從其他狀態轉成 integrating 時加 1，與 `integrating_at` 同一次寫入；
    /// 轉回 running、合入、取消不變。加這個欄位之前的批次是 0（不回填），0 時摘要不帶這個欄位。
    #[serde(default, skip_serializing_if = "round_is_zero")]
    pub integration_round: u64,
}

fn round_is_zero(round: &u64) -> bool {
    *round == 0
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskReviewResult {
    pub id: String,
    pub must: u64,
    pub should: u64,
    pub optional: u64,
    pub verdict: String,
    pub report_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub created_at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct TaskClassification {
    pub requirement_id: Option<String>,
    pub batch_id: Option<String>,
    pub rework_of: Option<String>,
}

impl TaskClassification {
    pub fn is_empty(&self) -> bool {
        self.requirement_id.is_none() && self.batch_id.is_none() && self.rework_of.is_none()
    }

    pub fn matches_task(&self, task: &TeamTask) -> bool {
        self.requirement_id == task.requirement_id
            && self.batch_id == task.batch_id
            && self.rework_of == task.rework_of
    }
}

/// 推送與團隊列表用的輕量需求摘要：只保留開放中的需求，並省略使用者原話。
pub(super) fn summary_requirements(items: &[TeamRequirement]) -> Vec<TeamRequirement> {
    items
        .iter()
        .filter(|item| item.status == "open")
        .map(|item| {
            let mut copy = item.clone();
            copy.quote = None;
            copy
        })
        .collect()
}

/// 推送與團隊列表用的輕量批次摘要：只保留進行中與整合中的批次。
pub(super) fn summary_batches(items: &[TeamBatch]) -> Vec<TeamBatch> {
    items
        .iter()
        .filter(|item| matches!(item.status.as_str(), "running" | "integrating"))
        .cloned()
        .collect()
}

fn validate_item_title(raw: &str, label: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().count() > TITLE_MAX_CHARS {
        bail!("请输入 1–{TITLE_MAX_CHARS} 字的{label}");
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("{label}不能包含换行");
    }
    Ok(trimmed.to_string())
}

fn normalize_quote(raw: Option<&str>) -> Result<Option<String>> {
    let Some(text) = raw.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    if text.chars().count() > MESSAGE_MAX_CHARS {
        bail!("用户原话最多 {MESSAGE_MAX_CHARS} 字");
    }
    Ok(Some(text.to_string()))
}

fn validate_requirement_status(raw: &str) -> Result<&'static str> {
    match raw.trim() {
        "open" => Ok("open"),
        "done" => Ok("done"),
        "cancelled" => Ok("cancelled"),
        _ => bail!("需求状态只能是 open、done 或 cancelled"),
    }
}

pub(super) fn requirement_status_text(status: &str) -> &str {
    match status {
        "open" => "开放",
        "done" => "已完成",
        "cancelled" => "已取消",
        other => other,
    }
}

fn validate_batch_status(raw: &str) -> Result<&'static str> {
    match raw.trim() {
        "running" => Ok("running"),
        "integrating" => Ok("integrating"),
        "merged" => Ok("merged"),
        "cancelled" => Ok("cancelled"),
        _ => bail!("批次状态只能是 running、integrating、merged 或 cancelled"),
    }
}

pub(super) fn batch_status_text(status: &str) -> &str {
    match status {
        "running" => "进行中",
        "integrating" => "整合中",
        "merged" => "已合入",
        "cancelled" => "已取消",
        other => other,
    }
}

fn validate_merged_commit(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    let len = trimmed.len();
    if !(COMMIT_MIN_CHARS..=COMMIT_MAX_CHARS).contains(&len)
        || !trimmed.bytes().all(|ch| ch.is_ascii_hexdigit())
    {
        bail!("合并提交编号格式有误，请输入 7–64 位十六进制提交编号");
    }
    Ok(trimmed.to_ascii_lowercase())
}

fn validate_verdict(raw: &str) -> Result<&'static str> {
    match raw.trim() {
        "pass" => Ok("pass"),
        "rework" => Ok("rework"),
        _ => bail!("审查结论只能是 pass 或 rework"),
    }
}

pub(super) fn verdict_text(verdict: &str) -> &str {
    match verdict {
        "pass" => "通过",
        "rework" => "需返工",
        other => other,
    }
}

pub(super) fn normalize_report_path(raw: Option<&str>) -> Result<Option<String>> {
    let Some(path) = raw.map(str::trim).filter(|path| !path.is_empty()) else {
        return Ok(None);
    };
    if path.contains('\n') || path.contains('\r') {
        bail!("审查报告路径不能包含换行");
    }
    if path.chars().count() > REPORT_PATH_MAX_CHARS {
        bail!("审查报告路径最多 {REPORT_PATH_MAX_CHARS} 字");
    }
    Ok(Some(path.to_string()))
}

fn has_explicit_timezone(s: &str) -> bool {
    if s.ends_with('Z') || s.ends_with('z') {
        return true;
    }
    if let Some(pos) = s.find(['T', 't', ' ']) {
        let time_part = &s[pos + 1..];
        return time_part.contains('+') || time_part.contains('-');
    }
    false
}

/// 解析選填補登時間：接受毫秒時間戳或帶時區的 ISO 8601 字串（如 `2026-12-08T08:00:00Z`、`2026-12-08T16:00:00+08:00`）。
pub(super) fn parse_timestamp_arg(raw: &str, label: &str) -> Result<u64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("请输入有效的{label}");
    }
    if trimmed.bytes().all(|b| b.is_ascii_digit()) {
        let ms = trimmed
            .parse::<u64>()
            .ok()
            .filter(|v| *v > 0)
            .with_context(|| {
                format!("{label}格式有误，请使用带时区的 ISO 8601 时间或毫秒时间戳")
            })?;
        return Ok(ms);
    }
    if !has_explicit_timezone(trimmed) {
        bail!(
            "{label}缺少时区，请使用带时区的 ISO 8601 时间（如 2026-12-08T08:00:00Z）或毫秒时间戳"
        );
    }
    let ts: jiff::Timestamp = trimmed.parse().map_err(|_| {
        anyhow::anyhow!(
            "{label}格式有误，请使用带时区的 ISO 8601 时间（如 2026-12-08T08:00:00Z）或毫秒时间戳"
        )
    })?;
    let ms = ts.as_millisecond();
    if ms <= 0 {
        bail!("{label}格式有误");
    }
    Ok(ms as u64)
}

fn resolve_optional_time(
    raw: Option<&Value>,
    label: &str,
    team_created_at: u64,
    now_ms: u64,
) -> Result<Option<u64>> {
    let Some(val) = raw else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let ts = if let Some(n) = val.as_u64() {
        if n == 0 {
            bail!("{label}格式有误");
        }
        n
    } else if let Some(s) = val.as_str() {
        parse_timestamp_arg(s, label)?
    } else {
        bail!("{label}格式有误，请使用带时区的 ISO 8601 时间或毫秒时间戳");
    };
    if ts < team_created_at {
        bail!("{label}不能早于团队创建时间");
    }
    if ts > now_ms {
        bail!("{label}不能晚于当前时间");
    }
    Ok(Some(ts))
}

pub(super) fn parse_prefixed_number(raw: &str, prefix: char) -> Option<u64> {
    let mut chars = raw.trim().chars();
    let first = chars.next()?;
    if !first.eq_ignore_ascii_case(&prefix) {
        return None;
    }
    let rest = chars.as_str();
    if rest.is_empty() || !rest.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    rest.parse::<u64>().ok().filter(|n| *n > 0)
}

pub(super) fn next_prefixed_id<S: AsRef<str>>(
    items: impl Iterator<Item = S>,
    prefix: char,
) -> String {
    let max_num = items
        .filter_map(|id| parse_prefixed_number(id.as_ref(), prefix))
        .max()
        .unwrap_or(0);
    format!("{prefix}{}", max_num + 1)
}

pub(super) fn find_requirement<'a>(
    items: &'a [TeamRequirement],
    hint: &str,
) -> Option<&'a TeamRequirement> {
    let trimmed = hint.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(found) = items
        .iter()
        .find(|item| item.id.eq_ignore_ascii_case(trimmed))
    {
        return Some(found);
    }
    let num = parse_prefixed_number(trimmed, 'R')?;
    items
        .iter()
        .find(|item| parse_prefixed_number(&item.id, 'R') == Some(num))
}

pub(super) fn find_batch<'a>(items: &'a [TeamBatch], hint: &str) -> Option<&'a TeamBatch> {
    let trimmed = hint.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(found) = items
        .iter()
        .find(|item| item.id.eq_ignore_ascii_case(trimmed))
    {
        return Some(found);
    }
    let num = parse_prefixed_number(trimmed, 'B')?;
    items
        .iter()
        .find(|item| parse_prefixed_number(&item.id, 'B') == Some(num))
}

#[derive(Clone, Debug)]
struct TaskRefRow {
    id: String,
    code: String,
    rework_of: Option<String>,
    /// 任務建立時間：補登審查的時間不能早於它（面板的「一次通過率」照審查時間取鏈上第一次）。
    created_at: u64,
}

fn read_task_refs(conn: &Connection, team_id: &str) -> Result<Vec<TaskRefRow>> {
    let mut stmt = conn.prepare(
        "SELECT id, code, rework_of, created_at FROM team_tasks WHERE team_id = ?1 ORDER BY rowid ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id], |row| {
            Ok(TaskRefRow {
                id: row.get(0)?,
                code: row.get(1)?,
                rework_of: row.get(2)?,
                created_at: row.get::<_, i64>(3)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn find_task_ref<'a>(tasks: &'a [TaskRefRow], hint: &str) -> Option<&'a TaskRefRow> {
    let trimmed = hint.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(found) = tasks
        .iter()
        .find(|task| task.id == trimmed || task.code.eq_ignore_ascii_case(trimmed))
    {
        return Some(found);
    }
    let num = parse_prefixed_number(trimmed, 'T')?;
    tasks
        .iter()
        .find(|task| parse_prefixed_number(&task.code, 'T') == Some(num))
}

pub fn load_requirements(store: &Store, team_id: &str) -> Result<Vec<TeamRequirement>> {
    let conn = store.0.lock().unwrap();
    read_requirements(&conn, team_id)
}

pub(super) fn read_requirements(conn: &Connection, team_id: &str) -> Result<Vec<TeamRequirement>> {
    read_requirements_where(conn, team_id, "1")
}

/// 只讀開放中的需求（同 [`summary_requirements`] 的條件）。
pub(super) fn read_open_requirements(
    conn: &Connection,
    team_id: &str,
) -> Result<Vec<TeamRequirement>> {
    read_requirements_where(conn, team_id, "status = 'open'")
}

fn read_requirements_where(
    conn: &Connection,
    team_id: &str,
    filter: &str,
) -> Result<Vec<TeamRequirement>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT id, team_id, title, quote, status, created_at, updated_at, finished_at, plan_required
         FROM team_requirements WHERE team_id = ?1 AND {filter} ORDER BY created_at ASC, rowid ASC"
    ))?;
    let rows = stmt
        .query_map(params![team_id], |row| {
            Ok(TeamRequirement {
                id: row.get(0)?,
                team_id: row.get(1)?,
                title: row.get(2)?,
                quote: row.get(3)?,
                status: row.get(4)?,
                created_at: row.get::<_, i64>(5)? as u64,
                updated_at: row.get::<_, i64>(6)? as u64,
                finished_at: row.get::<_, Option<i64>>(7)?.map(|at| at as u64),
                plan_required: row.get::<_, i64>(8).unwrap_or(0) != 0,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub fn load_batches(store: &Store, team_id: &str) -> Result<Vec<TeamBatch>> {
    let conn = store.0.lock().unwrap();
    read_batches(&conn, team_id)
}

pub(super) fn read_batches(conn: &Connection, team_id: &str) -> Result<Vec<TeamBatch>> {
    read_batches_where(conn, team_id, "1")
}

/// 只讀進行中與整合中的批次（同 [`summary_batches`] 的條件）。
pub(super) fn read_open_batches(conn: &Connection, team_id: &str) -> Result<Vec<TeamBatch>> {
    read_batches_where(conn, team_id, "status IN ('running', 'integrating')")
}

fn read_batches_where(conn: &Connection, team_id: &str, filter: &str) -> Result<Vec<TeamBatch>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT id, team_id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at, integrating_at,
                integration_round
         FROM team_batches WHERE team_id = ?1 AND {filter} ORDER BY started_at ASC, rowid ASC"
    ))?;
    let rows = stmt
        .query_map(params![team_id], |row| {
            Ok(TeamBatch {
                id: row.get(0)?,
                team_id: row.get(1)?,
                requirement_id: row.get(2)?,
                title: row.get(3)?,
                status: row.get(4)?,
                merged_commit: row.get(5)?,
                started_at: row.get::<_, i64>(6)? as u64,
                updated_at: row.get::<_, i64>(7)? as u64,
                ended_at: row.get::<_, Option<i64>>(8)?.map(|at| at as u64),
                integrating_at: row.get::<_, Option<i64>>(9)?.map(|at| at as u64),
                integration_round: row.get::<_, i64>(10)?.max(0) as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 單一任務最近的審查結果，與 [`latest_task_reviews`] 取同一筆。
pub(super) fn latest_task_review(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
) -> Result<Option<TaskReviewResult>> {
    let mut stmt = conn.prepare_cached(
        "SELECT id, must_count, should_count, optional_count, verdict, report_path, reason, created_at
         FROM team_task_reviews WHERE team_id = ?1 AND task_id = ?2
         ORDER BY created_at DESC, rowid DESC LIMIT 1",
    )?;
    Ok(stmt
        .query_row(params![team_id, task_id], |row| {
            Ok(TaskReviewResult {
                id: row.get(0)?,
                must: row.get::<_, i64>(1)?.max(0) as u64,
                should: row.get::<_, i64>(2)?.max(0) as u64,
                optional: row.get::<_, i64>(3)?.max(0) as u64,
                verdict: row.get(4)?,
                report_path: row.get(5)?,
                reason: row.get(6)?,
                created_at: row.get::<_, i64>(7)? as u64,
            })
        })
        .optional()?)
}

pub(super) fn latest_task_reviews(
    conn: &Connection,
    team_id: &str,
) -> Result<HashMap<String, TaskReviewResult>> {
    // 按 created_at ASC, rowid ASC 依序覆寫，確保補登較早歷史審查時仍以審查時間最晚的一筆作為最新結果。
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
                created_at: row.get::<_, i64>(8)? as u64,
            },
        ))
    })?;
    let mut latest = HashMap::new();
    for row in rows {
        let (task_id, review) = row?;
        latest.insert(task_id, review);
    }
    Ok(latest)
}

pub fn load_task_reviews(
    store: &Store,
    team_id: &str,
    task_id: &str,
) -> Result<Vec<TaskReviewResult>> {
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare(
        "SELECT id, must_count, should_count, optional_count, verdict, report_path, reason, created_at
         FROM team_task_reviews WHERE team_id = ?1 AND task_id = ?2 ORDER BY created_at ASC, rowid ASC",
    )?;
    let rows = stmt
        .query_map(params![team_id, task_id], |row| {
            Ok(TaskReviewResult {
                id: row.get(0)?,
                must: row.get::<_, i64>(1)?.max(0) as u64,
                should: row.get::<_, i64>(2)?.max(0) as u64,
                optional: row.get::<_, i64>(3)?.max(0) as u64,
                verdict: row.get(4)?,
                report_path: row.get(5)?,
                reason: row.get(6)?,
                created_at: row.get::<_, i64>(7)? as u64,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(super) fn replace_reviewer(
    conn: &Connection,
    team_id: &str,
    old_session_id: &str,
    new_session_id: &str,
) -> Result<()> {
    conn.execute(
        "UPDATE team_task_reviews SET reviewer_session_id = ?1 WHERE team_id = ?2 AND reviewer_session_id = ?3",
        params![new_session_id, team_id, old_session_id],
    )?;
    Ok(())
}

pub(super) fn resolve_assign_classification(
    conn: &Connection,
    team_id: &str,
    requirement: Option<&str>,
    batch: Option<&str>,
    rework_of: Option<&str>,
) -> Result<TaskClassification> {
    let requirement_id = match requirement.map(str::trim).filter(|s| !s.is_empty()) {
        Some(hint) => {
            let reqs = read_requirements(conn, team_id)?;
            let found =
                find_requirement(&reqs, hint).with_context(|| format!("找不到需求 {hint}"))?;
            Some(found.id.clone())
        }
        None => None,
    };
    let batch_id = match batch.map(str::trim).filter(|s| !s.is_empty()) {
        Some(hint) => {
            let batches = read_batches(conn, team_id)?;
            let found = find_batch(&batches, hint).with_context(|| format!("找不到批次 {hint}"))?;
            Some(found.id.clone())
        }
        None => None,
    };
    let rework_code = match rework_of.map(str::trim).filter(|s| !s.is_empty()) {
        Some(hint) => {
            let refs = read_task_refs(conn, team_id)?;
            let found =
                find_task_ref(&refs, hint).with_context(|| format!("找不到返工来源任务 {hint}"))?;
            Some(found.code.clone())
        }
        None => None,
    };
    Ok(TaskClassification {
        requirement_id,
        batch_id,
        rework_of: rework_code,
    })
}

fn check_no_rework_cycle(tasks: &[TaskRefRow], target_code: &str, source_code: &str) -> Result<()> {
    if target_code.eq_ignore_ascii_case(source_code) {
        bail!("返工来源不能是任务自身");
    }
    let mut visited = HashSet::new();
    visited.insert(target_code.to_ascii_uppercase());
    let mut cursor = Some(source_code);
    while let Some(code) = cursor {
        let key = code.to_ascii_uppercase();
        if !visited.insert(key) {
            bail!("返工来源不能形成循环");
        }
        cursor = tasks
            .iter()
            .find(|task| task.code.eq_ignore_ascii_case(code))
            .and_then(|task| task.rework_of.as_deref());
    }
    Ok(())
}

fn require_leader(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    denied: &'static str,
) -> Result<leadership::Route> {
    leadership::require_effective_caller(&store.0.lock().unwrap(), &team.id, &me.session_id)
        .context(denied)
}

fn ensure_active_team(store: &Store, team_id: &str) -> Result<TeamRecord> {
    load_team(store, team_id)?
        .filter(|team| team.status != "archived")
        .context("团队不存在或已归档")
}

/// 需求改了狀態時在同一個交易寫 `requirement_update` 事件；只改標題、原話、時間時不寫。
fn insert_requirement_update(
    tx: &Connection,
    route: &leadership::Route,
    from: &str,
    current: &TeamRequirement,
) -> Result<()> {
    let text = format!(
        "需求 {}「{}」：{} → {}",
        current.id,
        current.title,
        requirement_status_text(from),
        requirement_status_text(&current.status)
    );
    insert_event(
        tx,
        &current.team_id,
        "requirement_update",
        Some(&route.session_id),
        None,
        json!({
            "requirementId": current.id,
            "title": current.title,
            "from": from,
            "to": current.status,
            "finishedAt": current.finished_at,
            "text": text,
        }),
    )?;
    Ok(())
}

/// 批次改了狀態時在同一個交易寫 `batch_update` 事件；只改標題、需求、時間、合入提交時不寫。
fn insert_batch_update(
    tx: &Connection,
    route: &leadership::Route,
    from: &str,
    current: &TeamBatch,
) -> Result<()> {
    let mut text = format!(
        "批次 {}「{}」：{} → {}",
        current.id,
        current.title,
        batch_status_text(from),
        batch_status_text(&current.status)
    );
    if let Some(commit) = current.merged_commit.as_deref() {
        let short: String = commit.chars().take(COMMIT_MIN_CHARS).collect();
        text.push_str(&format!("（{short}）"));
    }
    insert_event(
        tx,
        &current.team_id,
        "batch_update",
        Some(&route.session_id),
        None,
        json!({
            "batchId": current.id,
            "requirementId": current.requirement_id,
            "title": current.title,
            "from": from,
            "to": current.status,
            "mergedCommit": current.merged_commit,
            "integrationRound": current.integration_round,
            "text": text,
        }),
    )?;
    Ok(())
}

pub(super) fn ipc_requirement(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以管理需求")?;
    let action = req
        .get("action")
        .and_then(Value::as_str)
        .context("缺少 requirement 子命令")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    let active_team = ensure_active_team(store, &team.id)?;

    match action {
        "add" => {
            let title = validate_item_title(
                req.get("title").and_then(Value::as_str).unwrap_or_default(),
                "需求标题",
            )?;
            let quote = normalize_quote(req.get("quote").and_then(Value::as_str))?;
            let now_ms = now();
            let custom_created = resolve_optional_time(
                req.get("createdAt"),
                "需求创建时间",
                active_team.created_at,
                now_ms,
            )?;
            let mut conn = store.0.lock().unwrap();
            let tx = conn.transaction()?;
            route.require(&tx)?;
            let existing = read_requirements(&tx, &team.id)?;
            // 防重複：一般新增看 60 秒（`DEDUP_WINDOW_MS`）內的開放項；補登（帶 --created-at）時標題、原話與時間完全相同就是同一筆
            // （逾時後重跑同一條命令），不設時窗、不看狀態，回傳既有的那一筆。
            let dup = existing.iter().rev().find(|item| {
                item.title == title
                    && item.quote == quote
                    && match custom_created {
                        Some(at) => item.created_at == at,
                        None => {
                            item.status == "open"
                                && now_ms.saturating_sub(item.created_at) <= DEDUP_WINDOW_MS
                        }
                    }
            });
            if let Some(dup) = dup {
                return Ok(json!({ "ok": true, "requirement": dup, "repeated": true }));
            }
            let id = next_prefixed_id(existing.iter().map(|item| &item.id), 'R');
            let created_at = custom_created.unwrap_or(now_ms);
            let record = TeamRequirement {
                id: id.clone(),
                team_id: team.id.clone(),
                title,
                quote,
                status: "open".to_string(),
                created_at,
                updated_at: now_ms,
                finished_at: None,
                plan_required: active_team.require_plan_approval,
            };
            tx.execute(
                "INSERT INTO team_requirements (team_id, id, title, quote, status, created_at, updated_at, finished_at, plan_required)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    record.team_id,
                    record.id,
                    record.title,
                    record.quote,
                    record.status,
                    record.created_at as i64,
                    record.updated_at as i64,
                    record.finished_at.map(|v| v as i64),
                    i64::from(record.plan_required),
                ],
            )?;
            tx.commit()?;
            drop(conn);
            bump_revision();
            Ok(json!({ "ok": true, "requirement": record }))
        }
        "set" => {
            let raw_id = req
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("请指定需求编号")?;
            let status_arg = req
                .get("status")
                .and_then(Value::as_str)
                .map(validate_requirement_status)
                .transpose()?;
            let title_arg = req
                .get("title")
                .and_then(Value::as_str)
                .map(|t| validate_item_title(t, "需求标题"))
                .transpose()?;
            let quote_field = req.get("quote").filter(|v| !v.is_null());
            let quote_arg = match quote_field {
                Some(v) => {
                    let s = v.as_str().context("用户原话格式有误")?;
                    Some(normalize_quote(Some(s))?)
                }
                None => None,
            };
            let now_ms = now();
            let custom_created = resolve_optional_time(
                req.get("createdAt"),
                "需求创建时间",
                active_team.created_at,
                now_ms,
            )?;
            let custom_finished = resolve_optional_time(
                req.get("finishedAt"),
                "需求完成时间",
                active_team.created_at,
                now_ms,
            )?;
            if status_arg.is_none()
                && title_arg.is_none()
                && quote_arg.is_none()
                && custom_created.is_none()
                && custom_finished.is_none()
            {
                bail!("请至少指定状态、标题、原话或时间中的一项");
            }
            let mut conn = store.0.lock().unwrap();
            let tx = conn.transaction()?;
            route.require(&tx)?;
            let existing = read_requirements(&tx, &team.id)?;
            let mut current = find_requirement(&existing, raw_id)
                .cloned()
                .with_context(|| format!("找不到需求 {raw_id}"))?;
            let next_status = status_arg.unwrap_or(current.status.as_str());
            if next_status == "open" && custom_finished.is_some() {
                bail!("开放中的需求不能设置完成时间");
            }
            let next_created = custom_created.unwrap_or(current.created_at);
            let finished_at = match next_status {
                "open" => None,
                "done" | "cancelled" => {
                    if let Some(fin) = custom_finished {
                        Some(fin)
                    } else if current.status == next_status && current.finished_at.is_some() {
                        current.finished_at
                    } else {
                        Some(now_ms)
                    }
                }
                _ => None,
            };
            if let Some(fin) = finished_at {
                if fin < next_created {
                    bail!("需求完成时间不能早于创建时间");
                }
            }
            if let Some(new_title) = title_arg {
                current.title = new_title;
            }
            if let Some(new_quote) = quote_arg {
                current.quote = new_quote;
            }
            let previous_status = current.status.clone();
            current.status = next_status.to_string();
            current.created_at = next_created;
            current.updated_at = now_ms;
            current.finished_at = finished_at;
            tx.execute(
                "UPDATE team_requirements SET title = ?1, quote = ?2, status = ?3, created_at = ?4, updated_at = ?5, finished_at = ?6
                 WHERE team_id = ?7 AND id = ?8",
                params![
                    current.title,
                    current.quote,
                    current.status,
                    current.created_at as i64,
                    current.updated_at as i64,
                    current.finished_at.map(|v| v as i64),
                    team.id,
                    current.id,
                ],
            )?;
            if previous_status != current.status {
                insert_requirement_update(&tx, &route, &previous_status, &current)?;
            }
            tx.commit()?;
            drop(conn);
            bump_revision();
            Ok(json!({ "ok": true, "requirement": current }))
        }
        other => bail!("未知的 requirement 子命令：{other}"),
    }
}

pub(super) fn ipc_batch(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以管理批次")?;
    let action = req
        .get("action")
        .and_then(Value::as_str)
        .context("缺少 batch 子命令")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    let active_team = ensure_active_team(store, &team.id)?;

    match action {
        "open" => {
            let title = validate_item_title(
                req.get("title").and_then(Value::as_str).unwrap_or_default(),
                "批次标题",
            )?;
            let raw_req = req
                .get("requirement")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let now_ms = now();
            let custom_started = resolve_optional_time(
                req.get("startedAt"),
                "批次开始时间",
                active_team.created_at,
                now_ms,
            )?;
            let mut conn = store.0.lock().unwrap();
            let tx = conn.transaction()?;
            route.require(&tx)?;
            let requirement_id = match raw_req {
                Some(hint) => {
                    let reqs = read_requirements(&tx, &team.id)?;
                    let found = find_requirement(&reqs, hint)
                        .with_context(|| format!("找不到需求 {hint}"))?;
                    Some(found.id.clone())
                }
                None => None,
            };
            let existing = read_batches(&tx, &team.id)?;
            // 防重複：一般開啟看 60 秒（`DEDUP_WINDOW_MS`）內仍在進行、同一需求下標題相同的批次；補登（帶 --started-at）時標題、所屬需求與開始時間完全相同就是同一筆。
            let dup = existing.iter().rev().find(|item| {
                item.title == title
                    && item.requirement_id == requirement_id
                    && match custom_started {
                        Some(at) => item.started_at == at,
                        None => {
                            item.status == "running"
                                && now_ms.saturating_sub(item.started_at) <= DEDUP_WINDOW_MS
                        }
                    }
            });
            if let Some(dup) = dup {
                return Ok(json!({ "ok": true, "batch": dup, "repeated": true }));
            }
            let id = next_prefixed_id(existing.iter().map(|item| &item.id), 'B');
            let started_at = custom_started.unwrap_or(now_ms);
            let record = TeamBatch {
                id: id.clone(),
                team_id: team.id.clone(),
                requirement_id,
                title,
                status: "running".to_string(),
                merged_commit: None,
                started_at,
                updated_at: now_ms,
                ended_at: None,
                integrating_at: None,
                integration_round: 0,
            };
            tx.execute(
                "INSERT INTO team_batches (team_id, id, requirement_id, title, status, merged_commit, started_at, updated_at, ended_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    record.team_id,
                    record.id,
                    record.requirement_id,
                    record.title,
                    record.status,
                    record.merged_commit,
                    record.started_at as i64,
                    record.updated_at as i64,
                    record.ended_at.map(|v| v as i64),
                ],
            )?;
            tx.commit()?;
            drop(conn);
            bump_revision();
            Ok(json!({ "ok": true, "batch": record }))
        }
        "set" => {
            let raw_id = req
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .context("请指定批次编号")?;
            let status_arg = req
                .get("status")
                .and_then(Value::as_str)
                .map(validate_batch_status)
                .transpose()?;
            let title_arg = req
                .get("title")
                .and_then(Value::as_str)
                .map(|t| validate_item_title(t, "批次标题"))
                .transpose()?;
            let req_field = req.get("requirement").filter(|v| !v.is_null());
            let raw_merged = req.get("merged").and_then(Value::as_str);
            let parsed_merged = match raw_merged {
                Some(commit) => Some(validate_merged_commit(commit)?),
                None => None,
            };
            let now_ms = now();
            let custom_started = resolve_optional_time(
                req.get("startedAt"),
                "批次开始时间",
                active_team.created_at,
                now_ms,
            )?;
            let custom_ended = resolve_optional_time(
                req.get("endedAt"),
                "批次结束时间",
                active_team.created_at,
                now_ms,
            )?;
            if status_arg.is_none()
                && title_arg.is_none()
                && req_field.is_none()
                && parsed_merged.is_none()
                && custom_started.is_none()
                && custom_ended.is_none()
            {
                bail!("请至少指定状态、提交编号、需求、标题或时间中的一项");
            }

            let mut conn = store.0.lock().unwrap();
            let tx = conn.transaction()?;
            route.require(&tx)?;
            let existing = read_batches(&tx, &team.id)?;
            let mut current = find_batch(&existing, raw_id)
                .cloned()
                .with_context(|| format!("找不到批次 {raw_id}"))?;

            let next_status = status_arg.unwrap_or(current.status.as_str());
            if next_status != "merged" && parsed_merged.is_some() {
                bail!("只有将批次状态设为 merged 时才能指定 --merged 提交编号");
            }
            if matches!(next_status, "running" | "integrating") && custom_ended.is_some() {
                bail!("未结束的批次不能设置结束时间");
            }
            if let Some(rf) = req_field {
                let raw_req = rf.as_str().context("需求编号格式有误")?.trim();
                if raw_req.is_empty() {
                    current.requirement_id = None;
                } else {
                    let reqs = read_requirements(&tx, &team.id)?;
                    let found = find_requirement(&reqs, raw_req)
                        .with_context(|| format!("找不到需求 {raw_req}"))?;
                    current.requirement_id = Some(found.id.clone());
                }
            }
            if let Some(new_title) = title_arg {
                current.title = new_title;
            }
            let next_started = custom_started.unwrap_or(current.started_at);
            let (ended_at, merged_commit) = match next_status {
                "running" | "integrating" => (None, None),
                "merged" => {
                    let ended = if let Some(end) = custom_ended {
                        Some(end)
                    } else if current.status == "merged" && current.ended_at.is_some() {
                        current.ended_at
                    } else {
                        Some(now_ms)
                    };
                    let commit = parsed_merged.or_else(|| current.merged_commit.clone());
                    (ended, commit)
                }
                "cancelled" => {
                    let ended = if let Some(end) = custom_ended {
                        Some(end)
                    } else if current.status == "cancelled" && current.ended_at.is_some() {
                        current.ended_at
                    } else {
                        Some(now_ms)
                    };
                    (ended, None)
                }
                _ => (None, None),
            };
            if let Some(end) = ended_at {
                if end < next_started {
                    bail!("批次结束时间不能早于开始时间");
                }
            }
            // 整合中的時刻：轉成整合中時記下現在；已是整合中（改標題、需求）照舊；轉回開發中清空；合入、取消保留。
            current.integrating_at = match next_status {
                "integrating" if current.status != "integrating" => Some(now_ms),
                "integrating" => current.integrating_at,
                "running" => None,
                _ => current.integrating_at,
            };
            // 輪次與整合中的時刻同一處寫：每次從其他狀態轉入整合中是新的一輪。
            if next_status == "integrating" && current.status != "integrating" {
                current.integration_round += 1;
            }
            let previous_status = current.status.clone();
            // 改需求會改變沒有自己需求的任務歸屬：改了之後成環就拒絕。
            if req_field.is_some() {
                super::flow_records::check_batch_requirement(
                    &tx,
                    &team.id,
                    &current.id,
                    current.requirement_id.as_deref(),
                )?;
            }
            current.status = next_status.to_string();
            current.started_at = next_started;
            current.updated_at = now_ms;
            current.ended_at = ended_at;
            current.merged_commit = merged_commit;
            tx.execute(
                "UPDATE team_batches SET requirement_id = ?1, title = ?2, status = ?3, merged_commit = ?4, started_at = ?5, updated_at = ?6, ended_at = ?7, integrating_at = ?8,
                        integration_round = ?9
                 WHERE team_id = ?10 AND id = ?11",
                params![
                    current.requirement_id,
                    current.title,
                    current.status,
                    current.merged_commit,
                    current.started_at as i64,
                    current.updated_at as i64,
                    current.ended_at.map(|v| v as i64),
                    current.integrating_at.map(|v| v as i64),
                    current.integration_round as i64,
                    team.id,
                    current.id,
                ],
            )?;
            if previous_status != current.status {
                insert_batch_update(&tx, &route, &previous_status, &current)?;
            }
            tx.commit()?;
            drop(conn);
            bump_revision();
            Ok(json!({ "ok": true, "batch": current }))
        }
        other => bail!("未知的 batch 子命令：{other}"),
    }
}

pub(super) fn ipc_task(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以更新任务归类")?;
    let action = req
        .get("action")
        .and_then(Value::as_str)
        .context("缺少 task 子命令")?;
    if action != "set" {
        bail!("未知的 task 子命令：{action}");
    }
    let raw_task = req
        .get("task")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .context("请指定任务编号")?;
    let req_arg = req.get("requirement").and_then(Value::as_str);
    let batch_arg = req.get("batch").and_then(Value::as_str);
    let rework_arg = req.get("reworkOf").and_then(Value::as_str);
    let stage_arg = req.get("stage").and_then(Value::as_str);
    let stage_name_arg = req.get("stageName").and_then(Value::as_str);
    let review_of_arg = req.get("reviewOf").and_then(Value::as_str);
    let next_arg = req
        .get("next")
        .or_else(|| req.get("nextHint"))
        .and_then(Value::as_str);
    if req_arg.is_none()
        && batch_arg.is_none()
        && rework_arg.is_none()
        && stage_arg.is_none()
        && stage_name_arg.is_none()
        && review_of_arg.is_none()
        && next_arg.is_none()
    {
        bail!("请至少指定 --requirement、--batch、--rework-of、--stage、--stage-name、--review-of 或 --next 中的一项");
    }

    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    ensure_active_team(store, &team.id)?;
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let refs = read_task_refs(&tx, &team.id)?;
    let target_ref = find_task_ref(&refs, raw_task)
        .cloned()
        .with_context(|| format!("找不到任务 {raw_task}"))?;

    let (
        mut next_req,
        mut next_batch,
        mut next_rework,
        current_stage,
        current_stage_name,
        current_review_of,
        current_next_hint,
    ): (
        Option<String>,
        Option<String>,
        Option<String>,
        Option<String>,
        Option<String>,
        Option<String>,
        Option<String>,
    ) = tx.query_row(
        "SELECT requirement_id, batch_id, rework_of, stage, stage_name, review_of, next_hint FROM team_tasks WHERE team_id = ?1 AND id = ?2",
        params![team.id, target_ref.id],
        |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
                row.get(6)?,
            ))
        },
    )?;
    // 階段與原名（流程頁用，teams/flow_records.rs）：`--stage ""` 清除。
    let (mut next_stage, next_stage_name) = super::flow_records::task_set_stage(
        (current_stage.clone(), current_stage_name.clone()),
        stage_arg,
        stage_name_arg,
    )?
    .unwrap_or((current_stage, current_stage_name));
    let next_review_of = super::flow_records::task_set_review_of(
        &tx,
        &team.id,
        &target_ref.id,
        &target_ref.code,
        review_of_arg,
    )?
    .unwrap_or(current_review_of);
    let next_hint =
        super::flow_records::parse_next_hint(next_arg, true)?.unwrap_or(current_next_hint);
    if next_review_of.is_some() {
        match next_stage.as_deref() {
            Some(other) if other != "review" => bail!(
                "指定了 --review-of 的审查任务阶段只能是审查（review），不能是{}",
                super::flow_records::stage_label(other)
            ),
            None => next_stage = Some("review".to_string()),
            _ => {}
        }
    }

    if let Some(raw_req) = req_arg {
        let trimmed = raw_req.trim();
        if trimmed.is_empty() {
            next_req = None;
        } else {
            let reqs = read_requirements(&tx, &team.id)?;
            let found = find_requirement(&reqs, trimmed)
                .with_context(|| format!("找不到需求 {trimmed}"))?;
            next_req = Some(found.id.clone());
        }
    }
    if let Some(raw_batch) = batch_arg {
        let trimmed = raw_batch.trim();
        if trimmed.is_empty() {
            next_batch = None;
        } else {
            let batches = read_batches(&tx, &team.id)?;
            let found =
                find_batch(&batches, trimmed).with_context(|| format!("找不到批次 {trimmed}"))?;
            next_batch = Some(found.id.clone());
        }
    }
    if let Some(raw_rework) = rework_arg {
        let trimmed = raw_rework.trim();
        if trimmed.is_empty() {
            next_rework = None;
        } else {
            let source = find_task_ref(&refs, trimmed)
                .with_context(|| format!("找不到返工来源任务 {trimmed}"))?;
            if source.id == target_ref.id {
                bail!("返工来源不能是任务自身");
            }
            check_no_rework_cycle(&refs, &target_ref.code, &source.code)?;
            next_rework = Some(source.code.clone());
        }
    }
    // 返工來源、需求、批次決定任務在依賴圖上的隱含等待：改了之後成環就拒絕。
    super::flow_records::check_task_reassign(
        &tx,
        &team.id,
        &target_ref.id,
        next_req.as_deref(),
        next_batch.as_deref(),
        next_rework.as_deref(),
        super::flow_records::Caller::Command,
    )?;
    // 補登歸類不更動 updated_at，避免影響前端對缺少 finished_at 歷史任務的耗時計算。
    tx.execute(
        "UPDATE team_tasks SET requirement_id = ?1, batch_id = ?2, rework_of = ?3, stage = ?4, stage_name = ?5, review_of = ?6, next_hint = ?7
         WHERE team_id = ?8 AND id = ?9",
        params![
            next_req,
            next_batch,
            next_rework,
            next_stage,
            next_stage_name,
            next_review_of,
            next_hint,
            team.id,
            target_ref.id
        ],
    )?;
    tx.commit()?;
    drop(conn);
    bump_revision();
    Ok(json!({
        "ok": true,
        "task": {
            "id": target_ref.id,
            "code": target_ref.code,
            "requirementId": next_req,
            "batchId": next_batch,
            "reworkOf": next_rework,
            "stage": next_stage,
            "stageName": next_stage_name,
            "reviewOf": next_review_of,
            "next": next_hint,
        }
    }))
}

/// 查詢指定任務最近一筆含非空報告路徑的審查記錄。
pub(super) fn latest_review_report_path(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
) -> Result<Option<String>> {
    let path = conn
        .query_row(
            "SELECT report_path
             FROM team_task_reviews
             WHERE team_id = ?1 AND task_id = ?2
               AND report_path IS NOT NULL AND TRIM(report_path) != ''
             ORDER BY created_at DESC, rowid DESC
             LIMIT 1",
            params![team_id, task_id],
            |row| row.get::<_, String>(0),
        )
        .optional()?;
    Ok(path)
}

/// 檢查指定任務是否已登記過同一份審查報告的審查結果。
pub(super) fn has_review_for_report(
    conn: &Connection,
    team_id: &str,
    task_id: &str,
    report_path: &str,
) -> Result<bool> {
    let found: Option<i64> = conn
        .query_row(
            "SELECT 1
             FROM team_task_reviews
             WHERE team_id = ?1 AND task_id = ?2 AND report_path = ?3
             LIMIT 1",
            params![team_id, task_id, report_path],
            |row| row.get(0),
        )
        .optional()?;
    Ok(found.is_some())
}

fn normalize_review_reason(raw: Option<&str>) -> Result<Option<String>> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.contains('\0') {
        bail!("审查原因格式有误");
    }
    if trimmed.chars().count() > REVIEW_REASON_MAX_CHARS {
        bail!("审查原因最多 {REVIEW_REASON_MAX_CHARS} 字");
    }
    Ok(Some(trimmed.to_string()))
}

/// 在既有交易內寫入審查結果並套用防重複規則；回傳 `(review, repeated)`。
#[allow(clippy::too_many_arguments)]
pub(super) fn record_review_in_tx(
    tx: &Connection,
    team_id: &str,
    task_id: &str,
    reviewer_session_id: &str,
    must: u64,
    should: u64,
    optional: u64,
    verdict: &str,
    report_path: Option<String>,
    reason: Option<String>,
    custom_at: Option<u64>,
    now_ms: u64,
) -> Result<(TaskReviewResult, bool)> {
    // 防重複：一般記錄看 60 秒（`DEDUP_WINDOW_MS`）內最近的一筆；補登（帶 --at）時內容與時間完全相同就是同一筆，不設時窗。
    // 「最近」照審查時間，不照寫入順序：補登較早的一筆之後，剛才那一筆的重試照樣擋得住。
    let existing_dup: Option<TaskReviewResult> = tx
        .query_row(
            "SELECT id, must_count, should_count, optional_count, verdict, report_path, reason, created_at
             FROM team_task_reviews
             WHERE team_id = ?1 AND task_id = ?2 AND reviewer_session_id = ?3
               AND must_count = ?4 AND should_count = ?5 AND optional_count = ?6
               AND verdict = ?7 AND IFNULL(report_path, '') = ?8
               AND IFNULL(reason, '') = ?9
               AND (?10 IS NULL OR created_at = ?10)
             ORDER BY created_at DESC, rowid DESC LIMIT 1",
            params![
                team_id,
                task_id,
                reviewer_session_id,
                must as i64,
                should as i64,
                optional as i64,
                verdict,
                report_path.as_deref().unwrap_or(""),
                reason.as_deref().unwrap_or(""),
                custom_at.map(|at| at as i64),
            ],
            |row| {
                Ok(TaskReviewResult {
                    id: row.get(0)?,
                    must: row.get::<_, i64>(1)?.max(0) as u64,
                    should: row.get::<_, i64>(2)?.max(0) as u64,
                    optional: row.get::<_, i64>(3)?.max(0) as u64,
                    verdict: row.get(4)?,
                    report_path: row.get(5)?,
                    reason: row.get(6)?,
                    created_at: row.get::<_, i64>(7)? as u64,
                })
            },
        )
        .optional()?;
    if let Some(dup) = existing_dup
        .filter(|r| custom_at.is_some() || now_ms.saturating_sub(r.created_at) <= DEDUP_WINDOW_MS)
    {
        return Ok((dup, true));
    }

    let at = custom_at.unwrap_or(now_ms);
    let review = TaskReviewResult {
        id: Uuid::new_v4().to_string(),
        must,
        should,
        optional,
        verdict: verdict.to_string(),
        report_path,
        reason,
        created_at: at,
    };
    tx.execute(
        "INSERT INTO team_task_reviews (id, team_id, task_id, reviewer_session_id, must_count, should_count, optional_count, verdict, report_path, reason, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![
            review.id,
            team_id,
            task_id,
            reviewer_session_id,
            review.must as i64,
            review.should as i64,
            review.optional as i64,
            review.verdict,
            review.report_path,
            review.reason,
            review.created_at as i64,
        ],
    )?;
    Ok((review, false))
}

fn parse_optional_review_count(req: &Value, key: &str) -> Result<Option<u64>> {
    let Some(val) = req.get(key) else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let n = val.as_i64().context("必修、应修与可选条数必须是非负整数")?;
    if n < 0 {
        bail!("必修、应修与可选条数不能为负数");
    }
    Ok(Some(n as u64))
}

pub(super) fn ipc_review_result(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let route = require_leader(store, team, me, "只有统筹可以记录审查结果")?;
    let raw_task = req
        .get("task")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .context("请指定任务编号")?;
    let cli_must = parse_optional_review_count(req, "must")?;
    let cli_should = parse_optional_review_count(req, "should")?;
    let cli_optional = parse_optional_review_count(req, "optional")?;
    let cli_verdict = match req.get("verdict") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.trim().is_empty() => None,
        Some(Value::String(s)) => Some(validate_verdict(s)?),
        Some(_) => bail!("审查结论只能是 pass 或 rework"),
    };
    let report_path = normalize_report_path(req.get("report").and_then(Value::as_str))?;
    let reason = normalize_review_reason(req.get("reason").and_then(Value::as_str))?;

    let needs_report_parse = cli_must.is_none()
        || cli_should.is_none()
        || cli_optional.is_none()
        || cli_verdict.is_none();
    let parsed_from_report = if needs_report_parse {
        if let Some(path) = report_path.as_deref() {
            let project_dir = find_project(store, &team.project_id).ok().map(|p| p.path);
            let full = super::review_report::resolve_report_path(project_dir.as_deref(), path);
            let content = super::review_report::read_report_file(&full)?;
            super::review_report::parse_verdict_line(&content)
        } else {
            None
        }
    } else {
        None
    };

    let missing_hint = "请指定必修、应修与可选条数及审查结论，或在审查报告中写一行「结论：通过；必修 0，应修 0，可选 0」";
    let must = cli_must
        .or_else(|| parsed_from_report.as_ref().map(|p| p.must))
        .context(missing_hint)?;
    let should = cli_should
        .or_else(|| parsed_from_report.as_ref().map(|p| p.should))
        .context(missing_hint)?;
    let optional = cli_optional
        .or_else(|| parsed_from_report.as_ref().map(|p| p.optional))
        .context(missing_hint)?;
    let verdict = cli_verdict
        .or_else(|| parsed_from_report.as_ref().map(|p| p.verdict))
        .context(missing_hint)?;

    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    let active_team = ensure_active_team(store, &team.id)?;
    let now_ms = now();
    let custom_at =
        resolve_optional_time(req.get("at"), "审查时间", active_team.created_at, now_ms)?;
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    route.require(&tx)?;
    let refs = read_task_refs(&tx, &team.id)?;
    let target =
        find_task_ref(&refs, raw_task).with_context(|| format!("找不到任务 {raw_task}"))?;
    // 補登的審查不能早於任務建立：面板的「一次通過率」照審查時間取返工鏈上第一次。
    if let Some(at) = custom_at {
        if at < target.created_at {
            bail!("审查时间不能早于任务 {} 的创建时间", target.code);
        }
    }

    let (review, repeated) = record_review_in_tx(
        &tx,
        &team.id,
        &target.id,
        &me.session_id,
        must,
        should,
        optional,
        verdict,
        report_path,
        reason,
        custom_at,
        now_ms,
    )?;
    if repeated {
        return Ok(json!({
            "ok": true,
            "taskCode": target.code,
            "review": review,
            "repeated": true,
        }));
    }
    let opened_gate = super::flow_waits::sync_rework_gate_after_review(
        &tx,
        &active_team,
        &target.id,
        &me.session_id,
        now_ms,
    )?;
    tx.commit()?;
    drop(conn);
    bump_revision();
    let mut reply = json!({
        "ok": true,
        "taskCode": target.code,
        "review": review,
    });
    if let Some(gate) = opened_gate {
        reply["gate"] = json!({
            "waitId": gate.id,
            "question": gate.question,
            "revision": gate.revision,
        });
    }
    Ok(reply)
}

/// 在 `team status` 文字版中附加需求與批次段落：只列出開放中／進行中與整合中的項目，已結束的濃縮為一行總數。
pub(super) fn append_planning_sections(
    requirements: &[TeamRequirement],
    batches: &[TeamBatch],
    lines: &mut Vec<String>,
) {
    if !requirements.is_empty() {
        lines.push("需求：".to_string());
        let mut closed = 0usize;
        for req in requirements {
            if req.status == "open" {
                lines.push(format!(
                    "- {} {}：{}",
                    req.id,
                    req.title,
                    requirement_status_text(&req.status)
                ));
            } else {
                closed += 1;
            }
        }
        if closed > 0 {
            lines.push(format!("  共 {closed} 个已结束"));
        }
    }
    if !batches.is_empty() {
        lines.push("批次：".to_string());
        let mut closed = 0usize;
        for batch in batches {
            if matches!(batch.status.as_str(), "running" | "integrating") {
                let scope = match &batch.requirement_id {
                    Some(req_id) => format!("需求 {req_id}"),
                    None => "跨需求".to_string(),
                };
                let status = batch_status_text(&batch.status);
                lines.push(format!(
                    "- {} {}（{scope}）：{status}",
                    batch.id, batch.title
                ));
            } else {
                closed += 1;
            }
        }
        if closed > 0 {
            lines.push(format!("  共 {closed} 个已结束"));
        }
    }
}

/// 在 `team status` 文字版的單一任務底下附加歸類與最近一次審查結果；未歸類時不印任何多餘行。
pub(super) fn append_task_planning_lines(task: &TeamTask, lines: &mut Vec<String>) {
    let mut tags = Vec::new();
    if let Some(req_id) = &task.requirement_id {
        tags.push(format!("需求 {req_id}"));
    }
    if let Some(batch_id) = &task.batch_id {
        tags.push(format!("批次 {batch_id}"));
    }
    if let Some(rework) = &task.rework_of {
        tags.push(format!("返工自 {rework}"));
    }
    if !tags.is_empty() {
        lines.push(format!("  归类：{}", tags.join("，")));
    }
    if let Some(review) = &task.latest_review_result {
        let mut line = format!(
            "  最近审查：{}（必修 {}，应修 {}，可选 {}）",
            verdict_text(&review.verdict),
            review.must,
            review.should,
            review.optional
        );
        if let Some(report) = &review.report_path {
            line.push_str(&format!("，报告：{report}"));
        }
        lines.push(line);
    }
}

pub fn cli_requirement_add(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    title: &str,
    quote: Option<&str>,
    created_at: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "requirement",
            "action": "add",
            "teamId": team_id,
            "title": title,
            "quote": quote,
            "createdAt": created_at,
        }),
        "添加需求失败",
    )?;
    let id = reply["requirement"]["id"].as_str().unwrap_or("R?");
    let saved_title = reply["requirement"]["title"].as_str().unwrap_or(title);
    if reply["repeated"].as_bool() == Some(true) {
        println!("需求 {id} 已存在，未重复添加：{saved_title}");
    } else {
        println!("已添加需求 {id}：{saved_title}");
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_requirement_set(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    status: Option<&str>,
    title: Option<&str>,
    quote: Option<&str>,
    created_at: Option<&str>,
    finished_at: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "requirement",
            "action": "set",
            "teamId": team_id,
            "id": id,
            "status": status,
            "title": title,
            "quote": quote,
            "createdAt": created_at,
            "finishedAt": finished_at,
        }),
        "更新需求失败",
    )?;
    let saved_id = reply["requirement"]["id"].as_str().unwrap_or(id);
    let saved_status = reply["requirement"]["status"].as_str().unwrap_or("open");
    println!(
        "已更新需求 {saved_id}：{}",
        requirement_status_text(saved_status)
    );
    Ok(())
}

pub fn cli_batch_open(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    title: &str,
    requirement: Option<&str>,
    started_at: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "batch",
            "action": "open",
            "teamId": team_id,
            "title": title,
            "requirement": requirement,
            "startedAt": started_at,
        }),
        "开启批次失败",
    )?;
    let id = reply["batch"]["id"].as_str().unwrap_or("B?");
    let saved_title = reply["batch"]["title"].as_str().unwrap_or(title);
    if reply["repeated"].as_bool() == Some(true) {
        println!("批次 {id} 已开启，未重复创建：{saved_title}");
        return Ok(());
    }
    match reply["batch"]["requirementId"].as_str() {
        Some(req_id) => println!("已开启批次 {id}（需求 {req_id}）：{saved_title}"),
        None => println!("已开启批次 {id}：{saved_title}"),
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_batch_set(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    id: &str,
    status: Option<&str>,
    merged: Option<&str>,
    requirement: Option<&str>,
    title: Option<&str>,
    started_at: Option<&str>,
    ended_at: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "batch",
            "action": "set",
            "teamId": team_id,
            "id": id,
            "status": status,
            "merged": merged,
            "requirement": requirement,
            "title": title,
            "startedAt": started_at,
            "endedAt": ended_at,
        }),
        "更新批次失败",
    )?;
    let saved_id = reply["batch"]["id"].as_str().unwrap_or(id);
    let saved_status = reply["batch"]["status"].as_str().unwrap_or("running");
    let mut line = format!("已更新批次 {saved_id}：{}", batch_status_text(saved_status));
    if let Some(commit) = reply["batch"]["mergedCommit"].as_str() {
        line.push_str(&format!("（合并提交 {commit}）"));
    }
    println!("{line}");
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_task_set(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    task: &str,
    requirement: Option<&str>,
    batch: Option<&str>,
    rework_of: Option<&str>,
    stage: Option<&str>,
    stage_name: Option<&str>,
    review_of: Option<&str>,
    next: Option<&str>,
) -> Result<()> {
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "task",
            "action": "set",
            "teamId": team_id,
            "task": task,
            "requirement": requirement,
            "batch": batch,
            "reworkOf": rework_of,
            "stage": stage,
            "stageName": stage_name,
            "reviewOf": review_of,
            "next": next,
        }),
        "更新任务归类失败",
    )?;
    let code = reply["task"]["code"].as_str().unwrap_or(task);
    let mut parts = Vec::new();
    if let Some(req_id) = reply["task"]["requirementId"].as_str() {
        parts.push(format!("需求 {req_id}"));
    }
    if let Some(batch_id) = reply["task"]["batchId"].as_str() {
        parts.push(format!("批次 {batch_id}"));
    }
    if let Some(rework) = reply["task"]["reworkOf"].as_str() {
        parts.push(format!("返工自 {rework}"));
    }
    if let Some(text) = super::flow_records::plan_text(&reply["task"]) {
        parts.push(text);
    }
    if parts.is_empty() {
        println!("已更新任务 {code}：未归类");
    } else {
        println!("已更新任务 {code}：{}", parts.join("，"));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn cli_review_result(
    data_dir: &std::path::Path,
    team_id: Option<&str>,
    task: &str,
    must: Option<i64>,
    should: Option<i64>,
    optional: Option<i64>,
    verdict: Option<&str>,
    report: Option<&str>,
    reason: Option<&str>,
    at: Option<&str>,
) -> Result<()> {
    let report = super::review_report::absolutize_cli_report_path(report);
    let reply = ipc_call(
        data_dir,
        json!({
            "team": "review-result",
            "teamId": team_id,
            "task": task,
            "must": must,
            "should": should,
            "optional": optional,
            "verdict": verdict,
            "report": report,
            "reason": reason,
            "at": at,
        }),
        "记录审查结果失败",
    )?;
    let code = reply["taskCode"].as_str().unwrap_or(task);
    let saved_verdict = reply["review"]["verdict"]
        .as_str()
        .or(verdict)
        .unwrap_or_default();
    let saved_must = reply["review"]["must"]
        .as_u64()
        .or_else(|| must.map(|v| v.max(0) as u64))
        .unwrap_or(0);
    let saved_should = reply["review"]["should"]
        .as_u64()
        .or_else(|| should.map(|v| v.max(0) as u64))
        .unwrap_or(0);
    let saved_optional = reply["review"]["optional"]
        .as_u64()
        .or_else(|| optional.map(|v| v.max(0) as u64))
        .unwrap_or(0);
    if reply["repeated"].as_bool() == Some(true) {
        println!("任务 {code} 已有相同的审查结果记录，未重复写入");
        return Ok(());
    }
    let mut line = format!(
        "已记录任务 {code} 的审查结果：{}（必修 {saved_must}，应修 {saved_should}，可选 {saved_optional}）",
        verdict_text(saved_verdict)
    );
    if let Some(saved_reason) = reply["review"]["reason"].as_str() {
        line.push_str(&format!("；原因：{saved_reason}"));
    }
    println!("{line}");
    if let Some(wid) = reply["gate"]["waitId"].as_str() {
        let q = reply["gate"]["question"]
            .as_str()
            .unwrap_or("连续退回已达上限");
        println!("已自动开启返工关卡 {wid}：{q}（等待用户决定后再分派该链返工）");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, temp_store};
    use tempfile::tempdir;

    fn make_team(id: &str) -> TeamRecord {
        TeamRecord {
            id: id.into(),
            name: "面板测试组".into(),
            project_id: "proj-1".into(),
            auto_worktree: false,
            idle_sleep_minutes: DEFAULT_IDLE_SLEEP_MINUTES,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: 1_700_000_000_000,
            updated_at: 1_700_000_000_000,
        }
    }

    #[test]
    fn legacy_database_with_303_tasks_upgrades_and_preserves_unclassified_rows() {
        let dir = tempdir().unwrap();
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &make_team("legacy-team")).unwrap();
            let leader = sample_member("legacy-team", "s-lead", "统筹", "leader", false, 0);
            let worker = sample_member("legacy-team", "s-dev", "后端", "member", false, 1);
            insert_member(&store, &leader).unwrap();
            insert_member(&store, &worker).unwrap();

            let conn = store.0.lock().unwrap();
            conn.execute_batch(
                "DROP TABLE team_requirements;
                 DROP TABLE team_batches;
                 DROP TABLE team_task_reviews;
                 DROP INDEX idx_team_tasks_batch;
                 ALTER TABLE team_tasks DROP COLUMN requirement_id;
                 ALTER TABLE team_tasks DROP COLUMN batch_id;
                 ALTER TABLE team_tasks DROP COLUMN rework_of;",
            )
            .unwrap();
            for i in 1..=303 {
                let code = format!("T{i:02}");
                let status = match i % 4 {
                    0 => "done",
                    1 => "running",
                    2 => "pending",
                    _ => "blocked",
                };
                let finished = (status == "done").then_some(1_700_000_001_000i64 + i);
                conn.execute(
                    "INSERT INTO team_tasks (id, team_id, code, assignee_session_id, title, status, worktree_branch, created_at, updated_at, delivered_at, prompt, finished_at, queue_id)
                     VALUES (?1, 'legacy-team', ?2, 's-dev', ?3, ?4, ?5, ?6, ?6, ?7, ?8, ?9, NULL)",
                    params![
                        format!("legacy-task-{i}"),
                        code,
                        format!("旧任务 {i}"),
                        status,
                        Some(format!("team/branch-{i}")),
                        1_700_000_001_000i64 + i,
                        Some(1_700_000_001_000i64 + i),
                        Some(format!("详细要求 {i}")),
                        finished,
                    ],
                )
                .unwrap();
            }
        }

        // 重新開啟資料庫觸發升級遷移：303 筆舊任務完整保留且新欄位均為空白。
        let store = Store::open(dir.path()).unwrap();
        let tasks = load_tasks(&store, "legacy-team").unwrap();
        assert_eq!(tasks.len(), 303);
        assert_eq!(tasks[0].code, "T01");
        assert_eq!(tasks[302].code, "T303");
        let original_updated_at = tasks[302].updated_at;
        for item in &tasks {
            assert_eq!(item.requirement_id, None);
            assert_eq!(item.batch_id, None);
            assert_eq!(item.rework_of, None);
            assert_eq!(item.latest_review_result, None);
        }
        assert!(load_requirements(&store, "legacy-team").unwrap().is_empty());
        assert!(load_batches(&store, "legacy-team").unwrap().is_empty());

        // 升級後可正常新增需求、批次，並對第 303 筆舊任務補登歸類（不改動 updated_at）與審查結果。
        let team = load_team(&store, "legacy-team").unwrap().unwrap();
        let leader = sample_member("legacy-team", "s-lead", "统筹", "leader", false, 0);
        let req_reply = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "团队面板", "quote": "清晰看到项目的开发运转"}),
        )
        .unwrap();
        assert_eq!(req_reply["requirement"]["id"], "R1");

        let batch_reply = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "面板第一批", "requirement": "R1"}),
        )
        .unwrap();
        assert_eq!(batch_reply["batch"]["id"], "B1");

        ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T303", "requirement": "R1", "batch": "B1", "reworkOf": "T302"}),
        )
        .unwrap();
        ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T303", "must": 0, "should": 1, "optional": 2, "verdict": "pass", "report": "/var/tmp/t303.md"}),
        )
        .unwrap();

        let refreshed = load_tasks(&store, "legacy-team").unwrap();
        assert_eq!(refreshed[0].requirement_id, None);
        assert_eq!(refreshed[302].requirement_id.as_deref(), Some("R1"));
        assert_eq!(refreshed[302].batch_id.as_deref(), Some("B1"));
        assert_eq!(refreshed[302].rework_of.as_deref(), Some("T302"));
        assert_eq!(refreshed[302].updated_at, original_updated_at);
        assert_eq!(
            refreshed[302]
                .latest_review_result
                .as_ref()
                .map(|r| r.verdict.as_str()),
            Some("pass")
        );

        let all_reqs = load_requirements(&store, "legacy-team").unwrap();
        let all_batches = load_batches(&store, "legacy-team").unwrap();
        let summary = TeamSummary {
            leadership: Default::default(),
            watchdog: Default::default(),
            id: team.id.clone(),
            name: team.name.clone(),
            project_id: team.project_id.clone(),
            auto_worktree: false,
            idle_sleep_minutes: 10,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: Default::default(),
            status: "active".into(),
            created_at: team.created_at,
            updated_at: team.updated_at,
            members: Vec::new(),
            requirements: summary_requirements(&all_reqs),
            batches: summary_batches(&all_batches),
            stats: TeamStats {
                pending_items: 0,
                flow_pending_count: 0,
                attention_count: 0,
                attention_tasks: 0,
                verify_running: 0,
                verify_queued: 0,
                total_tasks: 303,
                done_tasks: 0,
                running_members: 0,
                waiting_approvals: 0,
                blocked_tasks: 0,
                unmerged_branches: 0,
            },
            last_seq: 0,
            verify_request_revision: 0,
            revision: 1,
            rules: None,
            effective_rules: crate::teams::rules::TeamRules::legacy(),
            rules_version: 0,
        };
        assert_eq!(summary.requirements.len(), 1);
        assert_eq!(summary.requirements[0].quote, None);
        let rendered = status_text_with_planning(
            &summary,
            &all_reqs,
            &all_batches,
            &[refreshed[0].clone(), refreshed[302].clone()],
            &HashMap::new(),
            "s-lead",
            |a| a.to_string(),
        );
        assert!(
            rendered.contains("需求：\n- R1 团队面板：开放"),
            "{rendered}"
        );
        assert!(
            rendered.contains("批次：\n- B1 面板第一批（需求 R1）：进行中"),
            "{rendered}"
        );
        assert!(!rendered.contains("未归类"), "{rendered}");
        assert!(
            rendered.contains("  归类：需求 R1，批次 B1，返工自 T302"),
            "{rendered}"
        );
        assert!(
            rendered.contains("  最近审查：通过（必修 0，应修 1，可选 2），报告：/var/tmp/t303.md"),
            "{rendered}"
        );
    }

    /// 輪次與整合時刻同一處寫；狀態改了才寫 `requirement_update`／`batch_update` 事件。
    #[test]
    fn batch_rounds_and_status_changes_are_recorded() {
        let store = temp_store();
        let team = make_team("team-round");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-round", "s-lead", "统筹", "leader", false, 0);
        insert_member(&store, &leader).unwrap();
        let set = |body: Value| ipc_batch(&store, &team, &leader, &body).unwrap();
        let need = |body: Value| ipc_requirement(&store, &team, &leader, &body).unwrap();
        let events = || -> Vec<(String, Option<String>, Value)> {
            let conn = store.0.lock().unwrap();
            let mut stmt = conn
                .prepare(
                    "SELECT kind, session_id, payload_json FROM team_events
                     WHERE team_id = 'team-round' ORDER BY seq",
                )
                .unwrap();
            stmt.query_map([], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    serde_json::from_str(&row.get::<_, String>(2)?).unwrap(),
                ))
            })
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap()
        };
        let round = |reply: &Value| reply["batch"]["integrationRound"].as_u64();

        need(json!({"action": "add", "title": "交付记录"}));
        let opened = set(json!({"action": "open", "title": "第一批", "requirement": "R1"}));
        // 沒整合過的批次不帶這個欄位（摘要與之前相同），開啟批次也不寫事件。
        assert_eq!(round(&opened), None);
        assert!(events().is_empty());

        let first = set(json!({"action": "set", "id": "B1", "status": "integrating"}));
        assert_eq!(round(&first), Some(1));
        // 已是整合中：改標題、再設一次整合中都不加輪次，也不寫事件。
        assert_eq!(
            round(&set(json!({"action": "set", "id": "B1", "title": "改名"}))),
            Some(1)
        );
        assert_eq!(
            round(&set(
                json!({"action": "set", "id": "B1", "status": "integrating"})
            )),
            Some(1)
        );
        // 轉回開發中不變，再整合是新的一輪；合入不變。
        assert_eq!(
            round(&set(
                json!({"action": "set", "id": "B1", "status": "running"})
            )),
            Some(1)
        );
        assert_eq!(
            round(&set(
                json!({"action": "set", "id": "B1", "status": "integrating"})
            )),
            Some(2)
        );
        let merged =
            set(json!({"action": "set", "id": "B1", "status": "merged", "merged": "a1b2c3d4e5f6"}));
        assert_eq!(round(&merged), Some(2));
        assert_eq!(
            load_batches(&store, &team.id).unwrap()[0].integration_round,
            2
        );

        let batch_events: Vec<_> = events()
            .into_iter()
            .filter(|(kind, _, _)| kind == "batch_update")
            .collect();
        assert_eq!(batch_events.len(), 4, "{batch_events:?}");
        let (_, actor, payload) = batch_events.last().unwrap();
        assert_eq!(actor.as_deref(), Some("s-lead"));
        assert_eq!(
            *payload,
            json!({"batchId": "B1", "requirementId": "R1", "title": "改名", "from": "integrating",
                   "to": "merged", "mergedCommit": "a1b2c3d4e5f6", "integrationRound": 2,
                   "text": "批次 B1「改名」：整合中 → 已合入（a1b2c3d）"})
        );
        assert_eq!(
            batch_events[0].2["text"],
            "批次 B1「第一批」：进行中 → 整合中"
        );

        // 需求：只改標題不寫，改了狀態才寫。
        need(json!({"action": "set", "id": "R1", "title": "交付记录（改）"}));
        assert!(events()
            .iter()
            .all(|(kind, _, _)| kind != "requirement_update"));
        let done = need(json!({"action": "set", "id": "R1", "status": "done"}));
        let finished = done["requirement"]["finishedAt"].as_u64().unwrap();
        let updates: Vec<_> = events()
            .into_iter()
            .filter(|(kind, _, _)| kind == "requirement_update")
            .collect();
        assert_eq!(updates.len(), 1);
        assert_eq!(
            updates[0].2,
            json!({"requirementId": "R1", "title": "交付记录（改）", "from": "open", "to": "done",
                   "finishedAt": finished, "text": "需求 R1「交付记录（改）」：开放 → 已完成"})
        );
        assert_eq!(updates[0].1.as_deref(), Some("s-lead"));
    }

    #[test]
    fn batch_records_when_it_became_integrating_and_keeps_it_on_title_changes() {
        let store = temp_store();
        let team = make_team("team-int");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-int", "s-lead", "统筹", "leader", false, 0);
        insert_member(&store, &leader).unwrap();
        let set = |body: Value| ipc_batch(&store, &team, &leader, &body).unwrap();
        let opened = set(json!({"action": "open", "title": "画面"}));
        // 開發中沒有整合時刻；序列化成 null（同 endedAt）。
        assert!(opened["batch"]["integratingAt"].is_null());

        let before = now();
        let integrating = set(json!({"action": "set", "id": "B1", "status": "integrating"}));
        let at = integrating["batch"]["integratingAt"].as_u64().unwrap();
        assert!(at >= before && at <= now());
        assert_eq!(
            load_batches(&store, &team.id).unwrap()[0].integrating_at,
            Some(at)
        );

        // 已是整合中：改標題（updated_at 跟著改）、再設一次整合中都不動整合時刻。
        std::thread::sleep(std::time::Duration::from_millis(5));
        let renamed = set(json!({"action": "set", "id": "B1", "title": "画面（改名）"}));
        assert_eq!(renamed["batch"]["integratingAt"], at);
        assert!(renamed["batch"]["updatedAt"].as_u64().unwrap() > at);
        let again = set(json!({"action": "set", "id": "B1", "status": "integrating"}));
        assert_eq!(again["batch"]["integratingAt"], at);

        // 轉回開發中清空；再轉成整合中記下新的時刻。
        let back = set(json!({"action": "set", "id": "B1", "status": "running"}));
        assert!(back["batch"]["integratingAt"].is_null());
        std::thread::sleep(std::time::Duration::from_millis(5));
        let later = set(json!({"action": "set", "id": "B1", "status": "integrating"}));
        let second = later["batch"]["integratingAt"].as_u64().unwrap();
        assert!(second > at);

        // 合入後保留；摘要（未結束的批次）與面板的批次進度都帶這個欄位。
        let merged = set(json!({"action": "set", "id": "B1", "status": "merged"}));
        assert_eq!(merged["batch"]["integratingAt"], second);
        set(json!({"action": "open", "title": "下一批"}));
        set(json!({"action": "set", "id": "B2", "status": "integrating"}));
        let open = summary_batches(&load_batches(&store, &team.id).unwrap());
        assert_eq!(open.len(), 1);
        assert!(serde_json::to_value(&open[0]).unwrap()["integratingAt"]
            .as_u64()
            .is_some());
    }

    #[test]
    fn dashboard_commands_validate_inputs_timestamps_dedup_summary_and_reviews() {
        let store = temp_store();
        let team = make_team("team-dash");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-dash", "s-lead", "统筹", "leader", false, 0);
        let worker = sample_member("team-dash", "s-dev", "前端", "member", false, 1);
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &worker).unwrap();

        for (code, id) in [("T01", "tk-1"), ("T02", "tk-2"), ("T03", "tk-3")] {
            let mut item = crate::teams::tests::task("team-dash", id, "s-dev", "running");
            item.code = code.into();
            item.title = format!("任务 {code}");
            item.updated_at = 1_700_000_050_000;
            insert_task(&store, &item).unwrap();
        }

        // 1. 權限檢查：普通成員不能執行任何寫入命令。
        assert!(ipc_requirement(
            &store,
            &team,
            &worker,
            &json!({"action": "add", "title": "需求"})
        )
        .unwrap_err()
        .to_string()
        .contains("只有统筹可以管理需求"));
        assert!(ipc_batch(
            &store,
            &team,
            &worker,
            &json!({"action": "open", "title": "批次"})
        )
        .unwrap_err()
        .to_string()
        .contains("只有统筹可以管理批次"));
        assert!(ipc_task(
            &store,
            &team,
            &worker,
            &json!({"action": "set", "task": "T01", "requirement": ""})
        )
        .unwrap_err()
        .to_string()
        .contains("只有统筹可以更新任务归类"));
        assert!(ipc_review_result(
            &store,
            &team,
            &worker,
            &json!({"task": "T01", "must": 0, "should": 0, "optional": 0, "verdict": "pass"}),
        )
        .unwrap_err()
        .to_string()
        .contains("只有统筹可以记录审查结果"));

        // 2. 時間格式解析與越界攔截（早於團隊建立時間、晚於現在、缺少時區、完成早於建立）。
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "过早需求", "createdAt": "1699999999999"})
        )
        .unwrap_err()
        .to_string()
        .contains("不能早于团队创建时间"));

        let future_ms = (now() + 3_600_000).to_string();
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "未来需求", "createdAt": future_ms})
        )
        .unwrap_err()
        .to_string()
        .contains("不能晚于当前时间"));

        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "无时区需求", "createdAt": "2024-01-01T00:00:00"})
        )
        .unwrap_err()
        .to_string()
        .contains("缺少时区"));

        // 使用 ISO 8601 帶時區與毫秒時間戳補登 R1 與 R2，並驗證短時間防重複。
        let r1 = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({
                "action": "add",
                "title": "面板视图",
                "quote": "第一句\n第二句",
                "createdAt": "2024-01-02T10:00:00+08:00"
            }),
        )
        .unwrap();
        assert_eq!(r1["requirement"]["id"], "R1");
        let r1_created = r1["requirement"]["createdAt"].as_u64().unwrap();
        assert_eq!(r1_created, 1_704_160_800_000);

        let r2 = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "导出报表", "quote": "需要导出"}),
        )
        .unwrap();
        assert_eq!(r2["requirement"]["id"], "R2");
        let r2_dup = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "导出报表", "quote": "需要导出"}),
        )
        .unwrap();
        assert_eq!(r2_dup["repeated"], true);
        assert_eq!(r2_dup["requirement"]["id"], "R2");

        // 完成時間早於建立時間時拒絕；正常指定完成時間成功。
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({
                "action": "set",
                "id": "R1",
                "status": "done",
                "finishedAt": "2024-01-02T09:59:59+08:00"
            })
        )
        .unwrap_err()
        .to_string()
        .contains("需求完成时间不能早于创建时间"));

        let r1_done = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({
                "action": "set",
                "id": "r01",
                "status": "done",
                "finishedAt": "2024-01-03T02:00:00Z"
            }),
        )
        .unwrap();
        assert_eq!(r1_done["requirement"]["status"], "done");
        assert_eq!(r1_done["requirement"]["finishedAt"], 1_704_247_200_000u64);

        // 3. 批次指定時間、十六進位提交校驗、重新指定所屬需求與防重複。
        let b1 = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({
                "action": "open",
                "title": "第一批后端",
                "requirement": "r1",
                "startedAt": "1704164400000"
            }),
        )
        .unwrap();
        assert_eq!(b1["batch"]["id"], "B1");
        assert_eq!(b1["batch"]["startedAt"], 1_704_164_400_000u64);

        let b2 = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "第二批前端", "requirement": "R2"}),
        )
        .unwrap();
        assert_eq!(b2["batch"]["id"], "B2");
        let b2_dup = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "第二批前端", "requirement": "R2"}),
        )
        .unwrap();
        assert_eq!(b2_dup["repeated"], true);
        assert_eq!(b2_dup["batch"]["id"], "B2");

        // 非十六進位如分支名 main 應被拒絕。
        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B1", "status": "merged", "merged": "main"})
        )
        .unwrap_err()
        .to_string()
        .contains("十六进制"));

        // 批次結束時間不能早於開始時間。
        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({
                "action": "set",
                "id": "B1",
                "status": "merged",
                "merged": "0874deff",
                "endedAt": "1704164399000"
            })
        )
        .unwrap_err()
        .to_string()
        .contains("批次结束时间不能早于开始时间"));

        let b1_merged = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({
                "action": "set",
                "id": "b01",
                "status": "merged",
                "merged": "0874DEFF",
                "endedAt": "1704168000000"
            }),
        )
        .unwrap();
        assert_eq!(b1_merged["batch"]["mergedCommit"], "0874deff");
        assert_eq!(b1_merged["batch"]["endedAt"], 1_704_168_000_000u64);

        // 4. 摘要過濾驗證：只含開放需求（且不含 quote）與進行中／整合中批次。
        let full_reqs = load_requirements(&store, "team-dash").unwrap();
        let full_batches = load_batches(&store, "team-dash").unwrap();
        let sum_reqs = summary_requirements(&full_reqs);
        let sum_batches = summary_batches(&full_batches);
        assert_eq!(sum_reqs.len(), 1);
        assert_eq!(sum_reqs[0].id, "R2");
        assert_eq!(sum_reqs[0].quote, None);
        let serialized_req = serde_json::to_value(&sum_reqs[0]).unwrap();
        assert!(serialized_req.get("quote").is_none());
        assert_eq!(sum_batches.len(), 1);
        assert_eq!(sum_batches[0].id, "B2");

        // 文字版摘要：只列開放項並寫「共 1 个已结束」。
        let mut lines = Vec::new();
        append_planning_sections(&full_reqs, &full_batches, &mut lines);
        let joined = lines.join("\n");
        assert!(joined.contains("- R2 导出报表：开放"), "{joined}");
        assert!(!joined.contains("R1 面板视图"), "{joined}");
        assert!(joined.contains("  共 1 个已结束"), "{joined}");
        assert!(!joined.contains("B1 第一批后端"), "{joined}");

        // 5. 任務補登歸類不改 updated_at、循環阻擋與審查補登歷史時間排序。
        ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T02", "requirement": "R1", "batch": "B1", "reworkOf": "T1"}),
        )
        .unwrap();
        let t2 = load_tasks(&store, "team-dash")
            .unwrap()
            .into_iter()
            .find(|t| t.code == "T02")
            .unwrap();
        assert_eq!(t2.updated_at, 1_700_000_050_000);

        assert!(ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T01", "batch": "B99"})
        )
        .unwrap_err()
        .to_string()
        .contains("找不到批次 B99"));

        // 先寫入二審（較晚時間），再補登初審（較早時間 --at），latestReviewResult 仍為較晚的二審 pass！
        ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({
                "task": "T01",
                "must": 0,
                "should": 1,
                "optional": 0,
                "verdict": "pass",
                "report": "/var/tmp/r2.md",
                "at": "1704167000000"
            }),
        )
        .unwrap();
        ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({
                "task": "T01",
                "must": 2,
                "should": 1,
                "optional": 3,
                "verdict": "rework",
                "report": "/var/tmp/r1.md",
                "at": "1704165000000"
            }),
        )
        .unwrap();
        {
            let conn = store.0.lock().unwrap();
            replace_reviewer(&conn, "team-dash", "s-lead", "s-lead-next").unwrap();
        }
        let history = load_task_reviews(&store, "team-dash", "tk-1").unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].verdict, "rework");
        assert_eq!(history[1].verdict, "pass");
        let all_tasks = load_tasks(&store, "team-dash").unwrap();
        let latest = all_tasks[0].latest_review_result.as_ref().unwrap();
        assert_eq!(latest.verdict, "pass");
        assert_eq!(latest.created_at, 1_704_167_000_000);

        // 6. 已歸檔團隊拒絕寫入；移除專案清除三張新表。
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "UPDATE teams SET status = 'archived' WHERE id = 'team-dash'",
                [],
            )
            .unwrap();
        }
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "归档后写入"})
        )
        .unwrap_err()
        .to_string()
        .contains("已归档"));

        // 統筹記下的計畫步驟與依賴也一起清除，不留下沒有團隊的記錄。
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_flow_steps (team_id, id, requirement_id, stage, name, state, created_at, updated_at)
                 VALUES ('team-dash', 'S1', 'R1', 'verify', '安装测试', 'planned', 0, 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_dependencies (team_id, id, before_ref, after_ref, kind, when_cond, created_at)
                 VALUES ('team-dash', 'L1', 'task:T01', 'step:S1', 'requires', 'done', 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_waits (team_id, id, kind, question, options_json, state, revision, created_at, updated_at)
                 VALUES ('team-dash', 'D1', 'decision', '要支持哪些版本？', '[{\"id\":\"o1\",\"label\":\"A\"},{\"id\":\"o2\",\"label\":\"B\"}]', 'open', 1, 0, 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_wait_targets (team_id, wait_id, target_ref)
                 VALUES ('team-dash', 'D1', 'step:S1')",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_wait_requests (team_id, request_id, fingerprint, response, created_at)
                 VALUES ('team-dash', 'req-1', 'fp', '{\"ok\":true}', 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_deliveries (team_id, id, requirement_id, batch_id, kind, ref, created_at)
                 VALUES ('team-dash', 'DL1', 'R1', NULL, 'released', 'v1', 0)",
                [],
            )
            .unwrap();
        }

        assert_eq!(forget_project(&store, "proj-1").unwrap(), 1);
        assert!(load_requirements(&store, "team-dash").unwrap().is_empty());
        assert!(load_batches(&store, "team-dash").unwrap().is_empty());
        assert!(load_task_reviews(&store, "team-dash", "tk-1")
            .unwrap()
            .is_empty());
        let conn = store.0.lock().unwrap();
        for table in [
            "team_flow_steps",
            "team_dependencies",
            "team_waits",
            "team_wait_targets",
            "team_wait_requests",
            "team_deliveries",
        ] {
            let left: i64 = conn
                .query_row(
                    &format!("SELECT COUNT(*) FROM {table} WHERE team_id = 'team-dash'"),
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(left, 0, "{table}");
        }
    }

    /// 錯誤路徑與狀態流轉：
    /// 權限、標題與狀態的格式、重開時清除結束時間、返工循環與自我返工、審查結論與報告路徑的格式。
    #[test]
    fn dashboard_commands_validate_inputs_permissions_cycles_and_multiple_reviews() {
        let store = temp_store();
        let team = make_team("team-dash");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-dash", "s-lead", "统筹", "leader", false, 0);
        let worker = sample_member("team-dash", "s-dev", "前端", "member", false, 1);
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &worker).unwrap();

        for (code, id) in [("T01", "tk-1"), ("T02", "tk-2"), ("T03", "tk-3")] {
            let mut item = crate::teams::tests::task("team-dash", id, "s-dev", "running");
            item.code = code.into();
            item.title = format!("任务 {code}");
            insert_task(&store, &item).unwrap();
        }

        // 1. 權限檢查：普通成員不能執行任何寫入命令。
        let err = ipc_requirement(
            &store,
            &team,
            &worker,
            &json!({"action": "add", "title": "需求"}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("只有统筹可以管理需求"), "{err}");

        let err = ipc_batch(
            &store,
            &team,
            &worker,
            &json!({"action": "open", "title": "批次"}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("只有统筹可以管理批次"), "{err}");

        let err = ipc_task(
            &store,
            &team,
            &worker,
            &json!({"action": "set", "task": "T01", "requirement": ""}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("只有统筹可以更新任务归类"), "{err}");

        let err = ipc_review_result(
            &store,
            &team,
            &worker,
            &json!({"task": "T01", "must": 0, "should": 0, "optional": 0, "verdict": "pass"}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("只有统筹可以记录审查结果"), "{err}");

        // 2. 需求的新增、狀態流轉與錯誤路徑。
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "  "})
        )
        .unwrap_err()
        .to_string()
        .contains("请输入 1–200 字的需求标题"));
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "第一行\n第二行"})
        )
        .unwrap_err()
        .to_string()
        .contains("需求标题不能包含换行"));

        let r1 = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "面板视图", "quote": "第一句\n第二句"}),
        )
        .unwrap();
        assert_eq!(r1["requirement"]["id"], "R1");
        assert_eq!(r1["requirement"]["status"], "open");
        assert!(r1["requirement"]["finishedAt"].is_null());

        let r2 = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "add", "title": "导出报表"}),
        )
        .unwrap();
        assert_eq!(r2["requirement"]["id"], "R2");
        assert!(r2["requirement"]["quote"].is_null());

        let r1_done = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "r01", "status": "done"}),
        )
        .unwrap();
        assert_eq!(r1_done["requirement"]["id"], "R1");
        assert_eq!(r1_done["requirement"]["status"], "done");
        assert!(r1_done["requirement"]["finishedAt"].is_u64());

        let r1_reopen = ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R1", "status": "open"}),
        )
        .unwrap();
        assert!(r1_reopen["requirement"]["finishedAt"].is_null());

        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R9", "status": "done"})
        )
        .unwrap_err()
        .to_string()
        .contains("找不到需求 R9"));
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R1", "status": "closed"})
        )
        .unwrap_err()
        .to_string()
        .contains("需求状态只能是 open、done 或 cancelled"));
        // 不帶任何要改的；開放中的需求設完成時間。
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R1"})
        )
        .unwrap_err()
        .to_string()
        .contains("请至少指定状态、标题、原话或时间中的一项"));
        assert!(ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R2", "finishedAt": 1_700_000_100_000u64})
        )
        .unwrap_err()
        .to_string()
        .contains("开放中的需求不能设置完成时间"));

        // 3. 批次的開啟、狀態流轉、合入提交與錯誤路徑。
        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "非法需求批次", "requirement": "R99"})
        )
        .unwrap_err()
        .to_string()
        .contains("找不到需求 R99"));

        let b1 = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "第一批后端", "requirement": "r1"}),
        )
        .unwrap();
        assert_eq!(b1["batch"]["id"], "B1");
        assert_eq!(b1["batch"]["requirementId"], "R1");
        assert_eq!(b1["batch"]["status"], "running");
        assert!(b1["batch"]["endedAt"].is_null());

        let b2 = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "open", "title": "跨需求清理"}),
        )
        .unwrap();
        assert_eq!(b2["batch"]["id"], "B2");
        assert!(b2["batch"]["requirementId"].is_null());

        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B1", "status": "integrating", "merged": "0874deff"})
        )
        .unwrap_err()
        .to_string()
        .contains("只有将批次状态设为 merged 时才能指定 --merged 提交编号"));

        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B1", "status": "merged", "merged": "bad commit"})
        )
        .unwrap_err()
        .to_string()
        .contains("合并提交编号格式有误"));

        let b1_merged = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "b01", "status": "merged", "merged": "0874deff"}),
        )
        .unwrap();
        assert_eq!(b1_merged["batch"]["status"], "merged");
        assert_eq!(b1_merged["batch"]["mergedCommit"], "0874deff");
        assert!(b1_merged["batch"]["endedAt"].is_u64());

        let b1_reopen = ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B1", "status": "running"}),
        )
        .unwrap();
        assert!(b1_reopen["batch"]["endedAt"].is_null());
        assert!(b1_reopen["batch"]["mergedCommit"].is_null());
        // 不帶任何要改的；未結束的批次設結束時間。
        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B2"})
        )
        .unwrap_err()
        .to_string()
        .contains("请至少指定状态、提交编号、需求、标题或时间中的一项"));
        assert!(ipc_batch(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "B2", "endedAt": 1_700_000_100_000u64})
        )
        .unwrap_err()
        .to_string()
        .contains("未结束的批次不能设置结束时间"));

        // 4. 任務補登歸類、清除歸類與循環阻擋。
        assert!(ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T01"})
        )
        .unwrap_err()
        .to_string()
        .contains(
            "请至少指定 --requirement、--batch、--rework-of、--stage、--stage-name、--review-of 或 --next 中的一项"
        ));
        assert!(ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T01", "reworkOf": "t1"})
        )
        .unwrap_err()
        .to_string()
        .contains("返工来源不能是任务自身"));

        ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T02", "requirement": "R1", "batch": "B1", "reworkOf": "T1"}),
        )
        .unwrap();
        ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T03", "reworkOf": "T02"}),
        )
        .unwrap();
        assert!(ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T01", "reworkOf": "T03"})
        )
        .unwrap_err()
        .to_string()
        .contains("返工来源不能形成循环"));

        let cleared = ipc_task(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "task": "T02", "requirement": "", "reworkOf": ""}),
        )
        .unwrap();
        assert!(cleared["task"]["requirementId"].is_null());
        assert_eq!(cleared["task"]["batchId"], "B1");
        assert!(cleared["task"]["reworkOf"].is_null());

        // 5. 多次審查結果記錄與錯誤路徑。
        assert!(ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "must": -1, "should": 0, "optional": 0, "verdict": "pass"})
        )
        .unwrap_err()
        .to_string()
        .contains("必修、应修与可选条数不能为负数"));

        assert!(ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "must": 0, "should": 0, "optional": 0, "verdict": "ok"})
        )
        .unwrap_err()
        .to_string()
        .contains("审查结论只能是 pass 或 rework"));

        assert!(ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "must": 0, "should": 0, "optional": 0, "verdict": "pass", "report": "a\nb"})
        )
        .unwrap_err()
        .to_string()
        .contains("审查报告路径不能包含换行"));

        ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "must": 2, "should": 1, "optional": 3, "verdict": "rework", "report": "/var/tmp/r1.md"}),
        )
        .unwrap();
        ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "must": 0, "should": 1, "optional": 0, "verdict": "pass", "report": "/var/tmp/r2.md"}),
        )
        .unwrap();

        let history = load_task_reviews(&store, "team-dash", "tk-1").unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].verdict, "rework");
        assert_eq!(history[0].must, 2);
        assert_eq!(history[1].verdict, "pass");
        assert_eq!(history[1].must, 0);

        let all_tasks = load_tasks(&store, "team-dash").unwrap();
        let latest = all_tasks[0].latest_review_result.as_ref().unwrap();
        assert_eq!(latest.verdict, "pass");
        assert_eq!(latest.must, 0);
        assert_eq!(latest.should, 1);
        assert_eq!(latest.optional, 0);
        assert_eq!(latest.report_path.as_deref(), Some("/var/tmp/r2.md"));

        // 6. 移除專案時一併清除三張新表。
        assert_eq!(forget_project(&store, "proj-1").unwrap(), 1);
        assert!(load_requirements(&store, "team-dash").unwrap().is_empty());
        assert!(load_batches(&store, "team-dash").unwrap().is_empty());
        assert!(load_task_reviews(&store, "team-dash", "tk-1")
            .unwrap()
            .is_empty());
    }

    /// 補登審查不能早於任務建立；帶時間參數的補登重跑時回傳既有的那一筆。
    #[test]
    fn backfilled_reviews_follow_the_task_and_backfills_are_not_repeated() {
        let store = temp_store();
        let team = make_team("team-fill");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-fill", "s-lead", "统筹", "leader", false, 0);
        insert_member(&store, &leader).unwrap();
        let mut item = crate::teams::tests::task("team-fill", "tk-1", "s-lead", "running");
        item.code = "T01".into();
        // 任務在團隊建立 10 秒後才派出。
        item.created_at = 1_700_000_010_000;
        insert_task(&store, &item).unwrap();

        let review = |at: u64| {
            ipc_review_result(
                &store,
                &team,
                &leader,
                &json!({"task": "T01", "must": 1, "should": 2, "optional": 0, "verdict": "rework", "at": at}),
            )
        };
        // 早於任務建立：拒絕。
        let err = review(1_700_000_005_000).unwrap_err().to_string();
        assert!(err.contains("审查时间不能早于任务 T01 的创建时间"), "{err}");
        // 剛好等於與晚於：可以；同一條命令重跑回傳既有的那一筆。
        let first = review(1_700_000_020_000).unwrap();
        assert!(first.get("repeated").is_none());
        let again = review(1_700_000_020_000).unwrap();
        assert_eq!(again["repeated"], true);
        assert_eq!(again["review"]["id"], first["review"]["id"]);
        // 時間不同就是另一次審查。
        assert!(review(1_700_000_030_000).unwrap().get("repeated").is_none());
        assert!(review(1_700_000_010_000).unwrap().get("repeated").is_none());
        assert_eq!(
            load_task_reviews(&store, "team-fill", "tk-1")
                .unwrap()
                .len(),
            3
        );

        // 需求：標題、原話與建立時間相同就是同一筆（即使已經不是開放中）。
        let add = |title: &str, at: u64| {
            ipc_requirement(
                &store,
                &team,
                &leader,
                &json!({"action": "add", "title": title, "quote": "原话", "createdAt": at}),
            )
            .unwrap()
        };
        let r1 = add("补登需求", 1_700_000_001_000);
        ipc_requirement(
            &store,
            &team,
            &leader,
            &json!({"action": "set", "id": "R1", "status": "done"}),
        )
        .unwrap();
        let r1_again = add("补登需求", 1_700_000_001_000);
        assert_eq!(r1_again["repeated"], true);
        assert_eq!(r1_again["requirement"]["id"], r1["requirement"]["id"]);
        assert_eq!(
            add("补登需求", 1_700_000_002_000)["requirement"]["id"],
            "R2"
        );
        assert_eq!(load_requirements(&store, "team-fill").unwrap().len(), 2);

        // 批次：標題、所屬需求與開始時間相同就是同一筆。
        let open = |requirement: &str, at: u64| {
            ipc_batch(
                &store,
                &team,
                &leader,
                &json!({"action": "open", "title": "补登批次", "requirement": requirement, "startedAt": at}),
            )
            .unwrap()
        };
        let b1 = open("R1", 1_700_000_003_000);
        let b1_again = open("R1", 1_700_000_003_000);
        assert_eq!(b1_again["repeated"], true);
        assert_eq!(b1_again["batch"]["id"], b1["batch"]["id"]);
        assert_eq!(open("R2", 1_700_000_003_000)["batch"]["id"], "B2");
        assert_eq!(load_batches(&store, "team-fill").unwrap().len(), 2);
    }

    #[test]
    fn review_result_reads_verdict_line_from_report_and_respects_cli_overrides() {
        let store = temp_store();
        let dir = tempdir().unwrap();
        let team = make_team("team-report-parse");
        insert_team(&store, &team).unwrap();
        let leader = sample_member("team-report-parse", "s-lead", "统筹", "leader", false, 0);
        insert_member(&store, &leader).unwrap();
        let mut item = crate::teams::tests::task("team-report-parse", "tk-1", "s-lead", "running");
        item.code = "T01".into();
        insert_task(&store, &item).unwrap();

        // 1. 只給 --report，自動從報告結論行讀取條數與結論。
        let pass_report = dir.path().join("r-pass.md");
        std::fs::write(
            &pass_report,
            "# 審查報告\n\n結論：通過；必修 0 條，應修 1 條，可選 2 條\n",
        )
        .unwrap();
        let res = ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "report": pass_report.to_string_lossy()}),
        )
        .unwrap();
        assert_eq!(res["review"]["verdict"], "pass");
        assert_eq!(res["review"]["must"], 0);
        assert_eq!(res["review"]["should"], 1);
        assert_eq!(res["review"]["optional"], 2);

        // 2. 命令列給的值優先覆蓋報告內的值。
        let rework_report = dir.path().join("r-rework.md");
        std::fs::write(&rework_report, "结论：返工；必修 3，应修 2，可选 1\n").unwrap();
        let res = ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({
                "task": "T01",
                "must": 1,
                "verdict": "pass",
                "report": rework_report.to_string_lossy(),
            }),
        )
        .unwrap();
        assert_eq!(res["review"]["verdict"], "pass");
        assert_eq!(res["review"]["must"], 1);
        assert_eq!(res["review"]["should"], 2);
        assert_eq!(res["review"]["optional"], 1);

        // 3. 報告無結論行且缺少參數時，報清楚錯誤。
        let plain_report = dir.path().join("r-plain.md");
        std::fs::write(&plain_report, "# 审查报告\n\n没有写固定结论行。\n").unwrap();
        let err = ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({"task": "T01", "report": plain_report.to_string_lossy()}),
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("结论：通过；必修 0，应修 0，可选 0"), "{err}");

        // 4. 給了所有參數時，即使報告檔不存在仍維持既有相容行為。
        let res = ipc_review_result(
            &store,
            &team,
            &leader,
            &json!({
                "task": "T01",
                "must": 0,
                "should": 0,
                "optional": 0,
                "verdict": "pass",
                "report": "/var/tmp/does-not-exist-compat.md",
            }),
        )
        .unwrap();
        assert_eq!(res["review"]["verdict"], "pass");
    }
}
