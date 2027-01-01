//! 團隊心跳與交接檔：
//! - `team report --status running` 的進度覆蓋與最新進度載入（不新增多筆、不通知統籌）；
//! - `heartbeat.progressMinutes` 逾時未回報進度時的單次提醒（照本次派送 `attemptId` 計算與去重，不影響看守卡住判斷）；
//! - `heartbeat.handoffPath` 的交接檔安全讀取（限定工作樹內、不跟隨符號連結、最多 4 KB 讀第一行與修改時間，
//!   改派／重試／換人接手時附前 60 行）。

use super::*;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

/// 時間線上「任務進度」事件類型：同一任務只保留最新一筆（覆蓋，不新增），不通知統籌。
pub(super) const PROGRESS_EVENT_KIND: &str = "task_progress";

/// 心跳逾時提醒成員的固定文字。
pub(super) const PROGRESS_REMINDER_TEXT: &str = "请用 team report --status running 汇报当前进度";

/// 任務 JSON 讀取交接檔第一行的位元組上限（4 KiB）。
pub(super) const HANDOFF_PREVIEW_MAX_BYTES: usize = 4 * 1024;

/// 改派、重試或換人接手時附加交接檔的行數上限。
pub(super) const HANDOFF_ATTACH_MAX_LINES: usize = 60;

/// 讀取交接檔前 60 行時的位元組安全上限（64 KiB），避免極長單行撐爆記憶體。
pub(super) const HANDOFF_ATTACH_MAX_BYTES: usize = 64 * 1024;

const HANDOFF_PATH_MAX_CHARS: usize = 200;

/// 任務最新進度（供任務 JSON、團隊面板與 `team status` 顯示）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LatestProgress {
    pub text: String,
    pub at: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attempt_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

/// 任務交接檔摘要（僅第一行與修改時間，供任務 JSON 與團隊面板顯示）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskHandoffPreview {
    pub first_line: String,
    pub modified_at: u64,
}

/// 交接檔附加內容的截斷狀態，確保標題標示與實際截斷原因一致。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum HandoffTruncation {
    None,
    ByLines,
    ByBytes,
}

/// 記憶體層去重集合：記錄已送出進度心跳提醒的 `(team_id, attempt_id)`。
static REMINDED_ATTEMPTS: LazyLock<Mutex<HashSet<(String, String)>>> =
    LazyLock::new(|| Mutex::new(HashSet::new()));

pub(super) fn clear_team_cache(team_id: &str) {
    REMINDED_ATTEMPTS
        .lock()
        .unwrap()
        .retain(|(tid, _)| tid != team_id);
}

pub(crate) const SQL_MAX_PROGRESS_SEQ: &str = "SELECT MAX(seq) FROM team_events
             WHERE team_id = ?1 AND task_id = ?2 AND kind = 'task_progress'";

pub(crate) const SQL_LATEST_PROGRESS: &str = "SELECT task_id, session_id, payload_json, created_at
         FROM team_events
         WHERE team_id = ?1 AND kind = 'task_progress' AND task_id IS NOT NULL
         ORDER BY seq ASC";

pub(crate) const SQL_REMINDED_ATTEMPTS: &str =
    "SELECT task_id, json_extract(payload_json, '$.attemptId'), created_at
         FROM team_events
         WHERE team_id = ?1 AND kind = 'system'
           AND json_valid(payload_json)
           AND json_extract(payload_json, '$.heartbeatReminder') = 1";

/// 在既有 SQLite 交易內寫入最新進度事件：先刪除同任務舊進度，再插入一筆新進度（取得新序號供前端增量同步）。
pub(super) fn replace_task_progress_event(
    tx: &Connection,
    team_id: &str,
    session_id: &str,
    task: &TeamTask,
    summary: &str,
    classified: &Value,
    explicit_task: bool,
) -> Result<TeamEvent> {
    // 走部分索引 idx_team_task_progress 取得被取代的舊序號，供前端增量合併識別。
    let replaced_seq: Option<i64> = tx
        .query_row(SQL_MAX_PROGRESS_SEQ, params![team_id, task.id], |row| {
            row.get(0)
        })
        .optional()?
        .flatten();
    let attempt_id = classified
        .get("attemptId")
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| {
            tx.query_row(
                "SELECT id FROM team_task_attempts
                 WHERE team_id = ?1 AND task_id = ?2 AND session_id = ?3
                 ORDER BY rowid DESC LIMIT 1",
                params![team_id, task.id, session_id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .ok()
            .flatten()
        });

    tx.execute(
        "DELETE FROM team_events WHERE team_id = ?1 AND task_id = ?2 AND kind = 'task_progress'",
        params![team_id, task.id],
    )?;
    let mut payload = json!({
        "text": summary,
        "summary": clip_turn_summary(summary, 299),
        "taskCode": task.code,
        "taskTitle": task.title,
        "status": "running",
        "progress": true,
        "workKind": "progress",
        "workTaskId": explicit_task.then_some(&task.id),
        "attemptId": attempt_id,
    });
    if let Some(seq) = replaced_seq {
        payload["replacesSeq"] = json!(seq);
    }
    insert_event(
        tx,
        team_id,
        PROGRESS_EVENT_KIND,
        Some(session_id),
        Some(&task.id),
        payload,
    )
}

type ProgressRow = (String, Option<String>, String, u64);

fn progress_row(row: &rusqlite::Row) -> rusqlite::Result<ProgressRow> {
    Ok((
        row.get(0)?,
        row.get(1)?,
        row.get(2)?,
        row.get::<_, i64>(3)? as u64,
    ))
}

/// 一筆進度事件的任務與內容；內容損壞或沒有文字時是 `None`。
fn progress_of((task_id, session_id, raw, at): ProgressRow) -> Option<(String, LatestProgress)> {
    let payload = serde_json::from_str::<Value>(&raw).ok()?;
    let text_of = |key: &str| {
        payload
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    Some((
        task_id,
        LatestProgress {
            text: text_of("text")?,
            at,
            attempt_id: text_of("attemptId"),
            session_id,
        },
    ))
}

/// 一次載入整個團隊每個任務的最新進度（走部分索引 `idx_team_task_progress`，不掃描全表）。
pub(super) fn load_latest_progress(
    conn: &Connection,
    team_id: &str,
) -> Result<HashMap<String, LatestProgress>> {
    // `kind = 'task_progress'` 須寫成字面常數以讓 SQLite 查詢規劃器命中部分索引。
    let mut stmt = conn.prepare(SQL_LATEST_PROGRESS)?;
    let mut map = HashMap::new();
    for row in stmt.query_map(params![team_id], progress_row)? {
        map.extend(progress_of(row?));
    }
    Ok(map)
}

/// 任務不多時逐項讀（走 `idx_team_events_task_seq`）：每個任務都留著最後一筆進度，整團讀的量會隨已結束的任務一直增加。
const PROGRESS_LOOKUP_MAX: usize = 200;

fn load_progress_of(
    conn: &Connection,
    team_id: &str,
    tasks: &[TeamTask],
) -> Result<HashMap<String, LatestProgress>> {
    if tasks.len() > PROGRESS_LOOKUP_MAX {
        return load_latest_progress(conn, team_id);
    }
    let mut stmt = conn.prepare_cached(
        "SELECT task_id, session_id, payload_json, created_at
         FROM team_events INDEXED BY idx_team_events_task_seq
         WHERE team_id = ?1 AND task_id = ?2 AND task_id IS NOT NULL AND kind = 'task_progress'
         ORDER BY seq DESC",
    )?;
    let mut map = HashMap::new();
    for task in tasks {
        for row in stmt.query_map(params![team_id, task.id], progress_row)? {
            if let Some((id, progress)) = progress_of(row?) {
                map.insert(id, progress);
                break;
            }
        }
    }
    Ok(map)
}

/// 心跳逾時提醒的純判斷輸入（以「本次派送」為單位）。
#[derive(Clone, Copy, Debug)]
pub(crate) struct ProgressCheckInput {
    /// 團隊規則 `heartbeat.progressMinutes`，`None` 時不提醒。
    pub progress_minutes: Option<u32>,
    /// 成員是否正在忙碌（`Busy` 或 `Background`）。
    pub member_busy: bool,
    /// 本次派送（`attemptId`）是否已提醒過（同一次派送不重複提醒）。
    pub already_reminded: bool,
    /// 本次派送開始時間（毫秒）。
    pub task_started_at: u64,
    /// `watchdog::native_progress` 記錄的最近原生進度時間（毫秒）。
    pub native_progress_at: Option<u64>,
    /// 本次派送最近一次進度回報時間（毫秒；僅採計本次派送的回報）。
    pub last_report_at: Option<u64>,
    /// 目前時間（毫秒）。
    pub now_ms: u64,
    /// 看守判定無進展的視窗（毫秒）；原生進度超過此時窗未動表示停滯，不視為「原生進度有在動」。
    pub stale_window_ms: u64,
}

/// 判斷是否應對成員送出一次進度回報提醒（純函式）。
pub(crate) fn should_remind_progress(input: ProgressCheckInput) -> bool {
    let Some(minutes) = input.progress_minutes.filter(|&m| m > 0) else {
        return false;
    };
    if !input.member_busy || input.already_reminded {
        return false;
    }
    let Some(native_at) = input.native_progress_at else {
        return false;
    };
    // 原生進度必須在看守無進展門檻內仍有活動，否則屬看守卡住流程，不走心跳提醒。
    if input.now_ms.saturating_sub(native_at) >= input.stale_window_ms {
        return false;
    }
    // 基準時間絕不早於本次派送開始時間，避免改派／重試後沿用上一位負責人的舊回報。
    let baseline = input
        .last_report_at
        .map_or(input.task_started_at, |r| r.max(input.task_started_at));
    if native_at <= baseline {
        return false;
    }
    let interval_ms = (minutes as u64).saturating_mul(60_000);
    input.now_ms.saturating_sub(baseline) >= interval_ms
}

/// 團隊輪詢入口：當規則有設 `heartbeat.progressMinutes` 且成員忙碌、原生進度有在動、
/// 卻超過間隔沒有進度回報時，提醒成員一次（照本次派送 `attemptId` 去重）。沒設時立即返回 `false`。
pub(super) fn tick(state: &AppState, team: &TeamRecord, at: u64) -> Result<bool> {
    let stored = rules::load(&state.store, &team.id)?;
    let Some(progress_minutes) = stored.rules.heartbeat.progress_minutes else {
        return Ok(false);
    };
    let locks = team_locks(&team.id);
    let Ok(_slow) = locks.slow.try_lock() else {
        return Ok(false);
    };
    let Ok(_write) = locks.write.try_lock() else {
        return Ok(false);
    };
    let Some(team) = load_team(&state.store, &team.id)?.filter(|t| t.status != "archived") else {
        return Ok(false);
    };
    let targets = watchdog::active_heartbeat_targets(&state.store, &team.id, at)?;
    if targets.is_empty() {
        return Ok(false);
    }
    let members = load_members(&state.store, &team.id)?;
    let duty = leadership::load(&state.store, &team.id)?;
    let (latest_progress, reminded) = {
        let conn = state.store.0.lock().unwrap();
        let progress = load_latest_progress(&conn, &team.id)?;
        let reminded = load_reminded_attempts(&conn, &team.id)?;
        (progress, reminded)
    };
    let runtimes = state.sessions.live.lock().unwrap().clone();
    let stale_window_ms = team.watchdog_profile.no_progress_ms();
    let mut changed = false;

    for target in targets {
        let Some(member) = members.iter().find(|m| m.session_id == target.session_id) else {
            continue;
        };
        if member.role == "leader" || duty.is_effective(&member.session_id) || member.on_vacation()
        {
            continue;
        }
        let Some(rt) = runtimes.get(&member.session_id) else {
            continue;
        };
        if rt.info.lock().unwrap().status != "running" {
            continue;
        }
        let cli = rt
            .cli
            .lock()
            .unwrap()
            .map(|(cli, _)| cli)
            .unwrap_or(CliState::Unknown);
        let member_busy = matches!(cli, CliState::Busy | CliState::Background);
        let cache_key = (team.id.clone(), target.attempt_id.clone());
        let already_reminded =
            reminded.contains(&target) || REMINDED_ATTEMPTS.lock().unwrap().contains(&cache_key);
        let last_report_at = latest_progress.get(&target.task_id).and_then(|p| {
            let belongs_to_current = match p.attempt_id.as_deref() {
                Some(aid) => aid == target.attempt_id,
                None => {
                    p.session_id.as_deref() == Some(target.session_id.as_str())
                        && p.at >= target.started_at
                }
            };
            belongs_to_current.then_some(p.at)
        });

        let should = should_remind_progress(ProgressCheckInput {
            progress_minutes: Some(progress_minutes),
            member_busy,
            already_reminded,
            task_started_at: target.started_at,
            native_progress_at: target.native_progress_at,
            last_report_at,
            now_ms: at,
            stale_window_ms,
        });
        if !should {
            continue;
        }

        let reminder = crate::queue::ProgressReminderRef {
            team_id: team.id.clone(),
            task_id: target.task_id.clone(),
            task_code: target.task_code.clone(),
            attempt_id: target.attempt_id.clone(),
        };
        let enqueued = rt.queue.lock().unwrap().push_progress_reminder(
            PROGRESS_REMINDER_TEXT.to_string(),
            at,
            reminder,
            |tx, items| {
                let queue_id = items.first().map(|item| item.id.as_str());
                insert_event(
                    tx,
                    &team.id,
                    "system",
                    Some(&member.session_id),
                    Some(&target.task_id),
                    json!({
                        "text": format!("已提醒成员汇报任务 {} 的当前进度", target.task_code),
                        "heartbeatReminder": true,
                        "taskCode": target.task_code,
                        "attemptId": target.attempt_id,
                        "queueId": queue_id,
                    }),
                )?;
                Ok(())
            },
        );
        match enqueued {
            Ok(_) => {
                REMINDED_ATTEMPTS.lock().unwrap().insert(cache_key);
                rt.touch();
                state.sessions.changed.notify_waiters();
                changed = true;
            }
            Err(err) => {
                // 成員佇列已滿時不記為已提醒、不影響正常運作。
                crate::log_warn!(
                    "任务 {} 进度心跳提醒未能入列：{}",
                    target.task_code,
                    describe(&err)
                );
            }
        }
    }

    Ok(changed)
}

/// 核對這則進度提醒是否仍然有效：團隊未歸檔、任務仍是 `running`、目前仍指派給這個會話，
/// 且 `attempt_id` 仍是該任務最新一次有效派送。
pub(crate) fn is_reminder_valid(
    conn: &Connection,
    session_id: &str,
    reminder: &crate::queue::ProgressReminderRef,
) -> Result<bool> {
    let valid: bool = conn.query_row(
        "SELECT EXISTS(
            SELECT 1
            FROM teams tm
            JOIN team_tasks t ON t.team_id = tm.id AND t.id = ?2
            JOIN team_task_attempts a ON a.id = (
                SELECT id FROM team_task_attempts
                WHERE team_id = t.team_id AND task_id = t.id
                ORDER BY rowid DESC LIMIT 1
            )
            WHERE tm.id = ?1
              AND tm.status != 'archived'
              AND t.status = 'running'
              AND t.assignee_session_id = ?4
              AND a.id = ?3
              AND a.session_id = ?4
              AND (t.queue_id = a.queue_id OR (t.queue_id IS NULL AND a.kind = 'legacy'))
        )",
        params![
            reminder.team_id,
            reminder.task_id,
            reminder.attempt_id,
            session_id,
        ],
        |row| row.get(0),
    )?;
    Ok(valid)
}

fn record_reminder_withdrawn(
    tx: &Connection,
    session_id: &str,
    queue_id: &str,
    reminder: &crate::queue::ProgressReminderRef,
) -> Result<()> {
    insert_event(
        tx,
        &reminder.team_id,
        "system",
        Some(session_id),
        Some(&reminder.task_id),
        json!({
            "text": format!("已撤回任务 {} 尚未发出的进度提醒", reminder.task_code),
            "heartbeatReminderWithdrawn": true,
            "taskCode": reminder.task_code,
            "attemptId": reminder.attempt_id,
            "queueId": queue_id,
        }),
    )?;
    Ok(())
}

/// 第一道防線：任務完成、取消、暫停、重試或改派後，立即撤回成員佇列裡尚未開始寫入的進度提醒，
/// 並在同一個資料庫交易裡記錄撤回事件，避免時間線出現「已提醒」卻未送出的矛盾。
/// 呼叫前不得持有 `store.0`（內部遵循 `rt.queue` -> `store.0` 鎖序）。
pub(super) fn withdraw_task_reminders(
    sessions: &Manager,
    team_id: &str,
    task_id: &str,
    session_id: Option<&str>,
) -> bool {
    let Some(sid) = session_id else {
        return false;
    };
    let Some(runtime) = sessions.live.lock().unwrap().get(sid).cloned() else {
        return false;
    };
    let removed = runtime.queue.lock().unwrap().withdraw_progress_reminders(
        |reminder| reminder.team_id == team_id && reminder.task_id == task_id,
        |tx, item, reminder| {
            if is_reminder_valid(tx, sid, reminder)? {
                return Ok(false);
            }
            record_reminder_withdrawn(tx, sid, &item.id, reminder)?;
            Ok(true)
        },
    );
    match removed {
        Ok(items) if !items.is_empty() => {
            runtime.touch();
            sessions.changed.notify_waiters();
            true
        }
        Ok(_) => false,
        Err(error) => {
            crate::log_warn!("撤回任务 {} 尚未发出的进度提醒失败：{error:#}", task_id);
            false
        }
    }
}

/// 第二道防線：佇列把進度提醒寫入成員 CLI 之前再確認一次任務仍在進行中且仍是這一次派送；
/// 不符時寫入撤回事件並回傳 `Ok(false)`，讓投遞流程在寫入任何位元組之前丟棄此項。
pub(crate) fn begin_reminder_delivery(
    store: &Store,
    session_id: &str,
    queue_id: &str,
    reminder: &crate::queue::ProgressReminderRef,
) -> Result<bool> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    if is_reminder_valid(&tx, session_id, reminder)? {
        return Ok(true);
    }
    record_reminder_withdrawn(&tx, session_id, queue_id, reminder)?;
    tx.commit()?;
    Ok(false)
}

#[derive(Default)]
struct RemindedIndex {
    attempts: HashSet<String>,
    /// 相容舊版尚未寫入 `attemptId` 的提醒事件：記下該任務最近一次提醒時間；
    /// 若新派送的開始時間晚於該時間，不沿用舊提醒。
    legacy_tasks: HashMap<String, u64>,
}

impl RemindedIndex {
    fn contains(&self, target: &watchdog::HeartbeatTarget) -> bool {
        if self.attempts.contains(&target.attempt_id) {
            return true;
        }
        self.legacy_tasks
            .get(&target.task_id)
            .is_some_and(|&reminded_at| reminded_at >= target.started_at)
    }
}

/// 走部分索引 `idx_team_heartbeat_reminder` 讀取已提醒的派送集合。
fn load_reminded_attempts(conn: &Connection, team_id: &str) -> Result<RemindedIndex> {
    let mut stmt = conn.prepare(SQL_REMINDED_ATTEMPTS)?;
    let mut index = RemindedIndex::default();
    let rows = stmt.query_map([team_id], |row| {
        Ok((
            row.get::<_, Option<String>>(0)?,
            row.get::<_, Option<String>>(1)?,
            row.get::<_, i64>(2)? as u64,
        ))
    })?;
    for row in rows {
        let (task_id, attempt_id, created_at) = row?;
        if let Some(aid) = attempt_id.filter(|s| !s.trim().is_empty()) {
            index.attempts.insert(aid);
        } else if let Some(tid) = task_id {
            index
                .legacy_tasks
                .entry(tid)
                .and_modify(|ts| {
                    if created_at > *ts {
                        *ts = created_at;
                    }
                })
                .or_insert(created_at);
        }
    }
    Ok(index)
}

/// 展開並驗證交接檔相對路徑範本（`{task}` 換成任務編號）；不合法時回 `None`。
pub(crate) fn expand_handoff_template(template: &str, task_code: &str) -> Option<String> {
    let code = task_code.trim();
    if code.is_empty()
        || code == "."
        || code == ".."
        || code.contains('/')
        || code.contains('\\')
        || code.chars().any(char::is_control)
    {
        return None;
    }
    let expanded = template.trim().replace("{task}", code);
    if expanded.is_empty()
        || expanded.chars().count() > HANDOFF_PATH_MAX_CHARS
        || expanded.starts_with('/')
        || expanded.starts_with('~')
        || expanded.contains('\\')
        || expanded.chars().any(char::is_control)
    {
        return None;
    }
    let mut segments = Vec::new();
    for comp in Path::new(&expanded).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_str()?;
                if s.is_empty() || s == "." || s == ".." {
                    return None;
                }
                segments.push(s);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    if segments.is_empty() {
        return None;
    }
    Some(segments.join("/"))
}

/// 在指定工作樹目錄內嚴格安全開啟交接檔：
/// - 相對路徑不可越界（無 `..`、無絕對路徑）；
/// - 逐層檢查 `symlink_metadata` 拒絕任何層級的符號連結；
/// - Unix 開檔帶 `O_NOFOLLOW | O_NONBLOCK` 防 TOCTOU 與 FIFO 阻塞；
/// - 二次檢查 `is_file()` 與 `canonicalize` 歸屬根目錄。
fn open_handoff_file_with_canonical_root(
    worktree_root: &Path,
    canonical_root: &Path,
    template: &str,
    task_code: &str,
) -> Option<(String, std::fs::File, std::fs::Metadata)> {
    let rel = expand_handoff_template(template, task_code)?;
    let components: Vec<&str> = rel.split('/').collect();
    let mut cur = worktree_root.to_path_buf();
    for (idx, seg) in components.iter().enumerate() {
        cur.push(seg);
        let meta = std::fs::symlink_metadata(&cur).ok()?;
        if meta.file_type().is_symlink() {
            return None;
        }
        let is_last = idx + 1 == components.len();
        if is_last {
            if !meta.is_file() {
                return None;
            }
        } else if !meta.is_dir() {
            return None;
        }
    }
    let file = open_regular_nofollow(&cur)?;
    let opened_meta = file.metadata().ok()?;
    if !opened_meta.is_file() {
        return None;
    }
    let canonical_file = std::fs::canonicalize(&cur).ok()?;
    if !canonical_file.starts_with(canonical_root) {
        return None;
    }
    Some((rel, file, opened_meta))
}

fn open_handoff_file_strict(
    worktree_root: &Path,
    template: &str,
    task_code: &str,
) -> Option<(String, std::fs::File, std::fs::Metadata)> {
    let root_meta = std::fs::metadata(worktree_root).ok()?;
    if !root_meta.is_dir() {
        return None;
    }
    let canonical_root = std::fs::canonicalize(worktree_root).ok()?;
    open_handoff_file_with_canonical_root(worktree_root, &canonical_root, template, task_code)
}

#[cfg(unix)]
fn open_regular_nofollow(path: &Path) -> Option<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()
}

#[cfg(windows)]
fn open_regular_nofollow(path: &Path) -> Option<std::fs::File> {
    crate::system::access::open_regular_no_follow(path).ok()
}

#[cfg(not(any(unix, windows)))]
fn open_regular_nofollow(path: &Path) -> Option<std::fs::File> {
    std::fs::File::open(path).ok()
}

fn read_handoff_preview_with_canonical_root(
    worktree_root: &Path,
    canonical_root: &Path,
    template: &str,
    task_code: &str,
) -> Option<TaskHandoffPreview> {
    let (_, file, meta) =
        open_handoff_file_with_canonical_root(worktree_root, canonical_root, template, task_code)?;
    let modified_at = meta
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_millis() as u64;
    let mut buf = Vec::with_capacity(meta.len().min(HANDOFF_PREVIEW_MAX_BYTES as u64) as usize);
    file.take(HANDOFF_PREVIEW_MAX_BYTES as u64)
        .read_to_end(&mut buf)
        .ok()?;
    let truncated_at_cap = buf.len() == HANDOFF_PREVIEW_MAX_BYTES;
    let line_end = buf.iter().position(|&b| b == b'\n').unwrap_or(buf.len());
    let mut line_bytes = &buf[..line_end];
    if line_bytes.ends_with(b"\r") {
        line_bytes = &line_bytes[..line_bytes.len() - 1];
    }
    let first_line = match std::str::from_utf8(line_bytes) {
        Ok(s) => s.strip_prefix('\u{feff}').unwrap_or(s).to_string(),
        Err(err) if truncated_at_cap && line_end == buf.len() && err.error_len().is_none() => {
            let valid = std::str::from_utf8(&line_bytes[..err.valid_up_to()]).ok()?;
            valid.strip_prefix('\u{feff}').unwrap_or(valid).to_string()
        }
        Err(_) => return None,
    };
    Some(TaskHandoffPreview {
        first_line,
        modified_at,
    })
}

/// 讀取交接檔第一行與修改時間（最多讀 4 KiB，路徑限定在 `worktree_root` 內，不跟隨符號連結）。
#[cfg(test)]
pub(crate) fn read_handoff_preview(
    worktree_root: &Path,
    template: &str,
    task_code: &str,
) -> Option<TaskHandoffPreview> {
    let root_meta = std::fs::metadata(worktree_root).ok()?;
    if !root_meta.is_dir() {
        return None;
    }
    let canonical_root = std::fs::canonicalize(worktree_root).ok()?;
    read_handoff_preview_with_canonical_root(worktree_root, &canonical_root, template, task_code)
}

/// 讀取交接檔前 60 行（供改派、重試、換人接手附加於新任務訊息）；
/// 僅對前 60 行逐行檢查 UTF-8，第 60 行之後的非 UTF-8 位元組不影響前 60 行附加，並區分按行截斷或按 64 KB 截斷。
pub(crate) fn read_handoff_excerpt(
    worktree_root: &Path,
    template: &str,
    task_code: &str,
) -> Option<(String, String, HandoffTruncation)> {
    let (rel, file, meta) = open_handoff_file_strict(worktree_root, template, task_code)?;
    let mut buf = Vec::with_capacity(meta.len().min(HANDOFF_ATTACH_MAX_BYTES as u64) as usize);
    file.take((HANDOFF_ATTACH_MAX_BYTES + 1) as u64)
        .read_to_end(&mut buf)
        .ok()?;
    let hit_byte_cap = buf.len() > HANDOFF_ATTACH_MAX_BYTES;
    if hit_byte_cap {
        buf.truncate(HANDOFF_ATTACH_MAX_BYTES);
    }

    let mut lines: Vec<String> = Vec::new();
    let mut pos = 0usize;
    let mut truncation = HandoffTruncation::None;

    while pos < buf.len() {
        if lines.len() >= HANDOFF_ATTACH_MAX_LINES {
            truncation = HandoffTruncation::ByLines;
            break;
        }
        let rest = &buf[pos..];
        let (raw_line, next_pos, saw_newline) = match rest.iter().position(|&b| b == b'\n') {
            Some(nl) => (&rest[..nl], pos + nl + 1, true),
            None => (rest, buf.len(), false),
        };
        let mut line_bytes = raw_line;
        if line_bytes.ends_with(b"\r") {
            line_bytes = &line_bytes[..line_bytes.len() - 1];
        }
        if lines.is_empty() && line_bytes.starts_with(b"\xef\xbb\xbf") {
            line_bytes = &line_bytes[3..];
        }
        let at_eof_cap = !saw_newline && next_pos == buf.len() && hit_byte_cap;
        let line_str = match std::str::from_utf8(line_bytes) {
            Ok(s) => s.to_string(),
            Err(err) if at_eof_cap && err.error_len().is_none() => {
                std::str::from_utf8(&line_bytes[..err.valid_up_to()])
                    .ok()?
                    .to_string()
            }
            Err(_) => return None,
        };
        lines.push(line_str);
        pos = next_pos;
    }

    if truncation == HandoffTruncation::None && hit_byte_cap {
        if lines.len() >= HANDOFF_ATTACH_MAX_LINES && buf.ends_with(b"\n") {
            truncation = HandoffTruncation::ByLines;
        } else {
            truncation = HandoffTruncation::ByBytes;
        }
    }

    let excerpt = lines.join("\n");
    if excerpt.trim().is_empty() {
        return None;
    }
    Some((rel, excerpt, truncation))
}

/// 格式化附在改派／重試／換人接手任務訊息後的交接檔段落。
pub(crate) fn format_handoff_attachment(
    rel_path: &str,
    excerpt: &str,
    truncation: HandoffTruncation,
) -> String {
    match truncation {
        HandoffTruncation::None => format!("交接文件（{rel_path}）：\n{excerpt}"),
        HandoffTruncation::ByLines => {
            format!("交接文件（{rel_path}，仅附前 {HANDOFF_ATTACH_MAX_LINES} 行）：\n{excerpt}")
        }
        HandoffTruncation::ByBytes => {
            format!("交接文件（{rel_path}，内容超过 64 KB，已截断）：\n{excerpt}")
        }
    }
}

/// 取得成員的工作目錄作為交接檔根目錄：
/// - 成員有設定 worktree 時嚴格限定在該 worktree 內（已移除時回 `None`，絕不回退讀主專案）；
/// - 成員未啟用 worktree（共用專案目錄）時，取其會話目錄或專案目錄。
pub(super) fn member_handoff_root(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    session_id: &str,
) -> Option<PathBuf> {
    let info = current_info(sessions, store, session_id)?;
    if let Some(wt) = info.worktree.as_ref() {
        if wt.live() && wt.exists() {
            let dir = wt.dir();
            if dir.is_dir() {
                return Some(dir);
            }
        }
        return None;
    }
    if let Some(dir) = info
        .directory
        .as_deref()
        .filter(|d| !d.trim().is_empty())
        .map(PathBuf::from)
        .filter(|d| d.is_dir())
    {
        return Some(dir);
    }
    let project = find_project(store, &team.project_id).ok()?;
    let project_dir = PathBuf::from(project.path);
    project_dir.is_dir().then_some(project_dir)
}

/// 依團隊規則 `heartbeat.handoffPath` 讀取交接檔前 60 行並格式化為附加段落（在寫鎖外呼叫）。
pub(super) fn handoff_attachment_for_task(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    task: &TeamTask,
    from_session_id: Option<&str>,
) -> Option<String> {
    let stored = rules::load(store, &team.id).ok()?;
    let template = stored.rules.heartbeat.handoff_path.as_deref()?;
    let owner_sid = from_session_id.or(task.assignee_session_id.as_deref())?;
    let root = member_handoff_root(sessions, store, team, owner_sid)?;
    let (rel, excerpt, truncation) = read_handoff_excerpt(&root, template, &task.code)?;
    Some(format_handoff_attachment(&rel, &excerpt, truncation))
}

/// 供 `team status --json` 附加各任務最新進度（走部分索引 `idx_team_task_progress`）。
pub(super) fn attach_latest_progress(
    store: &Store,
    team_id: &str,
    mut tasks: Vec<Value>,
) -> Result<Vec<Value>> {
    let progress_map = {
        let conn = store.0.lock().unwrap();
        load_latest_progress(&conn, team_id)?
    };
    for task in &mut tasks {
        let Some(object) = task.as_object_mut() else {
            continue;
        };
        let value = object
            .get("id")
            .and_then(Value::as_str)
            .and_then(|id| progress_map.get(id))
            .map(|p| serde_json::to_value(p).unwrap_or(Value::Null))
            .unwrap_or(Value::Null);
        object.insert("latestProgress".into(), value);
    }
    Ok(tasks)
}

/// 將進度毫秒時間戳格式化為 `HH:MM UTC`（供 `team status` 文字版使用）。
pub(super) fn format_progress_time_utc(at_ms: u64) -> Option<String> {
    let ts = jiff::Timestamp::from_millisecond(at_ms as i64).ok()?;
    Some(ts.strftime("%H:%M UTC").to_string())
}

/// 任務 JSON 加上 `latestProgress`（最新進度文字與時間）與 `handoff`（交接檔第一行與修改時間），
/// 兩者無資料時皆為 `null`（與 `waitReason`、`latestReviewResult` 風格一致）。
///
/// 效能保證：
/// - `latestProgress` 不分是否設定規則，一律走部分索引 `idx_team_task_progress` 載入，與寫入、`team status` 及前端一致；
/// - 未設定 `handoffPath` 時完全不讀交接檔；有設時僅替尚未結束的任務讀檔，每個成員工作目錄 `canonicalize` 只執行一次。
pub(super) fn with_task_heartbeat(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    rules: &rules::HeartbeatRules,
    tasks_src: &[TeamTask],
    mut tasks: Vec<Value>,
) -> Result<Vec<Value>> {
    let progress_map = {
        let conn = store.0.lock().unwrap();
        load_progress_of(&conn, &team.id, tasks_src)?
    };
    let handoff_template = rules.handoff_path.as_deref();
    let src_by_id: HashMap<&str, &TeamTask> = if handoff_template.is_some() {
        tasks_src.iter().map(|t| (t.id.as_str(), t)).collect()
    } else {
        HashMap::new()
    };
    let mut root_cache: HashMap<String, Option<(PathBuf, PathBuf)>> = HashMap::new();

    for task in &mut tasks {
        let Some(object) = task.as_object_mut() else {
            continue;
        };
        let task_id = object.get("id").and_then(Value::as_str).map(str::to_string);
        let latest_progress = task_id
            .as_deref()
            .and_then(|id| progress_map.get(id))
            .map(|p| serde_json::to_value(p).unwrap_or(Value::Null))
            .unwrap_or(Value::Null);
        object.insert("latestProgress".into(), latest_progress);

        let handoff = handoff_template
            .and_then(|template| {
                let src = src_by_id.get(task_id.as_deref()?)?;
                // 已完成或已取消的任務不再讀取交接檔。
                if matches!(src.status.as_str(), "done" | "cancelled") {
                    return None;
                }
                let sid = src.assignee_session_id.as_deref()?;
                let (root, canonical_root) = root_cache
                    .entry(sid.to_string())
                    .or_insert_with(|| {
                        let root = member_handoff_root(sessions, store, team, sid)?;
                        let canonical = std::fs::canonicalize(&root).ok()?;
                        Some((root, canonical))
                    })
                    .as_ref()?;
                read_handoff_preview_with_canonical_root(root, canonical_root, template, &src.code)
            })
            .map(|preview| serde_json::to_value(preview).unwrap_or(Value::Null))
            .unwrap_or(Value::Null);
        object.insert("handoff".into(), handoff);
    }

    Ok(tasks)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, task as sample_task, temp_store};
    use tempfile::tempdir;

    #[test]
    fn progress_events_overwrite_in_place_per_task_without_multiplying() {
        let store = temp_store();
        let team = TeamRecord {
            id: "team-hb".into(),
            name: "心跳测试".into(),
            project_id: "proj-1".into(),
            auto_worktree: false,
            idle_sleep_minutes: 0,
            notify_leader: true,
            require_plan_approval: false,
            rework_limit: DEFAULT_REWORK_LIMIT,
            watchdog_profile: watchdog::Profile::Standard,
            status: "active".into(),
            created_at: 1000,
            updated_at: 1000,
        };
        insert_team(&store, &team).unwrap();
        let member = sample_member("team-hb", "s-m1", "成员", "member", false, 1);
        insert_member(&store, &member).unwrap();
        let mut t1 = sample_task("team-hb", "tk-1", "s-m1", "running");
        t1.code = "T01".into();
        let mut t2 = sample_task("team-hb", "tk-2", "s-m1", "running");
        t2.code = "T02".into();
        insert_task(&store, &t1).unwrap();
        insert_task(&store, &t2).unwrap();

        {
            let mut db = store.0.lock().unwrap();
            let tx = db.transaction().unwrap();
            let e1 = replace_task_progress_event(
                &tx,
                "team-hb",
                "s-m1",
                &t1,
                "进度一",
                &json!({"attemptId": "a1"}),
                true,
            )
            .unwrap();
            let e2 = replace_task_progress_event(
                &tx,
                "team-hb",
                "s-m1",
                &t1,
                "进度二",
                &json!({"attemptId": "a1"}),
                true,
            )
            .unwrap();
            let _e3 = replace_task_progress_event(
                &tx,
                "team-hb",
                "s-m1",
                &t2,
                "另一任务进度",
                &json!({"attemptId": "a2"}),
                true,
            )
            .unwrap();
            assert!(e2.seq > e1.seq);
            assert_eq!(e2.payload["replacesSeq"], e1.seq);
            tx.commit().unwrap();
        }

        let conn = store.0.lock().unwrap();
        let t1_count: usize = conn
            .query_row(
                "SELECT COUNT(*) FROM team_events WHERE team_id = 'team-hb' AND task_id = 'tk-1' AND kind = 'task_progress'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(t1_count, 1, "同一任务在时间线上只保留最新一笔进度");

        let map = load_latest_progress(&conn, "team-hb").unwrap();
        let p1 = map.get("tk-1").unwrap();
        assert_eq!(p1.text, "进度二");
        assert_eq!(p1.attempt_id.as_deref(), Some("a1"));
        assert_eq!(p1.session_id.as_deref(), Some("s-m1"));
        let p2 = map.get("tk-2").unwrap();
        assert_eq!(p2.text, "另一任务进度");
        assert_eq!(p2.attempt_id.as_deref(), Some("a2"));
    }

    #[test]
    fn should_remind_progress_covers_all_conditions_and_reassign_baseline() {
        let base = 1_700_000_000_000u64;
        let min = 60_000u64;
        let stale = 15 * min;

        let active = ProgressCheckInput {
            progress_minutes: Some(10),
            member_busy: true,
            already_reminded: false,
            task_started_at: base,
            native_progress_at: Some(base + 9 * min),
            last_report_at: None,
            now_ms: base + 10 * min,
            stale_window_ms: stale,
        };
        assert!(should_remind_progress(active));

        // 沒設 progressMinutes：行為不變，不提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            progress_minutes: None,
            ..active
        }));

        // 成員不忙碌：不提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            member_busy: false,
            ..active
        }));

        // 已經提醒過同一派送：不重複提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            already_reminded: true,
            ..active
        }));

        // 沒有原生進度或原生進度已超過看守停滯視窗：交由看守卡住流程，不走心跳提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            native_progress_at: None,
            ..active
        }));
        assert!(!should_remind_progress(ProgressCheckInput {
            native_progress_at: Some(base + 1 * min),
            now_ms: base + 16 * min,
            ..active
        }));

        // 還沒超過 progressMinutes：不提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            now_ms: base + 10 * min - 1,
            ..active
        }));

        // 改派／重試後第 1 分鐘（即使傳入上一位負責人 60 分鐘前的舊回報時間）：
        // 基準不得早於本次派送開始時間，因此第 1 分鐘絕不提醒。
        assert!(!should_remind_progress(ProgressCheckInput {
            task_started_at: base + 60 * min,
            last_report_at: Some(base),
            native_progress_at: Some(base + 60 * min + 30_000),
            now_ms: base + 61 * min,
            ..active
        }));

        // 上次剛回報過進度：從上次進度回報時間重新起算。
        assert!(!should_remind_progress(ProgressCheckInput {
            last_report_at: Some(base + 5 * min),
            native_progress_at: Some(base + 9 * min),
            now_ms: base + 14 * min,
            ..active
        }));
        assert!(should_remind_progress(ProgressCheckInput {
            last_report_at: Some(base + 5 * min),
            native_progress_at: Some(base + 14 * min),
            now_ms: base + 15 * min,
            ..active
        }));
        // 自上次進度回報後原生進度沒有新動作：不算「原生進度有在動」。
        assert!(!should_remind_progress(ProgressCheckInput {
            last_report_at: Some(base + 5 * min),
            native_progress_at: Some(base + 5 * min),
            now_ms: base + 15 * min,
            ..active
        }));
    }

    #[test]
    fn handoff_file_enforces_worktree_boundary_symlinks_preview_cap_60_line_and_utf8_tail() {
        let outer = tempdir().unwrap();
        let wt = outer.path().join("worktree");
        std::fs::create_dir_all(wt.join(".tap-code/handoff")).unwrap();
        let outside_secret = outer.path().join("secret.md");
        std::fs::write(&outside_secret, "機密內容\n").unwrap();

        // 1. 路徑越界或非法範本一律拒絕。
        assert_eq!(expand_handoff_template("../secret.md", "T01"), None);
        assert_eq!(expand_handoff_template("/etc/passwd", "T01"), None);
        assert_eq!(
            expand_handoff_template(".tap-code/handoff/{task}.md", "../secret"),
            None
        );
        assert_eq!(read_handoff_preview(&wt, "../secret.md", "T01"), None);

        // 2. 符號連結（檔案與父目錄）一律不跟隨。
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let file_link = wt.join(".tap-code/handoff/T02.md");
            symlink(&outside_secret, &file_link).unwrap();
            assert_eq!(
                read_handoff_preview(&wt, ".tap-code/handoff/{task}.md", "T02"),
                None
            );
            assert_eq!(
                read_handoff_excerpt(&wt, ".tap-code/handoff/{task}.md", "T02"),
                None
            );

            let outside_dir = outer.path().join("ext-dir");
            std::fs::create_dir_all(&outside_dir).unwrap();
            std::fs::write(outside_dir.join("T03.md"), "外部目錄交接\n").unwrap();
            symlink(&outside_dir, wt.join("linked-dir")).unwrap();
            assert_eq!(
                read_handoff_preview(&wt, "linked-dir/{task}.md", "T03"),
                None
            );
            assert_eq!(
                read_handoff_excerpt(&wt, "linked-dir/{task}.md", "T03"),
                None
            );
        }

        // 3. 檔案不存在回 None。
        assert_eq!(
            read_handoff_preview(&wt, ".tap-code/handoff/{task}.md", "T99"),
            None
        );

        // 4. 正常讀取第一行與修改時間，以及超過 60 行截斷為前 60 行。
        let t01_file = wt.join(".tap-code/handoff/T01.md");
        let mut content = String::from("# T01 交接：最後更新 08:11\n");
        for i in 2..=80 {
            content.push_str(&format!("第 {i} 行交接內容\n"));
        }
        std::fs::write(&t01_file, &content).unwrap();

        let preview = read_handoff_preview(&wt, ".tap-code/handoff/{task}.md", "T01").unwrap();
        assert_eq!(preview.first_line, "# T01 交接：最後更新 08:11");
        assert!(preview.modified_at > 0);

        let (rel, excerpt, truncation) =
            read_handoff_excerpt(&wt, ".tap-code/handoff/{task}.md", "T01").unwrap();
        assert_eq!(rel, ".tap-code/handoff/T01.md");
        assert_eq!(truncation, HandoffTruncation::ByLines);
        assert_eq!(excerpt.lines().count(), HANDOFF_ATTACH_MAX_LINES);
        assert!(excerpt.starts_with("# T01 交接：最後更新 08:11"));
        assert!(excerpt.ends_with("第 60 行交接內容"));
        assert!(!excerpt.contains("第 61 行"));

        // 5. 第 60 行之後出現非 UTF-8 位元組：照常附上前 60 行並標示 ByLines。
        let tail_bin = wt.join(".tap-code/handoff/T05.md");
        let mut raw = Vec::new();
        for i in 1..=60 {
            raw.extend_from_slice(format!("合法第 {i} 行\n").as_bytes());
        }
        raw.extend_from_slice(&[0xff, 0xfe, 0x80, b'\n']);
        std::fs::write(&tail_bin, &raw).unwrap();
        let (_, excerpt, truncation) =
            read_handoff_excerpt(&wt, ".tap-code/handoff/{task}.md", "T05").unwrap();
        assert_eq!(truncation, HandoffTruncation::ByLines);
        assert_eq!(excerpt.lines().count(), 60);
        assert!(excerpt.ends_with("合法第 60 行"));

        // 6. 不到 60 行但超過 64 KB：準確標示 ByBytes，不誤寫「仅附前 60 行」。
        let wide_file = wt.join(".tap-code/handoff/T06.md");
        let mut wide = String::new();
        for i in 1..=10 {
            wide.push_str(&format!("段 {i}：{}\n", "x".repeat(8000)));
        }
        std::fs::write(&wide_file, &wide).unwrap();
        let (rel, excerpt, truncation) =
            read_handoff_excerpt(&wt, ".tap-code/handoff/{task}.md", "T06").unwrap();
        assert_eq!(truncation, HandoffTruncation::ByBytes);
        assert!(excerpt.lines().count() < 60);
        let formatted = format_handoff_attachment(&rel, &excerpt, truncation);
        assert!(formatted.contains("内容超过 64 KB，已截断"), "{formatted}");
        assert!(!formatted.contains("仅附前 60 行"), "{formatted}");

        // 7. 超長單行（超過 4 KiB，含多字節中文）：預覽最多讀 4 KiB 且正確收在 UTF-8 邊界。
        let huge_first_line = wt.join(".tap-code/handoff/T04.md");
        std::fs::write(&huge_first_line, "中".repeat(2000)).unwrap();
        let preview = read_handoff_preview(&wt, ".tap-code/handoff/{task}.md", "T04").unwrap();
        assert!(preview.first_line.len() <= HANDOFF_PREVIEW_MAX_BYTES);
        assert!(!preview.first_line.is_empty());
    }

    #[test]
    fn with_task_heartbeat_skips_completed_tasks_and_unconfigured_teams() {
        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project_dir = dir.path().join("proj");
        std::fs::create_dir_all(project_dir.join(".tap-code/handoff")).unwrap();
        std::fs::write(project_dir.join(".tap-code/handoff/T01.md"), "进行中交接\n").unwrap();
        std::fs::write(project_dir.join(".tap-code/handoff/T02.md"), "已完成交接\n").unwrap();

        let project = state
            .store
            .add_project("测试", project_dir.to_str().unwrap())
            .unwrap();
        let mut team = crate::teams::tests::team("team-filter");
        team.project_id = project.id;
        insert_team(&state.store, &team).unwrap();
        let member = sample_member(&team.id, "s-m1", "成员", "member", false, 1);
        insert_member(&state.store, &member).unwrap();
        let mut info = crate::teams::tests::session_info("s-m1", None, 1000);
        info.project_id = team.project_id.clone();
        info.directory = Some(project_dir.to_string_lossy().into_owned());
        info.status = "running".into();
        state.store.save_session(&info).unwrap();

        let mut t1 = sample_task(&team.id, "tk-1", "s-m1", "running");
        t1.code = "T01".into();
        let mut t2 = sample_task(&team.id, "tk-2", "s-m1", "done");
        t2.code = "T02".into();
        insert_task(&state.store, &t1).unwrap();
        insert_task(&state.store, &t2).unwrap();
        {
            let mut db = state.store.0.lock().unwrap();
            let tx = db.transaction().unwrap();
            replace_task_progress_event(&tx, &team.id, "s-m1", &t1, "处理中", &json!({}), true)
                .unwrap();
            tx.commit().unwrap();
        }
        let src = vec![t1.clone(), t2.clone()];
        let raw = vec![
            serde_json::to_value(&t1).unwrap(),
            serde_json::to_value(&t2).unwrap(),
        ];

        // 1. 沒設 heartbeat 規則時：仍經部分索引帶出 latestProgress，但不讀交接檔（handoff 為 null）。
        let disabled = with_task_heartbeat(
            &state.sessions,
            &state.store,
            &team,
            &rules::HeartbeatRules::default(),
            &src,
            raw.clone(),
        )
        .unwrap();
        assert_eq!(disabled[0]["latestProgress"]["text"], "处理中");
        assert!(disabled[0]["handoff"].is_null());
        assert!(disabled[1]["handoff"].is_null());

        // 2. 有設規則時：進度與未結束任務的交接檔都會帶出，已完成任務 T02 不讀交接檔（為 null）。
        let enabled_rules = rules::HeartbeatRules {
            progress_minutes: Some(10),
            handoff_path: Some(".tap-code/handoff/{task}.md".into()),
            ..Default::default()
        };
        let enabled = with_task_heartbeat(
            &state.sessions,
            &state.store,
            &team,
            &enabled_rules,
            &src,
            raw,
        )
        .unwrap();
        assert_eq!(enabled[0]["latestProgress"]["text"], "处理中");
        assert_eq!(enabled[0]["handoff"]["firstLine"], "进行中交接");
        assert!(enabled[1]["handoff"].is_null(), "已结束任务不应读取交接档");
    }

    #[test]
    fn synthetic_20k_events_700_tasks_timing_and_index_verification() {
        use std::time::Instant;

        let dir = tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let project_dir = dir.path().join("proj");
        std::fs::create_dir_all(project_dir.join(".tap-code/handoff")).unwrap();
        let project = state
            .store
            .add_project("性能测试", project_dir.to_str().unwrap())
            .unwrap();
        let mut team = crate::teams::tests::team("team-bench");
        team.project_id = project.id;
        insert_team(&state.store, &team).unwrap();
        let member = sample_member(&team.id, "s-m1", "成员", "member", false, 1);
        insert_member(&state.store, &member).unwrap();
        let mut info = crate::teams::tests::session_info("s-m1", None, 1000);
        info.project_id = team.project_id.clone();
        info.directory = Some(project_dir.to_string_lossy().into_owned());
        info.status = "running".into();
        state.store.save_session(&info).unwrap();

        let mut tasks_src = Vec::with_capacity(700);
        let mut raw_tasks = Vec::with_capacity(700);
        {
            let mut conn = state.store.0.lock().unwrap();
            let tx = conn.transaction().unwrap();
            for i in 1..=700usize {
                let status = if i <= 680 { "done" } else { "running" };
                let mut t = sample_task(&team.id, &format!("tk-{i:04}"), "s-m1", status);
                t.code = format!("T{i:03}");
                write_task(&tx, &t, None).unwrap();
                raw_tasks.push(serde_json::to_value(&t).unwrap());
                tasks_src.push(t);
            }
            // 寫入 20,000 筆合成時間線事件（含 20 筆 task_progress 與 10 筆 heartbeatReminder）。
            for i in 1..=19_970usize {
                tx.execute(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES (?1, 'member_update', 's-m1', ?2, ?3, ?4)",
                    params![
                        team.id,
                        format!("tk-{:04}", (i % 700) + 1),
                        r#"{"text":"合成时间线事件记录，用于量测查询耗时"}"#,
                        (1_700_000_000_000u64 + i as u64) as i64,
                    ],
                )
                .unwrap();
            }
            for i in 681..=700usize {
                tx.execute(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES (?1, 'task_progress', 's-m1', ?2, ?3, ?4)",
                    params![
                        team.id,
                        format!("tk-{i:04}"),
                        format!(r#"{{"text":"任务 T{i:03} 进度","attemptId":"a-{i}"}}"#),
                        (1_700_000_100_000u64 + i as u64) as i64,
                    ],
                )
                .unwrap();
            }
            for i in 681..=690usize {
                tx.execute(
                    "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                     VALUES (?1, 'system', 's-m1', ?2, ?3, ?4)",
                    params![
                        team.id,
                        format!("tk-{i:04}"),
                        format!(r#"{{"text":"已提醒","heartbeatReminder":true,"attemptId":"a-{i}"}}"#),
                        (1_700_000_200_000u64 + i as u64) as i64,
                    ],
                )
                .unwrap();
            }
            tx.commit().unwrap();
        }
        // 只替 20 個進行中任務建交接檔。
        for i in 681..=700usize {
            std::fs::write(
                project_dir.join(format!(".tap-code/handoff/T{i:03}.md")),
                format!("# T{i:03} 交接\n内容\n"),
            )
            .unwrap();
        }

        // A. 改動後：使用部分索引與未設規則快速路徑（clone 放在計時外，只量 with_task_heartbeat 本身）。
        let input_no_rule = raw_tasks.clone();
        let t0 = Instant::now();
        let no_rule = with_task_heartbeat(
            &state.sessions,
            &state.store,
            &team,
            &rules::HeartbeatRules::default(),
            &tasks_src,
            input_no_rule,
        )
        .unwrap();
        let after_no_rule_us = t0.elapsed().as_micros();
        assert_eq!(no_rule.len(), 700);
        assert_eq!(no_rule[699]["latestProgress"]["text"], "任务 T700 进度");
        assert!(no_rule[699]["handoff"].is_null());

        let enabled = rules::HeartbeatRules {
            progress_minutes: Some(10),
            handoff_path: Some(".tap-code/handoff/{task}.md".into()),
            ..Default::default()
        };
        let input_with_rule = raw_tasks.clone();
        let t1 = Instant::now();
        let with_rule = with_task_heartbeat(
            &state.sessions,
            &state.store,
            &team,
            &enabled,
            &tasks_src,
            input_with_rule,
        )
        .unwrap();
        let after_with_rule_us = t1.elapsed().as_micros();
        assert_eq!(with_rule[699]["latestProgress"]["text"], "任务 T700 进度");
        assert_eq!(with_rule[699]["handoff"]["firstLine"], "# T700 交接");
        assert!(with_rule[0]["handoff"].is_null());

        let (after_progress_us, after_reminded_us) = {
            let conn = state.store.0.lock().unwrap();
            let t_p = Instant::now();
            let p = load_latest_progress(&conn, &team.id).unwrap();
            let p_us = t_p.elapsed().as_micros();
            assert_eq!(p.len(), 20);
            let t_r = Instant::now();
            let r = load_reminded_attempts(&conn, &team.id).unwrap();
            let r_us = t_r.elapsed().as_micros();
            assert_eq!(r.attempts.len(), 10);
            (p_us, r_us)
        };

        // B. 模擬改動前（刪除兩個部分索引後全表掃描，以及替全部 700 個任務掃交接檔）。
        let (before_progress_us, before_reminded_us) = {
            let conn = state.store.0.lock().unwrap();
            conn.execute_batch(
                "DROP INDEX idx_team_task_progress;
                 DROP INDEX idx_team_heartbeat_reminder;",
            )
            .unwrap();
            let t_p = Instant::now();
            let p = load_latest_progress(&conn, &team.id).unwrap();
            let p_us = t_p.elapsed().as_micros();
            assert_eq!(p.len(), 20);
            let t_r = Instant::now();
            let r = load_reminded_attempts(&conn, &team.id).unwrap();
            let r_us = t_r.elapsed().as_micros();
            assert_eq!(r.attempts.len(), 10);
            (p_us, r_us)
        };
        let t_old_handoff = Instant::now();
        for t in &tasks_src {
            let _ = read_handoff_preview(&project_dir, ".tap-code/handoff/{task}.md", &t.code);
        }
        let before_all_700_handoff_us = t_old_handoff.elapsed().as_micros();

        println!(
            "BENCH_T776(20k_events,700_tasks): before_progress={}us before_reminded={}us before_700_handoff={}us | after_no_rule={}us after_with_rule={}us after_progress={}us after_reminded={}us",
            before_progress_us,
            before_reminded_us,
            before_all_700_handoff_us,
            after_no_rule_us,
            after_with_rule_us,
            after_progress_us,
            after_reminded_us,
        );
    }
}
