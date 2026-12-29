//! 團隊看守的事故、期限與人工處置。此層只記錄事實，不排統籌通知、不代替使用者重送。

use super::*;
use axum::{body::Bytes, extract::Query};
use rusqlite::Connection;

pub(super) const CONCLUSION_GRACE: u64 = 5_000;
const APPROVAL_GRACE: u64 = 300_000;
const INTERRUPTED_GRACE: u64 = 5_000;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Profile {
    #[default]
    Standard,
    Relaxed,
}

impl Profile {
    pub(super) fn from_db(value: &str) -> Self {
        if value == "relaxed" {
            Self::Relaxed
        } else {
            Self::Standard
        }
    }
    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Relaxed => "relaxed",
        }
    }
    fn startup(self) -> u64 {
        if self == Self::Standard {
            60_000
        } else {
            120_000
        }
    }
    fn progress(self) -> u64 {
        if self == Self::Standard {
            900_000
        } else {
            1_800_000
        }
    }
    pub(super) fn no_progress_ms(self) -> u64 {
        self.progress()
    }
}

pub(super) fn present<'de, D: serde::Deserializer<'de>>(
    decoder: D,
) -> std::result::Result<Option<Value>, D::Error> {
    Value::deserialize(decoder).map(Some)
}

pub(super) fn parse_profile(value: Option<Value>) -> std::result::Result<Option<Profile>, Error> {
    value
        .map(|value| match value.as_str() {
            Some("standard") => Ok(Profile::Standard),
            Some("relaxed") => Ok(Profile::Relaxed),
            _ => Err(Error::Profile),
        })
        .transpose()
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Kind {
    RoundLimit,
    AwaitingApproval,
    Exited,
    Disconnected,
    Sleeping,
    NoConclusion,
    NotStarted,
    SendFailed,
    AwaitingAnswer,
    NoProgress,
    AwaitingInstruction,
}

impl Kind {
    pub(super) fn priority(self) -> u8 {
        self as u8
    }
    fn key(self) -> &'static str {
        match self {
            Self::RoundLimit => "roundLimit",
            Self::AwaitingApproval => "awaitingApproval",
            Self::Exited => "exited",
            Self::Disconnected => "disconnected",
            Self::Sleeping => "sleeping",
            Self::NoConclusion => "noConclusion",
            Self::NotStarted => "notStarted",
            Self::SendFailed => "sendFailed",
            Self::AwaitingAnswer => "awaitingAnswer",
            Self::NoProgress => "noProgress",
            Self::AwaitingInstruction => "awaitingInstruction",
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Attention {
    pub(super) id: String,
    pub(super) task_id: String,
    pub(super) attempt_id: String,
    pub(super) session_id: Option<String>,
    pub(super) kind: Kind,
    pub(super) since: u64,
    last_progress_at: Option<u64>,
    evidence_level: String,
    delivery_state: String,
    pub(super) reason: String,
    actions: Vec<String>,
    pub(super) approval_id: Option<String>,
    reply_key: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pending_leader_notices: usize,
    oldest_pending_at: Option<u64>,
    leader_block_reason: Option<&'static str>,
}

impl Summary {
    /// 統籌確有待送達看守通知，且因離線、未設定或佇列失敗而無法接收（休眠由後端自動喚醒一次，不計入）。
    pub(super) fn is_leader_unavailable(&self) -> bool {
        self.pending_leader_notices > 0
            && matches!(
                self.leader_block_reason,
                Some("offline" | "missing" | "queueFailed")
            )
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Rounds {
    used: u32,
    limit: u32,
    cycle_id: String,
    paused_by_limit: bool,
}

fn rounds(db: &Connection, team: &str, task: &str, attempt: Option<&str>) -> Result<Rounds> {
    let cycle: Option<String> = db.query_row("SELECT cycle_id FROM team_watchdog_cycles WHERE team_id=?1 AND task_id=?2 AND attempt_id=?3",
        params![team,task,attempt],|r|r.get(0)).optional()?;
    let cycle_id = cycle.unwrap_or_else(|| attempt.unwrap_or(task).into());
    let (used, paused_by_limit) = db.query_row("SELECT COUNT(*), EXISTS(SELECT 1 FROM team_watchdog_incidents i JOIN team_tasks t ON t.id=i.task_id AND t.team_id=i.team_id
        WHERE i.id=?4 AND i.resolved_at IS NULL AND t.status='blocked') FROM team_notice_round_receipts WHERE team_id=?1 AND task_id=?2 AND cycle_id=?3",
        params![team,task,cycle_id,format!("{cycle_id}:roundLimit")], |r| Ok((r.get(0)?,r.get(1)?)))?;
    Ok(Rounds {
        used,
        limit: notice::TASK_NOTICE_LIMIT,
        cycle_id,
        paused_by_limit,
    })
}

pub(super) fn has_receipt(
    db: &Connection,
    team: &str,
    task: &str,
    cycle: &str,
    key: &str,
) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM team_notice_round_receipts
         WHERE team_id=?1 AND task_id=?2 AND cycle_id=?3 AND conclusion_key=?4)",
        params![team, task, cycle, key],
        |r| r.get::<_, bool>(0),
    )?)
}

pub(super) fn can_count(
    db: &Connection,
    team: &str,
    task: &str,
    attempt: &str,
    cycle: &str,
    key: &str,
) -> Result<bool> {
    let current = latest(db, team, task)?;
    if current.as_deref() != Some(attempt) {
        return Ok(false);
    }
    let rounds = rounds(db, team, task, Some(attempt))?;
    if rounds.cycle_id != cycle || rounds.used >= rounds.limit {
        return Ok(false);
    }
    Ok(!has_receipt(db, team, task, cycle, key)?)
}

/// 既有通知寫入的收據是唯一扣數點。重查目前週期及狀態，舊佇列不能暫停接替後的任務。
pub(super) fn record_notice_rounds(
    db: &Connection,
    team: &str,
    queue: &str,
    payload: &Value,
    at: u64,
) -> Result<()> {
    for entry in payload["entries"].as_array().into_iter().flatten() {
        if entry["kind"] != "turn" || entry["progress"] == true {
            continue;
        }
        let (Some(task), Some(attempt), Some(cycle), Some(key)) = (
            entry["taskId"].as_str(),
            entry["attemptId"].as_str(),
            entry["cycleId"].as_str(),
            entry["conclusionKey"].as_str(),
        ) else {
            continue;
        };
        if !can_count(db, team, task, attempt, cycle, key)? {
            continue;
        }
        let Some((code,title,session,status))=db.query_row("SELECT code,title,assignee_session_id,status FROM team_tasks WHERE team_id=?1 AND id=?2",
            params![team,task],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,Option<String>>(2)?,r.get::<_,String>(3)?))).optional()? else {continue;};
        if status == "cancelled" || status == "blocked" {
            continue;
        }
        let inserted=db.execute("INSERT OR IGNORE INTO team_notice_round_receipts(team_id,task_id,cycle_id,conclusion_key,queue_id,delivered_at) VALUES(?1,?2,?3,?4,?5,?6)",
            params![team,task,cycle,key,queue,at])?;
        if inserted == 0
            || status != "running"
            || rounds(db, team, task, Some(attempt))?.used != notice::TASK_NOTICE_LIMIT
        {
            continue;
        }
        if db.execute("UPDATE team_tasks SET status='blocked',updated_at=?3 WHERE team_id=?1 AND id=?2 AND status='running'",params![team,task,at])?==0 {continue;}
        let id = format!("{cycle}:roundLimit");
        let reason = format!("任务 {code} 已连续 3 轮通知统筹仍未完成，已暂停。");
        let attention = Attention {
            id: id.clone(),
            task_id: task.into(),
            attempt_id: attempt.into(),
            session_id: session.clone(),
            kind: Kind::RoundLimit,
            since: at,
            last_progress_at: None,
            evidence_level: "confirmed".into(),
            delivery_state: "none".into(),
            reason: reason.clone(),
            actions: vec!["remind".into()],
            approval_id: None,
            reply_key: None,
        };
        // 明確恢復後可再達上限，前一計數週期的卡和待處理事件仍留在時間線。
        db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data,episode)
            SELECT ?1,?2,?3,?4,'roundLimit',?5,?6,COALESCE(MAX(episode),0)+1 FROM team_watchdog_incidents
            WHERE team_id=?2 AND task_id=?3 AND attempt_id=?4 AND kind='roundLimit'",
            params![id,team,task,attempt,at,serde_json::to_string(&attention)?])?;
        outbox::pause(db, team, &id, at)?;
        insert_event(
            db,
            team,
            "task_blocked",
            session.as_deref(),
            Some(task),
            json!({"incidentId":id,"text":reason,"summary":reason,"taskCode":code,"taskTitle":title,"status":"blocked"}),
        )?;
        publish_event(db, team, &attention, "opened", Some("taskPaused"))?;
    }
    Ok(())
}

/// 明確恢復只開新週期，不重送正文。清除既有驗收標記，之後只接受新的結論。
pub(super) fn reopen(db: &Connection, task: &TeamTask, at: u64) -> Result<()> {
    let Some(attempt) = latest(db, &task.team_id, &task.id)? else {
        return Ok(());
    };
    for prior in open_incidents(db, &task.team_id)?
        .iter()
        .filter(|row| row.task_id == task.id)
    {
        db.execute(
            "UPDATE team_watchdog_incidents SET resolved_at=?2 WHERE id=?1",
            params![prior.id, at],
        )?;
        publish(db, &task.team_id, prior, "resolved")?;
    }
    db.execute("INSERT INTO team_watchdog_cycles(team_id,task_id,attempt_id,cycle_id) VALUES(?1,?2,?3,?4)
        ON CONFLICT(team_id,task_id) DO UPDATE SET attempt_id=excluded.attempt_id,cycle_id=excluded.cycle_id",
        params![task.team_id,task.id,attempt,Uuid::new_v4().to_string()])?;
    db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at) VALUES(?1,?2,?3)
        ON CONFLICT(attempt_id) DO UPDATE SET progress_at=excluded.progress_at,reply_key=NULL,conclusion_key=NULL,concluded_at=NULL,report_kind=NULL",
        params![attempt,task.team_id,at])?;
    Ok(())
}

#[derive(Debug, Default)]
struct Work {
    report_kind: Option<String>,
    progress_at: Option<u64>,
    open: bool,
    inherits_input: bool,
    reply: Option<String>,
    conclusion: Option<String>,
    concluded_at: Option<u64>,
}

fn work(db: &Connection, id: &str) -> Result<Work> {
    Ok(db.query_row("SELECT progress_at,turn_open,reply_key,conclusion_key,inherits_input,concluded_at,report_kind FROM team_watchdog_work WHERE attempt_id=?1",
        [id], |r| Ok(Work { progress_at:r.get(0)?, open:r.get(1)?, reply:r.get(2)?, conclusion:r.get(3)?, inherits_input:r.get(4)?, concluded_at:r.get(5)?, report_kind:r.get(6)? }))
        .optional()?.unwrap_or_default())
}

fn latest(db: &Connection, team: &str, task: &str) -> Result<Option<String>> {
    Ok(db.query_row("SELECT id FROM team_task_attempts WHERE team_id=?1 AND task_id=?2 ORDER BY rowid DESC LIMIT 1",
            params![team,task], |r|r.get(0)).optional()?)
}

/// 持久保存會話的活動時鐘；逾時判斷可共用，接手、結論與驗收仍只用各自的派工證據。
pub(super) fn record_native_activity(store: &Store, session: &str, at: u64) -> Result<()> {
    store.0.lock().unwrap().execute(
        "UPDATE team_members SET watchdog_progress_at=?2
        WHERE session_id=?1 AND joined_at<=?2 AND COALESCE(watchdog_progress_at,0)<?2",
        params![session, at],
    )?;
    Ok(())
}

/// 更新已歸屬原生 User 界線內的進展；回顯與狀態心跳不經這裡。
pub(super) fn native_progress(
    db: &Connection,
    attempt: &str,
    key: &str,
    user_at: u64,
    fresh: bool,
    skipped: bool,
    events: &[(u64, transcript::Event)],
) -> Result<()> {
    use transcript::Event;
    let mut entry = work(db, attempt)?;
    if skipped {
        entry.open = false;
        entry.inherits_input = false;
    }
    let mut progress = entry.progress_at;
    let mut begun = !fresh;
    for (offset, event) in events {
        match event {
            Event::User { uuid, at, .. } | Event::Queued { uuid, at, .. } => {
                let matches = *at == Some(user_at)
                    && uuid.as_ref().is_some_and(|id| format!("user:{id}") == key);
                // 無 UUID 時，呼叫端用該行的位元組位置核對。
                let matches = matches
                    || (*at == Some(user_at)
                        && uuid.is_none()
                        && key == format!("user:{user_at}:{offset}"));
                if matches {
                    if !begun {
                        begun = true;
                        entry.open = true;
                        entry.inherits_input = true;
                        progress = progress.max(Some(user_at));
                    }
                } else if at.is_none_or(|at| at >= user_at) {
                    entry.open = false;
                    entry.inherits_input = false;
                }
            }
            Event::Turn { at, .. } if at.is_none_or(|at| at >= user_at) => entry.open = false,
            Event::Command { .. } => {
                entry.open = false;
                entry.inherits_input = false;
            }
            // 背景事件可能自己開下一輪；未看到新的使用者輸入前，仍屬同一次派工。
            Event::Notice { at: Some(at), .. } if entry.inherits_input && *at >= user_at => {
                entry.open = true;
                progress = progress.max(Some(*at));
            }
            Event::Assistant {
                uuid,
                at: Some(at),
                text,
                ..
            } if entry.inherits_input && *at >= user_at => {
                entry.open = true;
                progress = progress.max(Some(*at));
                if !text.trim().is_empty() {
                    entry.reply.clone_from(uuid);
                }
            }
            Event::Tool { at: Some(at), .. } | Event::Result { at: Some(at), .. }
                if entry.inherits_input && *at >= user_at =>
            {
                entry.open = true;
                progress = progress.max(Some(*at));
            }
            _ => {}
        }
    }
    db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at,turn_open,reply_key,inherits_input)
         SELECT id,team_id,?2,?3,?4,?5 FROM team_task_attempts WHERE id=?1
         ON CONFLICT(attempt_id) DO UPDATE SET progress_at=excluded.progress_at,turn_open=excluded.turn_open,reply_key=excluded.reply_key,inherits_input=excluded.inherits_input",
        params![attempt,progress,entry.open,entry.reply,entry.inherits_input])?;
    Ok(())
}

/// 顯式有 taskId 的匯報才可歸屬。統籌更新狀態不冒充成員的工作成果。
pub(super) fn reported(
    db: &Connection,
    task: &TeamTask,
    session: &str,
    status: Option<&str>,
    summary: &str,
    unfinished: bool,
    at: u64,
) -> Result<Value> {
    if task.assignee_session_id.as_deref() != Some(session)
        || matches!(task.status.as_str(), "done" | "cancelled")
    {
        return Ok(json!({"workKind":"progress"}));
    }
    db.execute(
        "UPDATE team_members SET watchdog_progress_at=?3
        WHERE team_id=?1 AND session_id=?2 AND COALESCE(watchdog_progress_at,0)<?3",
        params![task.team_id, session, at],
    )?;
    let Some(attempt) = latest(db, &task.team_id, &task.id)? else {
        return Ok(json!({"workKind":"progress"}));
    };
    let conclusion = !unfinished && (status.is_none() || status == Some("done"));
    if status == Some("running") || conclusion {
        db.execute(
            "DELETE FROM team_watchdog_reminders WHERE team_id=?1 AND attempt_id=?2",
            params![task.team_id, attempt],
        )?;
    }
    let kind = if conclusion { "conclusion" } else { "progress" };
    let cycle = rounds(db, &task.team_id, &task.id, Some(&attempt))?.cycle_id;
    let entry = work(db, &attempt)?;
    let key = conclusion.then(|| {
        if entry.inherits_input && (entry.open || entry.reply.is_some()) {
            entry
                .conclusion
                .unwrap_or_else(|| format!("native:{attempt}:{cycle}"))
        } else {
            format!("report:{attempt}:{}", attempts::digest(summary))
        }
    });
    db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at,report_kind,conclusion_key,concluded_at)
        VALUES(?1,?2,?3,?4,?5,CASE WHEN ?5 IS NOT NULL THEN ?3 END) ON CONFLICT(attempt_id) DO UPDATE SET
        progress_at=MAX(COALESCE(progress_at,0),excluded.progress_at),report_kind=excluded.report_kind,
        conclusion_key=COALESCE(excluded.conclusion_key,conclusion_key),
        concluded_at=COALESCE(excluded.concluded_at,concluded_at)", params![attempt,task.team_id,at,kind,key])?;
    Ok(
        json!({"workKind":kind,"workTaskId":task.id,"attemptId":attempt,"cycleId":cycle,"conclusionKey":key}),
    )
}

/// 回合卡保留舊投影欄位；另標示這一次的證據與驗收鍵，供第③步判斷是否扣輪。
pub(super) fn projected(
    db: &Connection,
    team: &str,
    session: &str,
    reply: &str,
    unfinished: bool,
) -> Result<Value> {
    let row: Option<(String,String,Option<String>)>=db.query_row("SELECT a.id,a.task_id,w.conclusion_key FROM team_watchdog_work w
        JOIN team_task_attempts a ON a.id=w.attempt_id JOIN team_tasks t ON t.id=a.task_id AND t.team_id=a.team_id
        WHERE a.team_id=?1 AND a.session_id=?2 AND w.reply_key=?3 AND t.assignee_session_id=?2
        AND t.queue_id=a.queue_id AND t.status IN ('pending','running','waiting_approval')
        AND a.id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)",params![team,session,reply],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
    let Some((attempt, task, prior)) = row else {
        return Ok(json!({"workKind":"progress"}));
    };
    let final_work = !unfinished;
    let cycle = rounds(db, team, &task, Some(&attempt))?.cycle_id;
    let key = final_work.then(|| prior.unwrap_or_else(|| format!("native:{attempt}:{cycle}")));
    if let Some(key) = &key {
        db.execute(
            "UPDATE team_watchdog_work SET conclusion_key=?2,concluded_at=?3 WHERE attempt_id=?1",
            params![attempt, key, now()],
        )?;
    }
    Ok(
        json!({"workKind":if final_work {"conclusion"} else {"progress"},"attemptId":attempt,"workTaskId":task,"cycleId":cycle,"conclusionKey":key}),
    )
}

/// 回報完成後第一個有結論的回合可沿用回報鍵的時間上限（10 分鐘）：超過代表原先那一輪的結束可能漏記，
/// 後續對話（例如很久之後的 `@成员`）改走 `conclude_current`，不再套用「完成回报的补充」。
pub(super) const REPORTED_TURN_WINDOW_MS: u64 = 10 * 60 * 1_000;

/// 成員已透過 `team report --status done` 回報完成且尚未驗收時，回報之後 10 分鐘內第一個有結論的回合
/// 沿用同一次回報寫入的 `team_watchdog_work.conclusion_key`（須與該筆 `task_done` 事件本身的 `conclusionKey` 一致），
/// 讓既有收據機制涵蓋未送出合併、佇列中等待、已送達與重啟等所有狀態；其餘情況回傳 `None` 照舊處理。
pub(super) fn reported_turn(
    db: &Connection,
    task: &TeamTask,
    session: &str,
    at: u64,
) -> Result<Option<Value>> {
    if task.status != "done" || task.assignee_session_id.as_deref() != Some(session) {
        return Ok(None);
    }
    let Some(attempt) = latest(db, &task.team_id, &task.id)? else {
        return Ok(None);
    };
    let row: Option<(Option<String>, Option<String>)> = db
        .query_row(
            "SELECT conclusion_key, report_kind FROM team_watchdog_work WHERE attempt_id=?1",
            [&attempt],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let Some((Some(key), Some(kind))) = row else {
        return Ok(None);
    };
    if kind != "conclusion" {
        return Ok(None);
    }
    let done_row: Option<(i64, i64, Option<String>, String)> = db
        .query_row(
            "SELECT seq, created_at, session_id, payload_json FROM team_events
             WHERE team_id=?1 AND task_id=?2 AND kind='task_done'
             ORDER BY seq DESC LIMIT 1",
            params![task.team_id, task.id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?;
    let Some((done_seq, done_at, done_session, payload_raw)) = done_row else {
        return Ok(None);
    };
    // 最新一筆 `task_done` 須為成員自己（若已由統籌驗收則不得沿用）。
    if done_session.as_deref() != Some(session) {
        return Ok(None);
    }
    // 超過 10 分鐘不再當成「回報後第一輪」，改走 `conclude_current`。
    let done_at = u64::try_from(done_at).unwrap_or(0);
    if at.saturating_sub(done_at) > REPORTED_TURN_WINDOW_MS {
        return Ok(None);
    }
    // 核對這筆 `task_done` 事件本身的 `conclusionKey`，與 `team_watchdog_work.conclusion_key` 相同才沿用；
    // 不帶 `--task` 的完成回報不會寫入 `conclusionKey`，回傳 `None` 避免沿用更早那次回報的鍵。
    let event_key = serde_json::from_str::<Value>(&payload_raw)
        .ok()
        .and_then(|v| v["conclusionKey"].as_str().map(str::to_string));
    if event_key.as_deref() != Some(key.as_str()) {
        return Ok(None);
    }
    // 只限回報完成之後第一個有結論的回合；之後使用者 @成员 或其他來回照舊送出。
    let first: bool = db.query_row(
        "SELECT NOT EXISTS(
            SELECT 1 FROM team_events m
            WHERE m.team_id=?1 AND m.session_id=?2 AND m.kind='member_update'
              AND m.seq>?3
              AND CASE WHEN json_valid(m.payload_json)
                       THEN json_extract(m.payload_json, '$.workKind') END = 'conclusion'
        )",
        params![task.team_id, session, done_seq],
        |r| r.get(0),
    )?;
    if !first {
        return Ok(None);
    }
    let cycle = rounds(db, &task.team_id, &task.id, Some(&attempt))?.cycle_id;
    Ok(Some(json!({
        "workKind": "conclusion",
        "workTaskId": task.id,
        "attemptId": attempt,
        "cycleId": cycle,
        "conclusionKey": key,
    })))
}

/// 成員本輪（上一筆自己的 `member_update` 之後，排除系統分派提示）若剛把某項任務標成完成，
/// 且該任務目前仍有延後中的完成通知（位於 `held_task_ids`），回傳最近標成完成的那一項任務 ID。
/// 若該成員另有其他任務在該筆 `task_done` 之後才送達，則不套用優先歸屬（交回 `turn_task` 與原生歸屬處理），
/// 避免把後續派送任務的回合內容錯歸進先前已完成的任務。
pub(super) fn recent_done_task(
    db: &Connection,
    team: &str,
    session: &str,
    held_task_ids: &HashSet<String>,
) -> Result<Option<String>> {
    if held_task_ids.is_empty() {
        return Ok(None);
    }
    let last_update_seq: i64 = db.query_row(
        "SELECT COALESCE(MAX(seq), 0) FROM team_events
         WHERE team_id=?1 AND session_id=?2 AND kind='member_update'
           AND COALESCE(CASE WHEN json_valid(payload_json)
                             THEN json_extract(payload_json, '$.text') END, '') NOT LIKE '已将任务 %'",
        params![team, session],
        |r| r.get(0),
    )?;
    let mut stmt = db.prepare_cached(
        "SELECT seq, task_id, created_at FROM team_events
         WHERE team_id=?1 AND session_id=?2 AND kind='task_done'
           AND seq>?3 AND task_id IS NOT NULL
         ORDER BY seq DESC",
    )?;
    let rows = stmt.query_map(params![team, session, last_update_seq], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })?;
    let mut candidate = None;
    for row in rows {
        let (done_seq, task_id, done_at) = row?;
        if held_task_ids.contains(&task_id) {
            candidate = Some((done_seq, task_id, done_at));
            break;
        }
    }
    let Some((done_seq, task_id, done_at)) = candidate else {
        return Ok(None);
    };
    let has_later_delivered: bool = db.query_row(
        "SELECT EXISTS(
            SELECT 1 FROM team_tasks t
            WHERE t.team_id=?1
              AND t.assignee_session_id=?2
              AND t.id!=?3
              AND t.status!='cancelled'
              AND t.delivered_at IS NOT NULL
              AND (
                  t.delivered_at > ?4
                  OR (
                      t.delivered_at = ?4
                      AND EXISTS(
                          SELECT 1 FROM team_events e
                          WHERE e.team_id=?1 AND e.task_id=t.id AND e.seq>?5
                      )
                  )
              )
        )",
        params![team, session, task_id, done_at, done_seq],
        |r| r.get(0),
    )?;
    if has_later_delivered {
        return Ok(None);
    }
    Ok(Some(task_id))
}

/// 只查詢該成員目前是否有「主動回報 `running` 後尚未寫出結論」的執行中任務候選（以 `+t.created_at` 避免查詢規劃器
/// 為了省排序而改走 `idx_team_tasks_team` 倒掃全部已完成任務，強制命中部分索引 `team_watchdog_active_tasks`，
/// 不掃描已完成任務、也不讀取 `prompt` 欄位）。
pub(super) const SQL_UNNOTIFIED_RUNNING_CANDIDATE: &str = "
    SELECT t.id, a.id, w.progress_at
    FROM team_tasks t
    JOIN team_task_attempts a
      ON a.id = (
          SELECT id FROM team_task_attempts
          WHERE team_id = t.team_id AND task_id = t.id
          ORDER BY rowid DESC LIMIT 1
      )
    JOIN team_watchdog_work w
      ON w.attempt_id = a.id
    WHERE t.team_id = ?1
      AND t.status IN ('pending', 'running', 'waiting_approval', 'blocked')
      AND t.status = 'running'
      AND t.assignee_session_id = ?2
      AND w.report_kind = 'progress'
      AND w.progress_at IS NOT NULL
      AND (w.concluded_at IS NULL OR w.concluded_at < w.progress_at)
    ORDER BY +t.created_at DESC, +t.rowid DESC
    LIMIT 1";

/// 鎖外輕量檢查：成員空閒且距離進入 Idle 與回報 `running` 均已滿 `CONCLUSION_GRACE`（5 秒）時，
/// 判斷是否存在尚未通知統籌的 `running` 進度候選。沒有候選時完全不取團隊寫鎖、不讀任務清單。
pub(super) fn has_unnotified_running_candidate(
    store: &Store,
    team_id: &str,
    session_id: &str,
    idle_since: u64,
    at: u64,
) -> bool {
    if at.saturating_sub(idle_since) < CONCLUSION_GRACE {
        return false;
    }
    let db = store.0.lock().unwrap();
    let Ok(mut stmt) = db.prepare_cached(SQL_UNNOTIFIED_RUNNING_CANDIDATE) else {
        return false;
    };
    let found: Option<(String, String, u64)> = stmt
        .query_row(params![team_id, session_id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .optional()
        .ok()
        .flatten();
    found.is_some_and(|(_, _, progress_at)| {
        at.saturating_sub(idle_since.max(progress_at)) >= CONCLUSION_GRACE
    })
}

/// 成員主動執行 `team report --status running` 後若停在 Idle 滿 `CONCLUSION_GRACE`（無背景工作、無進行中驗證）
/// 且本輪未再寫出新回覆結論，在團隊寫鎖內再次核對同一條件並只讀取該單一任務，補記一次結論時間戳供通知統籌
/// （保留 `report_kind = 'progress'` 以維持看守的 `AwaitingInstruction`）。
pub(super) fn conclude_unnotified_running_report(
    store: &Store,
    team_id: &str,
    session_id: &str,
    idle_since: u64,
    at: u64,
) -> Result<Option<(TeamTask, String)>> {
    if at.saturating_sub(idle_since) < CONCLUSION_GRACE {
        return Ok(None);
    }
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let candidate: Option<(String, String, u64)> = tx
        .prepare_cached(SQL_UNNOTIFIED_RUNNING_CANDIDATE)?
        .query_row(params![team_id, session_id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .optional()?;
    let Some((task_id, attempt, progress_at)) = candidate else {
        return Ok(None);
    };
    if at.saturating_sub(idle_since.max(progress_at)) < CONCLUSION_GRACE {
        return Ok(None);
    }
    let raw_payload: Option<String> = tx
        .query_row(
            "SELECT payload_json FROM team_events
             WHERE team_id = ?1 AND task_id = ?2 AND session_id = ?3 AND kind = 'task_progress'
             ORDER BY seq DESC LIMIT 1",
            params![team_id, task_id, session_id],
            |r| r.get(0),
        )
        .optional()?;
    let Some(raw) = raw_payload else {
        return Ok(None);
    };
    let text = serde_json::from_str::<Value>(&raw)
        .ok()
        .and_then(|v| {
            v["text"]
                .as_str()
                .or_else(|| v["summary"].as_str())
                .map(str::to_string)
        })
        .unwrap_or_default();
    if text.trim().is_empty() {
        return Ok(None);
    }
    let Some(task) = read_task_by_id(&tx, team_id, &task_id)? else {
        return Ok(None);
    };
    let concluded_at = at.max(progress_at);
    let fallback_key = format!("running-stop:{attempt}:{progress_at}");
    tx.execute(
        "UPDATE team_watchdog_work
         SET conclusion_key = COALESCE(conclusion_key, ?2),
             concluded_at = ?3
         WHERE attempt_id = ?1",
        params![attempt, fallback_key, concluded_at],
    )?;
    tx.commit()?;
    Ok(Some((task, text)))
}

/// 原生歸屬不足時保留統籌原有的驗收流程。這是目前任務的推定結論，不填原生收據欄位。
pub(super) fn conclude_current(
    db: &Connection,
    task: &TeamTask,
    reply: &str,
    at: u64,
) -> Result<Value> {
    if let Some(session) = &task.assignee_session_id {
        if matches!(task.status.as_str(), "running" | "waiting_approval") {
            legacy_attempt(db, &task.team_id, session, at)?;
        }
        if let Some(attempt) = latest(db, &task.team_id, &task.id)? {
            db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at,conclusion_key,concluded_at)
                VALUES(?1,?2,?3,?4,?3) ON CONFLICT(attempt_id) DO UPDATE SET
                conclusion_key=COALESCE(conclusion_key,excluded.conclusion_key),concluded_at=excluded.concluded_at",
                params![attempt,task.team_id,at,format!("inferred:{reply}")])?;
        }
    }
    Ok(json!({"workKind":"conclusion","workTaskId":task.id}))
}

fn legacy_attempt(db: &Connection, team: &str, session: &str, at: u64) -> Result<()> {
    db.execute(LEGACY_ATTEMPTS, params![team, at, Some(session)])?;
    Ok(())
}

const LEGACY_ATTEMPTS:&str="INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state)
    SELECT 'legacy:'||t.id,t.team_id,t.id,t.assignee_session_id,COALESCE(t.queue_id,'legacy:'||t.id),'legacy','',?2,'legacy'
    FROM team_tasks t WHERE t.team_id=?1 AND t.assignee_session_id IS NOT NULL AND (?3 IS NULL OR t.assignee_session_id=?3)
    AND t.status IN ('running','waiting_approval') AND NOT EXISTS(SELECT 1 FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id)";

#[derive(Debug)]
struct Candidate {
    attempt_order: i64,
    reminder_queue: Option<String>,
    id: String,
    task: String,
    session: String,
    queue: String,
    code: String,
    phase: String,
    queued: u64,
    written: Option<u64>,
    started: Option<u64>,
    finished: Option<u64>,
    confirmed: Option<u64>,
    no_progress_resolved_at: Option<u64>,
    work: Work,
    status: String,
}

fn candidates(store: &Store, team: &str, at: u64) -> Result<Vec<Candidate>> {
    let db = store.0.lock().unwrap();
    // 舊進行中任務從本次觀察起算；這筆沒有寫入或接手收據。
    db.execute(LEGACY_ATTEMPTS, params![team, at, Option::<&str>::None])?;
    let mut stmt=db.prepare_cached("SELECT a.id,t.id,t.assignee_session_id,a.queue_id,t.code,a.write_state,a.queued_at,a.written_at,
        a.write_started_at,a.write_finished_at,a.confirmed_at,w.progress_at,w.turn_open,w.reply_key,w.conclusion_key,t.status,w.concluded_at,
        (SELECT MAX(i.resolved_at) FROM team_watchdog_incidents i WHERE i.team_id=t.team_id AND i.task_id=t.id AND i.attempt_id=a.id AND i.kind='noProgress'),w.report_kind,a.rowid,(SELECT r.queue_id FROM team_watchdog_reminders r WHERE r.attempt_id=a.id)
        FROM team_tasks t JOIN team_task_attempts a ON a.id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)
        LEFT JOIN team_watchdog_work w ON w.attempt_id=a.id
        WHERE t.team_id=?1 AND t.assignee_session_id IS NOT NULL AND t.status IN ('pending','running','waiting_approval','blocked')
        AND (t.queue_id=a.queue_id OR (t.queue_id IS NULL AND a.kind='legacy'))")?;
    let rows = stmt.query_map([team], |r| {
        Ok(Candidate {
            attempt_order: r.get(19)?,
            reminder_queue: r.get(20)?,
            id: r.get(0)?,
            task: r.get(1)?,
            session: r.get(2)?,
            queue: r.get(3)?,
            code: r.get(4)?,
            phase: r.get(5)?,
            queued: r.get(6)?,
            written: r.get(7)?,
            started: r.get(8)?,
            finished: r.get(9)?,
            confirmed: r.get(10)?,
            no_progress_resolved_at: r.get(17)?,
            work: Work {
                report_kind: r.get(18)?,
                progress_at: r.get(11)?,
                open: r.get::<_, Option<bool>>(12)?.unwrap_or_default(),
                reply: r.get(13)?,
                conclusion: r.get(14)?,
                concluded_at: r.get(16)?,
                ..Work::default()
            },
            status: r.get(15)?,
        })
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Presence {
    Running,
    Exited,
    Disconnected,
    Sleeping,
    Handoff,
}

struct Observed<'a> {
    presence: Presence,
    cli: CliState,
    idle_since: Option<u64>,
    approval: Option<(&'a str, u64, bool)>,
    verify: bool,
    background: bool,
    quota: bool,
    reminder_in_queue: bool,
    send_failed: Option<bool>,
    member_progress_at: Option<u64>,
    legacy_current: bool,
}

type Finding = (Kind, u64, &'static str, &'static str);

/// SQL 查詢使用相同的有效結論規則（a 是派送，w 是可缺席的工作列）。
pub(super) const EFFECTIVE_CONCLUSION: &str =
    "w.conclusion_key IS NOT NULL AND COALESCE(w.report_kind,'')!='progress'
    AND NOT EXISTS(SELECT 1 FROM team_watchdog_reminders r WHERE r.attempt_id=a.id)";

impl Candidate {
    fn has_effective_conclusion(&self) -> bool {
        self.work.conclusion.is_some()
            && self.work.report_kind.as_deref() != Some("progress")
            && self.reminder_queue.is_none()
    }

    fn member_progress(&self, activity: Option<u64>) -> Option<u64> {
        // 只採用這筆派發開始後的活動，不把成員先前的工作當成新任務的進展。
        let start = self.started.or(self.written).unwrap_or(self.queued);
        activity.filter(|at| *at >= start)
    }
}

fn diagnose(
    task: &Candidate,
    observed: &Observed<'_>,
    profile: Profile,
    at: u64,
) -> Option<Finding> {
    let past = |since: u64, duration: u64| at.saturating_sub(since) >= duration;
    if observed.presence == Presence::Handoff {
        return None;
    }
    let member_progress = task.member_progress(observed.member_progress_at);
    let legacy_progress =
        member_progress.filter(|_| task.phase == "legacy" && observed.legacy_current);
    let progress = task.work.progress_at.max(legacy_progress);
    let reported_progress = task.work.report_kind.as_deref() == Some("progress");
    if let Some(partial) = observed.send_failed.or(match task.phase.as_str() {
        "partial" => Some(true),
        "failed" => Some(false),
        _ => None,
    }) {
        return Some((
            Kind::SendFailed,
            task.finished.unwrap_or(task.queued),
            "confirmed",
            if partial {
                "消息可能仅写入了一部分"
            } else {
                "消息尚未写入"
            },
        ));
    }
    if task.phase == "interrupted"
        && task.confirmed.is_none()
        && task
            .started
            .is_some_and(|start| past(start, INTERRUPTED_GRACE))
    {
        return Some((
            Kind::SendFailed,
            task.started.unwrap_or(task.queued),
            "unknown",
            "发送中断，消息可能已写入",
        ));
    }
    // 原生回合結束可留下推定結論；顯式進度或尚待回報的提醒優先。
    if task.has_effective_conclusion()
        && (task.phase != "legacy" || legacy_progress <= task.work.concluded_at)
    {
        return None;
    }
    if !matches!(task.phase.as_str(), "written" | "interrupted" | "legacy") {
        return None;
    }
    if task.phase == "legacy" && !past(task.queued, profile.startup()) {
        return None;
    }
    let start = task
        .confirmed
        .or(task.written)
        .or(task.started)
        .unwrap_or(task.queued);
    match observed.presence {
        Presence::Exited => {
            return Some((
                Kind::Exited,
                start,
                "confirmed",
                "会话已退出，尚无可归属的汇报",
            ))
        }
        Presence::Disconnected => {
            return Some((
                Kind::Disconnected,
                start,
                "unknown",
                "连接中断，尚无法确认成员状态",
            ))
        }
        Presence::Sleeping if task.confirmed.is_some() => {
            return Some((Kind::Sleeping, start, "confirmed", "成员已休眠，尚未汇报"))
        }
        Presence::Sleeping | Presence::Handoff => return None,
        Presence::Running => {}
    }
    if observed.quota {
        return None;
    }
    if let Some((_, since, question)) = observed.approval {
        return past(since, APPROVAL_GRACE).then_some(if question {
            (Kind::AwaitingAnswer, since, "confirmed", "成员正在等待回答")
        } else {
            (
                Kind::AwaitingApproval,
                since,
                "confirmed",
                "成员正在等待批准",
            )
        });
    }
    if observed.cli == CliState::Waiting {
        return None;
    }
    if task.phase != "legacy" && task.confirmed.is_none() && task.work.progress_at.is_none() {
        return past(start, profile.startup()).then_some((
            Kind::NotStarted,
            start,
            "unknown",
            "尚未确认成员已接手",
        ));
    }
    if task.status == "blocked" || observed.verify {
        return None;
    }
    if !observed.background {
        // 舊資料沒有接手收據；部署時鐘或單獨的忙閒變化不能當作工作進展。
        if task.phase == "legacy"
            && progress.is_none()
            && (observed.cli == CliState::Idle || member_progress.is_none())
        {
            return None;
        }
        if observed.cli == CliState::Idle {
            if observed.reminder_in_queue {
                return None;
            }
            return observed
                .idle_since
                .filter(|idle| task.phase != "legacy" || *idle > task.queued)
                .map(|idle| idle.max(start).max(progress.unwrap_or(0)))
                .filter(|idle| past(*idle, CONCLUSION_GRACE))
                .map(|idle| {
                    if reported_progress {
                        return (
                            Kind::AwaitingInstruction,
                            idle,
                            "confirmed",
                            "成员已汇报进度，正在等待统筹指示",
                        );
                    }
                    (
                        Kind::NoConclusion,
                        idle,
                        "inferred",
                        "原回合已停止，尚无可验收的汇报",
                    )
                });
        }
    }
    if task.phase == "legacy" && progress.is_none() && member_progress.is_none() {
        return None;
    }
    // 最近一次解除也是重新觀察的起點。後端重啟或忙閒切換都不能用舊期限立即重開。
    // 背景工作（Background／後台命令）若逾無進展期限同樣視為卡死，在現有時限內通知統籌。
    let quiet_since = progress
        .max(member_progress)
        .into_iter()
        .chain(task.no_progress_resolved_at)
        .fold(start, u64::max);
    ((observed.cli == CliState::Busy
        || observed.cli == CliState::Background
        || observed.background)
        && past(quiet_since, profile.progress()))
    .then_some((
        Kind::NoProgress,
        quiet_since,
        "inferred",
        "未记录到该任务的新进展",
    ))
}

fn open_incidents(db: &Connection, team: &str) -> Result<Vec<Attention>> {
    let mut stmt = db.prepare_cached(
        "SELECT data FROM team_watchdog_incidents WHERE team_id=?1 AND resolved_at IS NULL",
    )?;
    let rows = stmt.query_map([team], |r| r.get::<_, String>(0))?;
    rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
}

fn publish(db: &Connection, team: &str, attention: &Attention, change: &str) -> Result<()> {
    let notice_reason = (attention.kind == Kind::AwaitingApproval && change != "resolved")
        .then_some("approvalRequired");
    let mut attention = attention.clone();
    attention.delivery_state = delivery_state(db, team, &attention.id)?;
    publish_event(db, team, &attention, change, notice_reason)
}

fn delivery_state(db: &Connection, team: &str, id: &str) -> Result<String> {
    Ok(db.query_row("SELECT CASE WHEN t.notify_leader=0 OR t.status='archived' THEN 'none'
       WHEN o.phase IN ('dismissed','paused') THEN 'none'
       WHEN o.phase='acknowledged' THEN 'acknowledged'
       WHEN o.phase IN ('written','unconfirmed') THEN 'written'
       WHEN o.phase IN ('failed','uncertain') OR o.block_reason IS NOT NULL THEN 'unavailable'
       WHEN o.phase IN ('queued','writing') THEN 'queued' ELSE 'pending' END
       FROM team_watchdog_outbox o JOIN teams t ON t.id=o.team_id WHERE t.id=?1 AND o.incident_id=?2 ORDER BY delivery_no DESC LIMIT 1",
       params![team,id], |r| r.get(0)).optional()?.unwrap_or_else(|| "none".into()))
}

pub(super) fn publish_delivery(
    db: &Connection,
    team: &str,
    attention: &Attention,
    delivery: &str,
    reason: Option<&str>,
) -> Result<()> {
    let mut a = attention.clone();
    a.delivery_state = delivery.into();
    publish_event(db, team, &a, "updated", reason)
}

fn publish_event(
    db: &Connection,
    team: &str,
    attention: &Attention,
    change: &str,
    notice_reason: Option<&str>,
) -> Result<()> {
    insert_event(
        db,
        team,
        "team_watchdog",
        attention.session_id.as_deref(),
        Some(&attention.task_id),
        json!({
            "incidentId":attention.id,"attemptId":attention.attempt_id,"change":change,"kind":attention.kind,
            "text":attention.reason,"attention":(change!="resolved").then_some(attention),
        "noticeRounds":rounds(db,team,&attention.task_id,Some(&attention.attempt_id))?,"userNoticeReason":notice_reason,
        }),
    )?;
    Ok(())
}

fn reconcile(
    db: &Connection,
    team: &str,
    old: &[Attention],
    wanted: &[Attention],
    at: u64,
) -> Result<bool> {
    let matches = |before: &Attention, current: &Attention| {
        before.task_id == current.task_id && before.attempt_id == current.attempt_id && before.kind == current.kind
            // 掃描間隔內若已換一張審批，不能把新審批藏在上一集。
            && before.approval_id == current.approval_id
            && (!matches!(current.kind, Kind::NoProgress | Kind::NoConclusion | Kind::AwaitingInstruction) || before.since == current.since)
    };
    let mut changed = false;
    for prior in old {
        if !wanted.iter().any(|next| matches(prior, next)) {
            db.execute(
                "UPDATE team_watchdog_incidents SET resolved_at=?2 WHERE id=?1",
                params![prior.id, at],
            )?;
            publish(db, team, prior, "resolved")?;
            changed = true;
        }
    }
    for next in wanted {
        let previous = old.iter().find(|prior| matches(prior, next));
        let mut next = next.clone();
        if let Some(prior) = previous {
            next.id = prior.id.clone();
            if prior == &next {
                continue;
            }
            db.execute(
                "UPDATE team_watchdog_incidents SET since=?2,data=?3 WHERE id=?1",
                params![next.id, next.since, serde_json::to_string(&next)?],
            )?;
        } else {
            let episode:u64=db.query_row("SELECT COALESCE(MAX(episode),0)+1 FROM team_watchdog_incidents WHERE team_id=?1 AND task_id=?2 AND attempt_id=?3 AND kind=?4",
                params![team,next.task_id,next.attempt_id,next.kind.key()],|row|row.get(0))?;
            // 保留既有事故卡識別碼；重新發生才產生新識別碼，舊按鈕不能操作新事故。
            if episode > 1 {
                next.id = format!("{}:{}:{episode}", next.attempt_id, next.kind.key());
            }
            db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data,episode)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8)", params![next.id,team,next.task_id,next.attempt_id,next.kind.key(),next.since,serde_json::to_string(&next)?,episode])?;
            if !matches!(next.kind, Kind::RoundLimit | Kind::AwaitingInstruction) {
                outbox::open(db, team, &next.id, at)?;
            }
        }
        publish(
            db,
            team,
            &next,
            if previous.is_some() {
                "updated"
            } else {
                "opened"
            },
        )?;
        changed = true;
    }
    Ok(changed)
}

fn at_member(
    sessions: &Manager,
    store: &Store,
    member: &TeamMemberRecord,
    runtime: Option<&Runtime>,
) -> Presence {
    if runtime.is_some_and(|rt| {
        let running = rt.info.lock().unwrap().status == "running";
        rt.reconnect.lock().unwrap().running || (running && rt.ending.load(Ordering::Relaxed))
    }) {
        return Presence::Handoff;
    }
    if member.sleeping_at.is_some() {
        return Presence::Sleeping;
    }
    if is_pending_session(&member.session_id) {
        return Presence::Disconnected;
    }
    let status = runtime
        .map(|rt| rt.info.lock().unwrap().status.clone())
        .or_else(|| store.session(&member.session_id).ok().map(|s| s.status));
    match status.as_deref() {
        Some("running") if runtime.is_some() => Presence::Running,
        Some("exited")
            if latest_replacement(store, &member.session_id)
                .is_some_and(|s| s.id != member.session_id && s.status == "running") =>
        {
            let _ = sessions;
            Presence::Handoff
        }
        Some("exited") => Presence::Exited,
        _ => Presence::Disconnected,
    }
}

fn approval_of(runtime: Option<&Runtime>) -> Option<(String, u64, bool)> {
    let approvals = runtime?.approvals.lock().unwrap();
    let approval = approvals.iter().find(|p| p.open())?;
    Some((
        approval.id.clone(),
        approval.view.at,
        !approval.view.questions.is_empty(),
    ))
}

/// 供心跳模組讀取的進行中任務與原生進度摘要（與看守對「成員目前正在執行的任務」的界定一致）。
#[derive(Clone, Debug)]
pub(super) struct HeartbeatTarget {
    pub attempt_id: String,
    pub task_id: String,
    pub task_code: String,
    pub session_id: String,
    pub started_at: u64,
    pub native_progress_at: Option<u64>,
}

pub(super) fn active_heartbeat_targets(
    store: &Store,
    team_id: &str,
    at: u64,
) -> Result<Vec<HeartbeatTarget>> {
    let items = candidates(store, team_id, at)?;
    let mut latest_by_member: HashMap<String, (u64, i64)> = HashMap::new();
    for t in &items {
        if t.status == "running" && matches!(t.phase.as_str(), "written" | "interrupted" | "legacy")
        {
            let order = (t.queued, t.attempt_order);
            latest_by_member
                .entry(t.session.clone())
                .and_modify(|cur| {
                    if order > *cur {
                        *cur = order;
                    }
                })
                .or_insert(order);
        }
    }
    let mut out = Vec::new();
    for t in items {
        if t.status != "running"
            || !matches!(t.phase.as_str(), "written" | "interrupted" | "legacy")
            || t.has_effective_conclusion()
        {
            continue;
        }
        if latest_by_member.get(&t.session) != Some(&(t.queued, t.attempt_order)) {
            continue;
        }
        let started_at = t.started.or(t.written).unwrap_or(t.queued);
        out.push(HeartbeatTarget {
            attempt_id: t.id,
            task_id: t.task,
            task_code: t.code,
            session_id: t.session,
            started_at,
            native_progress_at: t.work.progress_at,
        });
    }
    Ok(out)
}

pub(super) fn sweep(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    exhausted: &[crate::quota::Exhaustion],
    at: u64,
) -> Result<bool> {
    let locks = team_locks(&team.id);
    let Ok(_slow) = locks.slow.try_lock() else {
        return Ok(false);
    };
    let Ok(_write) = locks.write.try_lock() else {
        return Ok(false);
    };
    let Some(team) = load_team(store, &team.id)?.filter(|team| team.status != "archived") else {
        return Ok(false);
    };
    let old = open_incidents(&store.0.lock().unwrap(), &team.id)?;
    let tasks = candidates(store, &team.id, at)?;
    if old.is_empty() && tasks.is_empty() {
        return Ok(false);
    }
    let legacy_selection = if tasks.iter().any(|task| task.phase == "legacy") {
        load_tasks(store, &team.id)?
    } else {
        Vec::new()
    };
    let members = load_members(store, &team.id)?;
    let verifies = verify::working_requesters(store, &team.id)?;
    let member_activity: HashMap<String, u64> = {
        let db = store.0.lock().unwrap();
        let mut stmt=db.prepare_cached("SELECT session_id,watchdog_progress_at FROM team_members WHERE team_id=?1 AND watchdog_progress_at IS NOT NULL")?;
        let rows = stmt.query_map([&team.id], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect::<rusqlite::Result<_>>()?
    };
    let runtimes = sessions.live.lock().unwrap().clone();
    let mut wanted = Vec::new();
    for prior in old.iter().filter(|a| a.kind == Kind::RoundLimit) {
        let db = store.0.lock().unwrap();
        if latest(&db, &team.id, &prior.task_id)?.as_deref() == Some(prior.attempt_id.as_str())
            && rounds(&db, &team.id, &prior.task_id, Some(&prior.attempt_id))?.paused_by_limit
        {
            wanted.push(prior.clone());
        }
    }
    for member in members {
        let active: Vec<_> = tasks
            .iter()
            .filter(|t| t.session == member.session_id)
            .collect();
        if active.is_empty() {
            continue;
        }
        let rt = runtimes.get(&member.session_id).map(Arc::as_ref);
        let presence = at_member(sessions, store, &member, rt);
        let approval = approval_of(rt);
        let (cli, from) = rt
            .and_then(|rt| *rt.cli.lock().unwrap())
            .unwrap_or((CliState::Unknown, at));
        let background = rt.is_some_and(|rt| {
            let shells = rt.cli_extra.lock().unwrap().detail.shells;
            let tasks = !rt.step.lock().unwrap().tasks.is_empty();
            shells || tasks || cli == CliState::Background
        });
        let waiting_task = approval.as_ref().and_then(|(_, since, _)| {
            let eligible = |task: &&Candidate| {
                !task.has_effective_conclusion()
                    && task.written.or(task.started).unwrap_or(task.queued) <= *since
            };
            let mut matches = active
                .iter()
                .copied()
                .filter(|task| eligible(task) && task.work.open);
            if let Some(task) = matches.next() {
                return matches.next().is_none().then_some(task.id.as_str());
            }
            let mut matches = active.iter().copied().filter(|task| {
                eligible(task)
                    && matches!(task.phase.as_str(), "written" | "interrupted" | "legacy")
            });
            let task = matches.next()?;
            matches.next().is_none().then_some(task.id.as_str())
        });
        let member_progress_at = member_activity.get(&member.session_id).copied();
        let legacy_current = turn_task(store, &legacy_selection, &member.session_id);
        // 同席只有最新的未結束派送能使用成員層級的忙閒訊號；舊單自己的寫入失敗仍可診斷。
        let newest = active
            .iter()
            .filter(|t| {
                matches!(
                    t.status.as_str(),
                    "pending" | "running" | "waiting_approval"
                ) && matches!(t.phase.as_str(), "written" | "interrupted" | "legacy")
            })
            .map(|t| (t.queued, t.attempt_order))
            .max();
        for task in active {
            let current_approval = approval
                .as_ref()
                .filter(|_| waiting_task == Some(task.id.as_str()));
            let (delivery, reminder_in_queue) = rt.map_or((None, false), |rt| {
                let queue = rt.queue.lock().unwrap();
                let delivery = queue
                    .items()
                    .iter()
                    .find(|i| i.id == task.queue && i.state == crate::queue::Delivery::Failed)
                    .map(|i| i.partial);
                let reminder_in_queue = task.reminder_queue.as_ref().is_some_and(|id| {
                    queue
                        .items()
                        .iter()
                        .any(|i| &i.id == id && i.state != crate::queue::Delivery::Failed)
                });
                (delivery, reminder_in_queue)
            });
            let observation = Observed {
                presence,
                cli,
                idle_since: (cli == CliState::Idle).then_some(from),
                approval: current_approval
                    .map(|(id, since, question)| (id.as_str(), *since, *question)),
                verify: verifies.get(&member.session_id).is_some_and(|since| {
                    *since >= task.started.or(task.written).unwrap_or(task.queued)
                }),
                background,
                quota: quota::MemberQuota::of(exhausted, &member.agent).is_some(),
                reminder_in_queue,
                send_failed: delivery,
                member_progress_at,
                legacy_current: legacy_current.is_some_and(|current| current.id == task.task),
            };
            let latched = old.iter().find(|a| a.attempt_id == task.id);
            let finding = diagnose(task, &observation, team.watchdog_profile, at).or_else(|| {
                let prior = latched?;
                let finding = diagnose(task, &observation, Profile::Standard, at)?;
                (prior.kind == finding.0 && prior.since == finding.1).then_some(finding)
            });
            let Some((kind, since, level, reason)) = finding else {
                continue;
            };
            if !matches!(
                kind,
                Kind::SendFailed | Kind::AwaitingApproval | Kind::AwaitingAnswer
            ) && newest.is_some_and(|n| n > (task.queued, task.attempt_order))
            {
                continue;
            }
            // 若漏過幾次掃描，先收掉已過時的那一集；新一集從解除後重新計滿期限。
            if kind == Kind::NoProgress
                && old.iter().any(|prior| {
                    prior.attempt_id == task.id && prior.kind == kind && prior.since != since
                })
            {
                continue;
            }
            let mut actions = Vec::new();
            let approval_id = current_approval.map(|(id, _, _)| id.clone());
            if approval_id.is_some()
                && matches!(kind, Kind::AwaitingAnswer | Kind::AwaitingApproval)
            {
                actions.push("viewApproval".into());
            }
            if !member.on_vacation()
                && !matches!(
                    kind,
                    Kind::Disconnected | Kind::AwaitingApproval | Kind::AwaitingAnswer
                )
            {
                actions.push("resend".into());
            }
            if !member.on_vacation()
                && presence == Presence::Running
                && !matches!(kind, Kind::AwaitingApproval | Kind::AwaitingAnswer)
            {
                actions.push("remind".into());
            }
            if matches!(
                kind,
                Kind::Sleeping
                    | Kind::Exited
                    | Kind::NoConclusion
                    | Kind::AwaitingInstruction
                    | Kind::NotStarted
                    | Kind::SendFailed
            ) && (presence != Presence::Running
                || (!background
                    && (cli == CliState::Idle
                        || (cli == CliState::Unknown
                            && matches!(task.phase.as_str(), "queued" | "failed")))))
            {
                if load_other_member(&team.id, store, &member.session_id)? {
                    actions.push("reassign".into());
                }
            }
            let reply_key =
                task.work.reply.clone().filter(|reply| {
                    has_reply(store, &team.id, &task.session, reply).unwrap_or(false)
                });
            if reply_key.is_some() {
                actions.push("viewLastReply".into());
            }
            wanted.push(Attention {
                id: format!("{}:{}", task.id, kind.key()),
                task_id: task.task.clone(),
                attempt_id: task.id.clone(),
                session_id: Some(task.session.clone()),
                kind,
                since,
                last_progress_at: task.work.progress_at.max(
                    (kind == Kind::NoProgress
                        || (task.phase == "legacy" && observation.legacy_current))
                        .then(|| task.member_progress(member_progress_at))
                        .flatten(),
                ),
                evidence_level: level.into(),
                delivery_state: "none".into(),
                reason: format!("任务 {}：{reason}", task.code),
                actions,
                approval_id,
                reply_key,
            });
        }
    }
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let changed = reconcile(&tx, &team.id, &old, &wanted, at)?;
    tx.commit()?;
    Ok(changed)
}

fn load_other_member(team: &str, store: &Store, session: &str) -> Result<bool> {
    Ok(load_members(store, team)?
        .iter()
        .any(|m| m.session_id != session && !m.on_vacation() && m.role != "acting_leader"))
}

fn has_reply(store: &Store, team: &str, session: &str, key: &str) -> Result<bool> {
    Ok(store.0.lock().unwrap().query_row("SELECT EXISTS(SELECT 1 FROM team_events WHERE team_id=?1 AND session_id=?2 AND kind='reply' AND json_extract(payload_json,'$.key')=?3)",params![team,session,key],|r|r.get(0))?)
}

pub(super) fn unfinished(store: &Store, team: &str, session: &str) -> bool {
    store.0.lock().unwrap().query_row(&format!("SELECT EXISTS(SELECT 1 FROM team_task_attempts a JOIN team_tasks t ON t.id=a.task_id AND t.queue_id=a.queue_id
         LEFT JOIN team_watchdog_work w ON w.attempt_id=a.id
         WHERE t.team_id=?1 AND t.assignee_session_id=?2 AND t.status IN ('running','waiting_approval')
         AND a.confirmed_at IS NOT NULL AND NOT ({EFFECTIVE_CONCLUSION}))"),params![team,session],|r|r.get(0)).unwrap_or(true)
}

pub(super) fn active(db: &Connection, team: &str) -> Result<HashMap<String, Attention>> {
    let mut found = open_incidents(db, team)?;
    found.sort_by(|a, b| {
        (a.kind.priority(), a.since, &a.id).cmp(&(b.kind.priority(), b.since, &b.id))
    });
    let mut result = HashMap::new();
    for mut a in found {
        if result.contains_key(&a.task_id) {
            continue;
        }
        let still_current:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM team_tasks t JOIN teams ON teams.id=t.team_id
            JOIN team_task_attempts a ON a.id=?3 AND a.task_id=t.id AND a.team_id=t.team_id
            WHERE t.team_id=?1 AND t.id=?2 AND t.assignee_session_id=?4 AND t.status NOT IN ('done','cancelled') AND teams.status!='archived'
            AND a.id=(SELECT id FROM team_task_attempts WHERE task_id=t.id AND team_id=t.team_id ORDER BY rowid DESC LIMIT 1))",
            params![team,a.task_id,a.attempt_id,a.session_id],|r|r.get(0))?;
        if still_current {
            a.delivery_state = delivery_state(db, team, &a.id)?;
            result.insert(a.task_id.clone(), a);
        }
    }
    Ok(result)
}

pub(super) fn member_attention(
    active: &HashMap<String, Attention>,
    tasks: &[TeamTask],
    session: &str,
) -> Option<Attention> {
    // 只從目前負責的未結束任務挑事故，再比較優先度。
    tasks
        .iter()
        .filter(|task| {
            task.assignee_session_id.as_deref() == Some(session)
                && !matches!(task.status.as_str(), "done" | "cancelled")
        })
        .filter_map(|task| active.get(&task.id))
        .filter(|a| a.session_id.as_deref() == Some(session))
        .min_by(|a, b| {
            (a.kind.priority(), a.since, &a.id).cmp(&(b.kind.priority(), b.since, &b.id))
        })
        .cloned()
}

pub(super) fn summary(
    state: &AppState,
    team: &TeamRecord,
    duty: &leadership::View,
    members: &[TeamMemberRecord],
) -> Summary {
    let (pending_leader_notices, oldest_pending_at) =
        if team.notify_leader && team.status != "archived" {
            outbox::summary(&state.store.0.lock().unwrap(), &team.id).unwrap_or_default()
        } else {
            (0, None)
        };
    let reason = if !team.notify_leader || team.status == "archived" {
        Some("disabled")
    } else if duty.is_frozen() {
        Some("handoff")
    } else {
        outbox::leader_block(
            &state.sessions,
            members.iter().find(|m| duty.is_effective(&m.session_id)),
        )
    };
    Summary {
        leader_block_reason: reason,
        pending_leader_notices,
        oldest_pending_at,
    }
}

pub(super) fn task_views(
    store: &Store,
    team: &str,
    tasks: &[TeamTask],
    active: &HashMap<String, Attention>,
    mut values: Vec<Value>,
) -> Result<Vec<Value>> {
    // 鎖只包住查詢，組 JSON 在外面做。
    let rounds = {
        let db = store.0.lock().unwrap();
        tasks
            .iter()
            .map(|task| {
                let attempt = latest(&db, team, &task.id)?;
                rounds(&db, team, &task.id, attempt.as_deref())
            })
            .collect::<Result<Vec<_>>>()?
    };
    for ((task, value), rounds) in tasks.iter().zip(&mut values).zip(rounds) {
        value["attention"] = serde_json::to_value(active.get(&task.id))?;
        value["noticeRounds"] = serde_json::to_value(rounds)?;
    }
    Ok(values)
}

#[derive(Debug)]
pub(super) enum Error {
    Profile,
    Invalid,
    Missing,
    Forbidden,
    Conflict(&'static str),
    ReplyMissing,
    Storage(anyhow::Error),
    Legacy(ApiError),
}

impl From<anyhow::Error> for Error {
    fn from(error: anyhow::Error) -> Self {
        Self::Storage(error)
    }
}
impl From<rusqlite::Error> for Error {
    fn from(error: rusqlite::Error) -> Self {
        Self::Storage(error.into())
    }
}
impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Self {
        Self::Storage(error.into())
    }
}
impl From<ApiError> for Error {
    fn from(error: ApiError) -> Self {
        Self::Legacy(error)
    }
}

impl IntoResponse for Error {
    fn into_response(self) -> axum::response::Response {
        use StatusCode as S;
        let (status, code, text) = match self {
            Self::Legacy(error) => return error.into_response(),
            Self::Profile => (
                S::BAD_REQUEST,
                "invalid_watchdog_profile",
                "请选择标准或宽松",
            ),
            Self::Invalid => (S::BAD_REQUEST, "invalid_request", "请求参数有误"),
            Self::Missing => (S::NOT_FOUND, "task_not_found", "未找到团队或任务"),
            Self::Forbidden => (S::FORBIDDEN, "forbidden", "你无权操作此团队"),
            Self::ReplyMissing => (S::NOT_FOUND, "reply_not_found", "此任务尚无可查看的回复"),
            Self::Storage(error) => {
                crate::log_warn!("团队看守数据操作失败：{error:#}");
                (
                    S::INTERNAL_SERVER_ERROR,
                    "storage_error",
                    "无法保存或读取任务数据",
                )
            }
            Self::Conflict(code) => match code {
                "invalid_assignee" => (S::BAD_REQUEST, code, "请选择本团队的其他成员"),
                "stale_attempt" => (S::CONFLICT, code, "任务状态已变化，请刷新后重试"),
                "request_conflict" => (S::CONFLICT, code, "该请求编号已用于其他操作"),
                "delivery_busy" => (S::CONFLICT, code, "原消息正在发送，请稍后处理"),
                "queue_full" => (S::CONFLICT, code, "成员队列已满，请先处理队列"),
                "confirmation_required" => {
                    (S::CONFLICT, code, "原消息可能已执行，请先确认重新发送")
                }
                "reminder_pending" => (S::CONFLICT, code, "已有提醒等待发送"),
                "assignee_unavailable" => (S::CONFLICT, code, "该成员暂不能接收任务"),
                _ => (
                    S::CONFLICT,
                    "action_unavailable",
                    "当前任务状态不支持此操作",
                ),
            },
        };
        (status, Json(json!({"code":code,"error":text}))).into_response()
    }
}

type Api<T> = std::result::Result<T, Error>;
async fn background<T: Send + 'static>(work: impl FnOnce() -> Api<T> + Send + 'static) -> Api<T> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| Error::Storage(error.into()))?
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Lookup {
    incident_id: String,
    attempt_id: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    incident_id: String,
    attempt_id: String,
    request_id: String,
    confirm_possible_duplicate: Option<bool>,
    assignee_session_id: Option<String>,
    note: Option<String>,
    page: Option<String>,
    owner_key: Option<String>,
}

fn valid(value: &str) -> bool {
    !value.is_empty() && value.len() <= 160 && !value.chars().any(char::is_control)
}

fn check(db: &Connection, team: &str, tab: &TeamTask, lookup: &Lookup) -> Api<Attention> {
    if matches!(tab.status.as_str(), "done" | "cancelled") {
        return Err(Error::Conflict("stale_attempt"));
    }
    let Some(id) = latest(db, team, &tab.id)? else {
        return Err(Error::Conflict("stale_attempt"));
    };
    let data:Option<String>=db.query_row("SELECT data FROM team_watchdog_incidents WHERE team_id=?1 AND task_id=?2 AND id=?3 AND attempt_id=?4 AND resolved_at IS NULL",
        params![team,tab.id,lookup.incident_id,lookup.attempt_id],|r|r.get(0)).optional()?;
    let row: Attention = serde_json::from_str(&data.ok_or(Error::Conflict("stale_attempt"))?)?;
    if id != lookup.attempt_id || row.session_id != tab.assignee_session_id {
        return Err(Error::Conflict("stale_attempt"));
    }
    Ok(row)
}

fn task(store: &Store, team: &str, task: &str) -> Api<TeamTask> {
    load_tasks(store, team)?
        .into_iter()
        .find(|t| t.id == task)
        .ok_or(Error::Missing)
}

pub(super) async fn last_reply(
    State(state): State<Arc<AppState>>,
    Path((team, id)): Path<(String, String)>,
    query: std::result::Result<Query<Lookup>, axum::extract::rejection::QueryRejection>,
) -> Api<Json<Value>> {
    let Query(query) = query.map_err(|_| Error::Invalid)?;
    if !valid(&query.incident_id) || !valid(&query.attempt_id) {
        return Err(Error::Invalid);
    }
    background(move||{
        let locks=team_locks(&team);let _write=hold(&locks.write);
        let task=task(&state.store,&team,&id)?;
        let db=state.store.0.lock().unwrap();
        let attention=check(&db,&team,&task,&query)?;
        let Some(key)=attention.reply_key.as_deref() else {return Err(Error::ReplyMissing);};
        let session=attention.session_id.ok_or(Error::ReplyMissing)?;
        let row:Option<(String,u64,bool)>=db.query_row("SELECT json_extract(payload_json,'$.text'),json_extract(payload_json,'$.at'),COALESCE(json_extract(payload_json,'$.truncated'),0)
            FROM team_events WHERE team_id=?1 AND session_id=?2 AND kind='reply' AND json_extract(payload_json,'$.key')=?3",
            params![team,session,key],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let (text,at,source_cut)=row.ok_or(Error::ReplyMissing)?;
        let truncated=source_cut || text.chars().count()>4000;
        let text=if text.chars().count()>4000 {text.chars().take(3999).chain(std::iter::once('…')).collect()}else{text};
        Ok(Json(json!({"taskId":task.id,"attemptId":query.attempt_id,"sessionId":session,"replyKey":key,"at":at,"text":text,"truncated":truncated})))
    }).await
}

#[derive(Clone, Copy, PartialEq)]
enum Action {
    Resend,
    Remind,
    Reassign,
}
impl Action {
    fn key(self) -> &'static str {
        match self {
            Self::Resend => "resend",
            Self::Remind => "remind",
            Self::Reassign => "reassign",
        }
    }
}

macro_rules! handler {
    ($name:ident,$kind:ident) => {
        pub(super) async fn $name(
            State(state): State<Arc<AppState>>,
            Extension(credential): Extension<Credential>,
            Path((team, id)): Path<(String, String)>,
            body: Bytes,
        ) -> Api<Json<Value>> {
            let request: Request = serde_json::from_slice(&body).map_err(|_| Error::Invalid)?;
            if ![
                &request.incident_id,
                &request.attempt_id,
                &request.request_id,
            ]
            .iter()
            .all(|value| valid(value))
            {
                return Err(Error::Invalid);
            }
            if Action::$kind == Action::Resend && request.confirm_possible_duplicate.is_none() {
                return Err(Error::Invalid);
            }
            if request
                .note
                .as_ref()
                .is_some_and(|note| note.trim().is_empty() || note.chars().count() > 500)
            {
                return Err(Error::Invalid);
            }
            background(move || {
                act(&state, &credential, &team, &id, Action::$kind, request).map(Json)
            })
            .await
        }
    };
}
handler!(resend, Resend);
handler!(remind, Remind);
handler!(reassign, Reassign);

fn receipt(db: &Connection, team: &str, key: &str, fingerprint: &str) -> Api<Option<Value>> {
    let row:Option<(String,String)>=db.query_row("SELECT fingerprint,response FROM team_watchdog_requests WHERE team_id=?1 AND request_id=?2",
        params![team,key],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
    match row {
        Some((saved, _)) if saved != fingerprint => Err(Error::Conflict("request_conflict")),
        Some((_, response)) => Ok(Some(serde_json::from_str(&response)?)),
        None => Ok(None),
    }
}

fn act(
    state: &AppState,
    credential: &Credential,
    team_id: &str,
    id: &str,
    action: Action,
    request: Request,
) -> Api<Value> {
    use sha2::{Digest, Sha256};
    let signature = json!([
        action.key(),
        id,
        request.incident_id,
        request.attempt_id,
        request.confirm_possible_duplicate,
        request.assignee_session_id,
        request.note
    ]);
    let fingerprint = format!("{:x}", Sha256::digest(serde_json::to_vec(&signature)?));
    let lookup = Lookup {
        incident_id: request.incident_id,
        attempt_id: request.attempt_id,
    };
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let team = load_team(&state.store, team_id)?.ok_or(Error::Missing)?;
    if let Some(reply) = receipt(
        &state.store.0.lock().unwrap(),
        team_id,
        &request.request_id,
        &fingerprint,
    )? {
        return Ok(reply);
    }
    let before = task(&state.store, team_id, id)?;
    if team.status == "archived" || matches!(before.status.as_str(), "done" | "cancelled") {
        return Err(Error::Conflict("action_unavailable"));
    }
    let (attention, queue, phase, saved_body) = {
        let db = state.store.0.lock().unwrap();
        let attention = check(&db, team_id, &before, &lookup)?;
        let (queue, phase, saved_body): (String, String, Option<String>) = db.query_row(
            "SELECT queue_id,write_state,body FROM team_task_attempts WHERE id=?1",
            [&lookup.attempt_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        (attention, queue, phase, saved_body)
    };
    let previous = before
        .assignee_session_id
        .as_deref()
        .ok_or(Error::Conflict("action_unavailable"))?;
    let previous_rt = state.sessions.live.lock().unwrap().get(previous).cloned();
    if action != Action::Remind
        && (phase == "writing"
            || previous_rt.as_ref().is_some_and(|rt| {
                rt.queue
                    .lock()
                    .unwrap()
                    .items()
                    .iter()
                    .any(|item| item.id == queue && item.state == crate::queue::Delivery::Sending)
            }))
    {
        return Err(Error::Conflict("delivery_busy"));
    }
    if action == Action::Resend
        && !matches!(phase.as_str(), "failed" | "queued")
        && request.confirm_possible_duplicate != Some(true)
    {
        return Err(Error::Conflict("confirmation_required"));
    }
    let mut members = load_members(&state.store, team_id)?;
    let current = members
        .iter()
        .find(|m| m.session_id == previous)
        .ok_or(Error::Conflict("action_unavailable"))?;
    let target_id = if action == Action::Reassign {
        request
            .assignee_session_id
            .as_deref()
            .filter(|target| *target != previous)
            .and_then(|target| members.iter().find(|m| m.session_id == target))
            .map(|m| m.session_id.as_str())
            .ok_or(Error::Conflict("invalid_assignee"))?
    } else {
        previous
    }
    .to_owned();
    if !attention.actions.iter().any(|a| a == action.key()) {
        return Err(Error::Conflict("action_unavailable"));
    }
    if action == Action::Reassign
        && !safe_handoff(
            &state.sessions,
            &state.store,
            current,
            previous_rt.as_deref(),
            &phase,
        )
    {
        return Err(Error::Conflict("action_unavailable"));
    }
    let target = members
        .iter_mut()
        .find(|m| m.session_id == target_id)
        .ok_or(Error::Conflict("invalid_assignee"))?;
    if target.on_vacation() {
        return Err(Error::Conflict("assignee_unavailable"));
    }
    let auth = LeaderInputAuth {
        credential_id: &credential.id,
        page: request.page.as_deref(),
        owner_key: request.owner_key.as_deref(),
        freshly_woken: false,
    };
    let duty = leadership::load(&state.store, team_id)?;
    let route = duty
        .route(team_id)
        .filter(|route| route.session_id == target.session_id);
    if leadership::is_leadership_seat(&target.role) && route.is_none() {
        return Err(Error::Conflict("assignee_unavailable"));
    }
    if action == Action::Reassign && target.role == "acting_leader" {
        return Err(Error::Conflict("invalid_assignee"));
    }
    if route.is_some() {
        verify_leader_input_permission(
            &state.sessions,
            &state.store,
            target,
            &credential.id,
            auth.page,
            auth.owner_key,
        )
        .map_err(|_| Error::Forbidden)?;
    }
    let (session, wake) = if action == Action::Remind {
        (target.session_id.clone(), WakeKind::AlreadyRunning)
    } else {
        ensure_member_running(&state.sessions, &state.store, &team, target).map_err(|error| {
            if internal(&error) {
                Error::Storage(error)
            } else {
                Error::Conflict("assignee_unavailable")
            }
        })?
    };
    let runtime = running_runtime(&state.sessions, &session)
        .ok_or(Error::Conflict("assignee_unavailable"))?;
    if runtime.reconnect.lock().unwrap().running {
        return Err(Error::Conflict("assignee_unavailable"));
    }
    // 改派時在拿寫鎖前從原負責人工作目錄讀取交接檔前 60 行（限定工作樹內、不跟隨符號連結）。
    let handoff_block = if action == Action::Reassign {
        heartbeat::handoff_attachment_for_task(
            &state.sessions,
            &state.store,
            &team,
            &before,
            Some(&previous),
        )
    } else {
        None
    };
    let _write = hold(&locks.write);
    let route = route
        .map(|route| route.after_wake(&state.store.0.lock().unwrap(), &session))
        .transpose()
        .map_err(|_| Error::Conflict("stale_attempt"))?;
    let mut task = task(&state.store, team_id, id)?;
    if matches!(task.status.as_str(), "done" | "cancelled") {
        return Err(Error::Conflict("action_unavailable"));
    }
    {
        let db = state.store.0.lock().unwrap();
        check(&db, team_id, &before, &lookup)?;
        if latest(&db, team_id, id)?.as_deref() != Some(lookup.attempt_id.as_str())
            || !(task.assignee_session_id == before.assignee_session_id
                || (action == Action::Resend
                    && task.assignee_session_id.as_deref() == Some(session.as_str())))
        {
            return Err(Error::Conflict("stale_attempt"));
        }
    }
    if action == Action::Reassign
        && !safe_handoff(
            &state.sessions,
            &state.store,
            members
                .iter()
                .find(|m| m.session_id == previous)
                .ok_or(Error::Conflict("stale_attempt"))?,
            previous_rt.as_deref(),
            &phase,
        )
    {
        return Err(Error::Conflict("action_unavailable"));
    }
    let extra = request
        .note
        .as_deref()
        .map(str::trim)
        .map(|note| format!("\n补充说明：{note}"))
        .unwrap_or_default();
    let body = match action {
        Action::Remind => format!("请汇报任务 {} 的当前进度或阻碍。", task.code),
        Action::Resend => {
            saved_body.unwrap_or_else(|| task_text(&task.code, &task.title, task.prompt.as_deref()))
        }
        Action::Reassign => {
            let mut text = resumed_task_text(&task, true, &extra);
            if let Some(handoff) = handoff_block.as_deref() {
                text.push_str("\n\n");
                text.push_str(handoff);
            }
            text
        }
    };
    let briefing = task_briefing_meta(&state.sessions, &state.store, &team, &session)?;
    let body_origin = if action == Action::Remind {
        crate::message_origin::QueuedOrigin::tapcode(crate::message_origin::TapCodeKind::Watchdog)
    } else {
        crate::message_origin::QueuedOrigin::dispatch(action.key())
    };
    let (texts, origins) = briefed_parts_with_origin(briefing.as_ref(), &body, body_origin);
    let at = now();
    let conversation = runtime.info.lock().unwrap().agent_session_id.clone();
    task.assignee_session_id = Some(session.clone());
    task.updated_at = at;
    let old_id = (action != Action::Remind).then_some(queue.as_str());
    let enqueue = |target: &mut crate::queue::Queue,
                   previous: Option<&mut crate::queue::Queue>|
     -> Api<Value> {
        let pending: Option<String> = if action == Action::Remind {
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT queue_id FROM team_watchdog_reminders WHERE attempt_id=?1",
                    [&lookup.attempt_id],
                    |r| r.get(0),
                )
                .optional()?
        } else {
            None
        };
        if pending.as_ref().is_some_and(|id| {
            target
                .items()
                .iter()
                .any(|item| &item.id == id && item.state != crate::queue::Delivery::Failed)
        }) {
            return Err(Error::Conflict("reminder_pending"));
        }
        let kind = if action == Action::Remind {
            crate::queue::TeamKind::Notice
        } else {
            crate::queue::TeamKind::Task
        };
        target.replace_dispatch_with_origins(&texts,at,kind,old_id.or(pending.as_deref()),previous,route.as_ref(),Some(&origins),|db,items|{
            if let Some(route) = &route { route.require(db)?; }
            else { anyhow::ensure!(!leadership::effective_leader(db,team_id)?.is_effective(&session), "统筹已变更，请重试"); }
            let item=items.last().context("任务正文不存在")?;
            let attempt=if action==Action::Remind {
                // 進度匯報之後的自動回合結論不代表已回答這次新提醒。
                db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at) VALUES(?1,?2,?3)
                    ON CONFLICT(attempt_id) DO UPDATE SET report_kind=NULL,conclusion_key=NULL,concluded_at=NULL,
                    progress_at=MAX(COALESCE(progress_at,0),excluded.progress_at)",params![lookup.attempt_id,team_id,at])?;
                db.execute("INSERT INTO team_watchdog_reminders(team_id,attempt_id,queue_id) VALUES(?1,?2,?3)
                    ON CONFLICT(attempt_id) DO UPDATE SET queue_id=excluded.queue_id",params![team_id,lookup.attempt_id,item.id])?;
                lookup.attempt_id.clone()
            }else{
                write_task_requeue(db,&task,&item.id)?;
                attempts::enqueue(db,&task,item,action.key(),conversation.as_deref(),&body)?;
                let attempt=latest(db,team_id,id)?.context("派发记录不存在")?;
                for prior in open_incidents(db,team_id)?.iter().filter(|row|row.task_id==id) {
                    db.execute("UPDATE team_watchdog_incidents SET resolved_at=?2 WHERE id=?1",params![prior.id,at])?;
                    publish(db,team_id,prior,"resolved")?;
                }
                attempt
            };
            write_briefed(db,team_id,&session,Some(at))?;
            insert_event(db,team_id,"system",Some(session.as_str()),Some(id),json!({"text":match action {
                Action::Remind=>format!("已请求成员汇报任务 {}",task.code),Action::Resend=>format!("已重新发送任务 {}",task.code),Action::Reassign=>format!("已转派任务 {}",task.code)},
                "attemptId":attempt,"queueId":item.id,"taskAction":action.key()}))?;
            bump_revision();
            let mut value=json!({"taskId":id,"attemptId":attempt,"queueId":item.id,"revision":revision()});
            if action==Action::Reassign{value["assigneeSessionId"]=json!(session);}
            db.execute("INSERT INTO team_watchdog_requests(team_id,request_id,fingerprint,response) VALUES(?1,?2,?3,?4)",
                params![team_id,request.request_id,fingerprint,serde_json::to_string(&value)?])?;
            Ok(value)
        }).map_err(|error|{
            let text=error.to_string();
            if text.contains("正在发送") {Error::Conflict("delivery_busy")}
            else if text.contains("最多排队") {Error::Conflict("queue_full")}
            else {Error::Storage(error)}
        })
    };
    let deliver = || match previous_rt
        .as_ref()
        .filter(|_| old_id.is_some() && previous != session)
    {
        Some(old) if previous < session.as_str() => {
            let mut old = old.queue.lock().unwrap();
            let mut target = runtime.queue.lock().unwrap();
            enqueue(&mut target, Some(&mut old))
        }
        Some(old) => {
            let mut target = runtime.queue.lock().unwrap();
            let mut old = old.queue.lock().unwrap();
            enqueue(&mut target, Some(&mut old))
        }
        None => enqueue(&mut runtime.queue.lock().unwrap(), None),
    };
    let authorized = || {
        if route.is_some() {
            runtime
                .with_team_input(
                    LeaderInputAuth {
                        freshly_woken: wake != WakeKind::AlreadyRunning,
                        ..auth
                    },
                    deliver,
                )
                .map_err(|_| Error::Forbidden)?
        } else {
            deliver()
        }
    };
    let result = if let (Action::Reassign, Some(original)) = (action, previous_rt.as_ref()) {
        original
            .try_team_handoff(|| {
                let member = members
                    .iter()
                    .find(|m| m.session_id == previous)
                    .ok_or(Error::Conflict("stale_attempt"))?;
                if !safe_handoff(
                    &state.sessions,
                    &state.store,
                    member,
                    Some(original),
                    &phase,
                ) {
                    return Err(Error::Conflict("action_unavailable"));
                }
                authorized()
            })
            .ok_or(Error::Conflict("delivery_busy"))??
    } else {
        authorized()?
    };
    if action != Action::Remind {
        heartbeat::withdraw_task_reminders(&state.sessions, team_id, id, Some(previous));
        notice::reset_task_notices(team_id, id);
    }
    if let Some(old) = previous_rt {
        old.touch();
    }
    runtime.touch();
    state.sessions.changed.notify_waiters();
    Ok(result)
}

fn safe_handoff(
    sessions: &Manager,
    store: &Store,
    member: &TeamMemberRecord,
    runtime: Option<&Runtime>,
    phase: &str,
) -> bool {
    match at_member(sessions, store, member, runtime) {
        Presence::Exited | Presence::Sleeping => true,
        Presence::Running => runtime.is_some_and(|rt| {
            if rt.sending.load(Ordering::Relaxed) > 0
                || rt.typing.load(Ordering::Relaxed)
                || approval_of(Some(rt)).is_some()
            {
                return false;
            }
            let (cli, detail) = sessions.cli_view(rt);
            !detail.shells
                && (cli == CliState::Idle
                    || (cli == CliState::Unknown && matches!(phase, "queued" | "failed")))
        }),
        _ => false,
    }
}

pub(super) fn member_has_external_work(
    sessions: &Manager,
    store: &Store,
    team: &str,
    session: &str,
) -> bool {
    if verify::working_requesters(store, team).map_or(true, |active| active.contains_key(session)) {
        return true;
    }
    let runtime = sessions.live.lock().unwrap().get(session).cloned();
    runtime.is_some_and(|rt| {
        let cli = rt.cli.lock().unwrap().map(|(state, _)| state);
        let shells = rt.cli_extra.lock().unwrap().detail.shells;
        let tasks = !rt.step.lock().unwrap().tasks.is_empty();
        cli == Some(CliState::Background) || shells || tasks
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate() -> Candidate {
        Candidate {
            attempt_order: 1,
            reminder_queue: None,
            id: "attempt".into(),
            task: "T01".into(),
            session: "member".into(),
            queue: "queue".into(),
            code: "T01".into(),
            phase: "written".into(),
            queued: 1,
            started: Some(900),
            written: Some(1_000),
            finished: Some(1_000),
            confirmed: None,
            no_progress_resolved_at: None,
            work: Work::default(),
            status: "running".into(),
        }
    }
    fn observed() -> Observed<'static> {
        Observed {
            presence: Presence::Running,
            cli: CliState::Idle,
            idle_since: Some(1_000),
            approval: None,
            verify: false,
            background: false,
            quota: false,
            reminder_in_queue: false,
            send_failed: None,
            member_progress_at: None,
            legacy_current: true,
        }
    }
    fn kind(task: &Candidate, observed: &Observed<'_>, profile: Profile, at: u64) -> Option<Kind> {
        diagnose(task, observed, profile, at).map(|finding| finding.0)
    }

    #[test]
    fn watchdog_deadlines_and_failed_writes_are_separate() {
        let mut task = candidate();
        let observation = observed();
        for (profile, before, deadline) in [
            (Profile::Standard, 60_000, 61_000),
            (Profile::Relaxed, 120_000, 121_000),
        ] {
            assert_eq!(kind(&task, &observation, profile, before), None);
            assert_eq!(
                kind(&task, &observation, profile, deadline),
                Some(Kind::NotStarted)
            );
        }
        for phase in ["queued", "writing"] {
            task.phase = phase.into();
            assert_eq!(kind(&task, &observation, Profile::Standard, 900_000), None);
        }
        for phase in ["partial", "failed", "interrupted"] {
            task.phase = phase.into();
            assert_eq!(
                kind(&task, &observation, Profile::Standard, 900_000),
                Some(Kind::SendFailed)
            );
        }
        assert_eq!(task.queue, "queue"); // 判斷只回事故，不建立或送出替代項。
    }

    #[test]
    fn watchdog_distinguishes_idle_busy_external_work_approvals_and_presence() {
        let mut task = candidate();
        task.confirmed = Some(1_100);
        let mut observation = observed();
        observation.idle_since = Some(2_000);
        assert_eq!(kind(&task, &observation, Profile::Standard, 6_999), None);
        assert_eq!(
            kind(&task, &observation, Profile::Standard, 7_000),
            Some(Kind::NoConclusion)
        );
        task.work.conclusion = Some("reviewable".into());
        assert_eq!(kind(&task, &observation, Profile::Standard, 7_000), None);
        task.work.conclusion = None;
        observation.cli = CliState::Busy;
        task.work.progress_at = Some(10_000);
        assert_eq!(kind(&task, &observation, Profile::Standard, 909_999), None);
        assert_eq!(
            kind(&task, &observation, Profile::Standard, 910_000),
            Some(Kind::NoProgress)
        );
        assert_eq!(kind(&task, &observation, Profile::Relaxed, 1_809_999), None);
        assert_eq!(
            kind(&task, &observation, Profile::Relaxed, 1_810_000),
            Some(Kind::NoProgress)
        );
        // 背景工作進行期間不提前觸發 5 秒空閒無結論，但若卡死逾無進展時限仍須觸發 NoProgress。
        assert_eq!(
            kind(
                &task,
                &Observed {
                    cli: CliState::Idle,
                    background: true,
                    ..observed()
                },
                Profile::Standard,
                909_999
            ),
            None
        );
        assert_eq!(
            kind(
                &task,
                &Observed {
                    cli: CliState::Background,
                    background: true,
                    ..observed()
                },
                Profile::Standard,
                910_000
            ),
            Some(Kind::NoProgress)
        );
        for waiting in [
            Observed {
                verify: true,
                ..observed()
            },
            Observed {
                quota: true,
                ..observed()
            },
        ] {
            assert_eq!(
                kind(
                    &task,
                    &Observed {
                        cli: CliState::Busy,
                        ..waiting
                    },
                    Profile::Standard,
                    2_000_000
                ),
                None
            );
        }
        for question in [false, true] {
            observation.approval = Some(("approval", 100_000, question));
            observation.cli = CliState::Waiting;
            assert_eq!(kind(&task, &observation, Profile::Standard, 399_999), None);
            assert_eq!(
                kind(&task, &observation, Profile::Standard, 400_000),
                Some(if question {
                    Kind::AwaitingAnswer
                } else {
                    Kind::AwaitingApproval
                })
            );
        }
        for (presence, expected) in [
            (Presence::Exited, Some(Kind::Exited)),
            (Presence::Disconnected, Some(Kind::Disconnected)),
            (Presence::Sleeping, Some(Kind::Sleeping)),
            (Presence::Handoff, None),
        ] {
            assert_eq!(
                kind(
                    &task,
                    &Observed {
                        presence,
                        ..observed()
                    },
                    Profile::Standard,
                    7_000
                ),
                expected
            );
        }
        task.confirmed = None;
        assert_eq!(
            kind(
                &task,
                &Observed {
                    presence: Presence::Exited,
                    ..observed()
                },
                Profile::Standard,
                2_000
            ),
            Some(Kind::Exited)
        );
    }

    fn fixture(store: &Store, id: &str, owner: &str, queue: &str) -> (TeamTask, String) {
        fixture_in(store, "watch", id, owner, queue)
    }

    fn fixture_in(
        store: &Store,
        team: &str,
        id: &str,
        owner: &str,
        queue: &str,
    ) -> (TeamTask, String) {
        let mut task = super::super::tests::task(team, id, owner, "running");
        task.code = id.into();
        let db = store.0.lock().unwrap();
        write_task(&db, &task, Some(queue)).unwrap();
        db.execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,written_at,confirmed_at) VALUES(?1,?5,?2,?3,?4,'assign','',1,'written',1000,1100)",params![format!("a-{id}"),id,owner,queue,team]).unwrap();
        (task, format!("a-{id}"))
    }

    #[cfg(target_os = "linux")]
    struct ProgressFixture {
        _dir: tempfile::TempDir,
        state: Arc<AppState>,
        team: TeamRecord,
        member: TeamMemberRecord,
        base: u64,
    }

    #[cfg(target_os = "linux")]
    impl Drop for ProgressFixture {
        fn drop(&mut self) {
            self.state.sessions.shutdown();
        }
    }

    #[cfg(target_os = "linux")]
    impl ProgressFixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let state = AppState::for_test(dir.path());
            let project = dir.path().join("project");
            std::fs::create_dir(&project).unwrap();
            // sweep 以團隊 ID 嘗試取得程序全域鎖；各測試即使資料庫不同也不能共用 ID。
            let mut team = super::super::tests::team(&Uuid::new_v4().to_string());
            team.notify_leader = false;
            team.project_id = state
                .store
                .add_project("测试", project.to_str().unwrap())
                .unwrap()
                .id;
            insert_team(&state.store, &team).unwrap();
            let mut member = super::super::tests::sample_member(
                &team.id,
                "pending:progress-member",
                "开发",
                "member",
                false,
                1,
            );
            member.agent = "shell".into();
            insert_member(&state.store, &member).unwrap();
            ensure_member_running(&state.sessions, &state.store, &team, &mut member).unwrap();
            let rt = running_runtime(&state.sessions, &member.session_id).unwrap();
            rt.wait_shell_ready();
            let base = now();
            rt.observe_cli(CliState::Busy, Default::default(), base);
            Self {
                _dir: dir,
                state,
                team,
                member,
                base,
            }
        }

        fn scan(&self, at: u64) -> Vec<Attention> {
            sweep(&self.state.sessions, &self.state.store, &self.team, &[], at).unwrap();
            let db = self.state.store.0.lock().unwrap();
            open_incidents(&db, &self.team.id).unwrap()
        }

        fn task(&self, name: &str, kind: &str, age: u64) -> String {
            let (_, attempt) = fixture_in(
                &self.state.store,
                &self.team.id,
                name,
                &self.member.session_id,
                name,
            );
            let at = self.base + age;
            self.state.store.0.lock().unwrap().execute("UPDATE team_task_attempts SET kind=?2,write_started_at=?3,written_at=?3,confirmed_at=?3 WHERE id=?1",params![attempt,kind,at]).unwrap();
            attempt
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watchdog_unattributed_progress_and_resolution_each_restart_the_full_window() {
        let f = ProgressFixture::new();
        let attempt = f.task("T186", "assign", 0);
        let deadline = Profile::Standard.progress();
        let first = f.scan(f.base + deadline).pop().unwrap();
        assert_eq!(first.kind, Kind::NoProgress);
        assert_eq!(f.scan(f.base + deadline + 1), vec![first.clone()]);
        assert_eq!(
            load_events(&f.state.store, &f.team.id, 0)
                .unwrap()
                .iter()
                .filter(|event| event.kind == "team_watchdog")
                .count(),
            1
        );
        let at = f.base + deadline + 10_000;
        let reply = replies::Reply::new(Some("progress-card".into()), Some(at), "正在读取截图");
        assert!(replies::project(&f.state.store, &f.member.session_id, &[reply]).unwrap());
        assert!(super::super::record_turn_with_work(
            &f.state.store,
            &f.team,
            &f.member,
            "正在读取截图",
            None,
            "progress-card",
            true
        ));
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(events
            .iter()
            .any(|event| event.payload["autoProjected"] == true
                && event.payload["attemptId"].is_null()));
        assert!(f.scan(at).is_empty());
        assert!(f.scan(at + 120_000).is_empty());
        let second = f.scan(at + deadline).pop().unwrap();
        assert_ne!(second.id, first.id);
        assert_eq!(second.since, at);
        assert_eq!(second.last_progress_at, Some(at));
        // 有工作狀態變化（如進入等待確認後恢復執行）、但沒有新的原生事件時，也從解除時間重新觀察。
        let ended = at + deadline + 10_000;
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        rt.observe_cli(CliState::Waiting, Default::default(), ended);
        assert!(f.scan(ended).is_empty());
        rt.observe_cli(CliState::Busy, Default::default(), ended + 1_000);
        assert!(f.scan(ended + 120_000).is_empty());
        let third = f.scan(ended + deadline).pop().unwrap();
        assert_eq!(third.attempt_id, attempt);
        assert_eq!(third.since, ended);
        assert_eq!(third.last_progress_at, Some(at));
        assert_ne!(third.id, second.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn progress_report_survives_native_conclusion_and_outbox_recovery() {
        let f = ProgressFixture::new();
        let attempt = f.task("parent", "assign", 0);
        let store = &f.state.store;
        let task = task(store, &f.team.id, "parent").unwrap();
        let at = f.base + 1;
        {
            let db = store.0.lock().unwrap();
            reported(
                &db,
                &task,
                &f.member.session_id,
                Some("running"),
                "已完成第一步",
                false,
                at,
            )
            .unwrap();
            conclude_current(&db, &task, "native-end", at + 1).unwrap();
        }
        running_runtime(&f.state.sessions, &f.member.session_id)
            .unwrap()
            .observe_cli(CliState::Idle, Default::default(), at + 1);
        let attention = f.scan(at + 1 + CONCLUSION_GRACE).pop().unwrap();
        assert_eq!(attention.kind, Kind::AwaitingInstruction);
        assert_eq!(attention.attempt_id, attempt);
        assert!(unfinished(store, &f.team.id, &f.member.session_id));
        outbox::recover(store).unwrap();
        let count = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM team_watchdog_outbox WHERE incident_id=?1",
                [&attention.id],
                |r| r.get::<_, usize>(0),
            )
            .unwrap();
        assert_eq!(count, 0);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn newer_assignment_resolves_old_no_conclusion_but_retains_write_failure() {
        let f = ProgressFixture::new();
        let old = f.task("parent", "assign", 0);
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        rt.observe_cli(CliState::Idle, Default::default(), f.base);
        let at = f.base + CONCLUSION_GRACE + 1;
        let first = f.scan(at).pop().unwrap();
        assert_eq!(first.kind, Kind::NoConclusion);
        let child = f.task("child", "assign", 0); // 相同 queued_at，依 attempt rowid 分先後。
        for phase in ["queued", "failed", "partial"] {
            f.state
                .store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_task_attempts SET write_state=?1 WHERE id=?2",
                    params![phase, child],
                )
                .unwrap();
            assert!(f.scan(at).iter().any(|a| a.id == first.id), "{phase}");
        }
        f.state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_task_attempts SET write_state='written' WHERE id=?1",
                [&child],
            )
            .unwrap();
        let newer = f.scan(at + 1);
        assert_eq!(newer.len(), 1);
        assert_eq!(newer[0].attempt_id, child);
        {
            let db = f.state.store.0.lock().unwrap();
            assert!(db
                .query_row(
                    "SELECT resolved_at IS NOT NULL FROM team_watchdog_incidents WHERE id=?1",
                    [first.id],
                    |r| r.get::<_, bool>(0)
                )
                .unwrap());
            db.execute(
                "UPDATE team_task_attempts SET write_state='failed' WHERE id=?1",
                [&old],
            )
            .unwrap();
        }
        assert!(f
            .scan(at + 2)
            .iter()
            .any(|a| a.attempt_id == old && a.kind == Kind::SendFailed));
    }

    #[test]
    fn reminder_waits_for_delivery_and_a_full_idle_window() {
        let mut task = candidate();
        task.confirmed = task.written;
        task.reminder_queue = Some("remind".into());
        let mut obs = observed();
        obs.reminder_in_queue = true;
        let delivered = 90_000;
        assert_eq!(kind(&task, &obs, Profile::Standard, delivered), None);
        obs.reminder_in_queue = false;
        task.work.progress_at = Some(delivered);
        assert_eq!(
            kind(
                &task,
                &obs,
                Profile::Standard,
                delivered + CONCLUSION_GRACE - 1
            ),
            None
        );
        assert_eq!(
            kind(&task, &obs, Profile::Standard, delivered + CONCLUSION_GRACE),
            Some(Kind::NoConclusion)
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn later_delivery_preserves_approval_owned_by_previous_attempt() {
        let f = ProgressFixture::new();
        let old = f.task("parent", "assign", 0);
        let child = f.task("child", "assign", 500);
        for phase in ["queued", "failed", "partial"] {
            f.state
                .store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_task_attempts SET write_state=?1 WHERE id=?2",
                    params![phase, child],
                )
                .unwrap();
            assert!(f
                .scan(f.base + Profile::Standard.progress())
                .iter()
                .any(|a| a.attempt_id == old && a.kind == Kind::NoProgress));
        }
        f.state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_task_attempts SET write_state='written' WHERE id=?1",
                [&child],
            )
            .unwrap();
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        let (mut prompt, _rx) = crate::approvals::pending_for_test(
            "approval",
            json!({"tool_name":"Bash","tool_input":{}}),
        );
        prompt.view.at = f.base + 10;
        rt.approvals.lock().unwrap().push(prompt);
        assert!(f
            .scan(f.base + 10 + APPROVAL_GRACE)
            .iter()
            .any(|a| a.attempt_id == old && a.kind == Kind::AwaitingApproval));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watchdog_steering_activity_prevents_a_false_alarm_on_the_original_task() {
        let f = ProgressFixture::new();
        let original = f.task("T185", "assign", 0);
        let steering = f.task("T188", "steer", 120_000);
        let at = f.base + 890_000;
        // 歸屬仍在新任務，後續停滯只對最新派送開案。
        let store = &f.state.store;
        store.0.lock().unwrap().execute("INSERT INTO team_watchdog_work(attempt_id,team_id,progress_at,inherits_input) VALUES(?1,?3,?2,1)",params![steering,at,f.team.id]).unwrap();
        record_native_activity(store, &f.member.session_id, at).unwrap();
        assert!(f.scan(f.base + 1_030_000).is_empty());
        let deadline = Profile::Standard.progress();
        let mut findings = f.scan(at + deadline);
        findings.sort_by(|a, b| a.attempt_id.cmp(&b.attempt_id));
        assert_eq!(
            findings
                .iter()
                .map(|a| a.attempt_id.as_str())
                .collect::<Vec<_>>(),
            [steering.as_str()]
        );
        assert!(findings
            .iter()
            .all(|a| a.kind == Kind::NoProgress && a.last_progress_at == Some(at)));
        let db = store.0.lock().unwrap();
        assert!(work(&db, &original).unwrap().progress_at.is_none()); // 沒有偽造較舊派工的原生歸屬。
        let pending = outbox::summary(&db, &f.team.id).unwrap();
        assert_eq!(pending.0, 1); // 只為新派送建立通知。
    }

    #[test]
    fn watchdog_reports_and_reply_boundaries_keep_consecutive_tasks_separate() {
        let store = super::super::tests::temp_store();
        let (t158, a) = fixture(&store, "T158", "member", "q158");
        let (t159, b) = fixture(&store, "T159", "member", "q159");
        {
            let db = store.0.lock().unwrap();
            let report = reported(&db, &t158, "member", None, "结论", false, 1200).unwrap();
            assert_eq!(report["attemptId"], a.as_str());
            assert_eq!(report["workKind"], "conclusion");
            assert!(work(&db, &b).unwrap().conclusion.is_none());
            assert_eq!(
                reported(&db, &t159, "member", Some("running"), "进度", false, 1201).unwrap()
                    ["workKind"],
                "progress"
            );
            use transcript::Event;
            let user = |id: &str, at| Event::User {
                uuid: Some(id.into()),
                at: Some(at),
                text: "请求".into(),
                images: None,
                origin: None,
            };
            let reply = |id: &str, at| Event::Assistant {
                uuid: Some(id.into()),
                at: Some(at),
                cwd: None,
                text: "回复".into(),
                model: None,
                fast: false,
                phase: None,
            };
            native_progress(
                &db,
                &b,
                "user:t159",
                1100,
                true,
                false,
                &[
                    (7, user("t159", 1100)),
                    (8, reply("belongs", 1190)),
                    (9, user("other", 1250)),
                    (10, reply("unrelated", 1270)),
                ],
            )
            .unwrap();
            assert_eq!(work(&db, &b).unwrap().reply.as_deref(), Some("belongs"));
            assert_eq!(work(&db, &b).unwrap().progress_at, Some(1201));
        }
        assert_eq!(
            projected(
                &store.0.lock().unwrap(),
                "watch",
                "member",
                "unrelated",
                false
            )
            .unwrap()["workKind"],
            "progress"
        );
        assert_eq!(
            projected(&store.0.lock().unwrap(), "watch", "member", "belongs", true).unwrap()
                ["workKind"],
            "progress"
        );
        assert_eq!(
            projected(
                &store.0.lock().unwrap(),
                "watch",
                "member",
                "belongs",
                false
            )
            .unwrap()["workKind"],
            "conclusion"
        );
        assert!(work(&store.0.lock().unwrap(), &b)
            .unwrap()
            .conclusion
            .is_some());
        let db = store.0.lock().unwrap();
        let first = rounds(&db, "watch", &t158.id, Some(&a)).unwrap().cycle_id;
        let untouched = rounds(&db, "watch", &t159.id, Some(&b)).unwrap().cycle_id;
        reopen(&db, &t158, 2_000).unwrap();
        assert_ne!(
            rounds(&db, "watch", &t158.id, Some(&a)).unwrap().cycle_id,
            first
        );
        assert_eq!(
            rounds(&db, "watch", &t159.id, Some(&b)).unwrap().cycle_id,
            untouched
        );
        assert_eq!(
            latest(&db, "watch", &t158.id).unwrap().as_deref(),
            Some(a.as_str())
        );
    }

    #[test]
    fn watchdog_attributes_an_automatic_round_until_the_next_real_input() {
        use transcript::Event;
        let store = super::super::tests::temp_store();
        let (task, attempt) = fixture(&store, "background", "member", "q");
        let user = |id: &str, at| Event::User {
            uuid: Some(id.into()),
            at: Some(at),
            text: "输入".into(),
            images: None,
            origin: None,
        };
        let reply = |id: &str, at| Event::Assistant {
            uuid: Some(id.into()),
            at: Some(at),
            cwd: None,
            text: "回复".into(),
            model: None,
            fast: false,
            phase: None,
        };
        let close = Event::Turn {
            at: Some(1200),
            ms: 100,
            messages: None,
            cost: None,
            tps: None,
            tokens: None,
        };
        {
            let db = store.0.lock().unwrap();
            native_progress(
                &db,
                &attempt,
                "user:assigned",
                1100,
                true,
                false,
                &[
                    (1, user("assigned", 1100)),
                    (2, reply("started", 1190)),
                    (3, close),
                ],
            )
            .unwrap();
            assert!(!work(&db, &attempt).unwrap().open);
            assert!(work(&db, &attempt).unwrap().inherits_input);
            assert_eq!(
                projected(&db, "watch", "member", "started", true).unwrap()["workKind"],
                "progress"
            );
            native_progress(
                &db,
                &attempt,
                "user:assigned",
                1100,
                false,
                false,
                &[
                    (
                        4,
                        Event::Notice {
                            at: Some(2000),
                            text: "后台命令结束".into(),
                            tool: None,
                        },
                    ),
                    (5, reply("result", 2190)),
                    (6, user("other", 2500)),
                    (7, reply("unrelated", 2600)),
                ],
            )
            .unwrap();
            assert!(!work(&db, &attempt).unwrap().inherits_input);
            assert_eq!(
                projected(&db, "watch", "member", "unrelated", false).unwrap()["workTaskId"],
                Value::Null
            );
            assert_eq!(work(&db, &attempt).unwrap().progress_at, Some(2190));
        }
        assert!(unfinished(&store, "watch", "member"));
        assert_eq!(
            projected(&store.0.lock().unwrap(), "watch", "member", "result", false).unwrap()
                ["workTaskId"],
            task.id
        );
        assert!(!unfinished(&store, "watch", "member"));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watchdog_successful_resend_and_reassign_release_the_original_notice_cap() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let src = dir.path().join("project");
        std::fs::create_dir(&src).unwrap();
        let project = state
            .store
            .add_project("测试", src.to_str().unwrap())
            .unwrap();
        let credential = Credential {
            id: "test".into(),
            token_id: "test".into(),
            device: false,
        };
        for (action, name) in [
            (Action::Resend, "watch-resend-cap"),
            (Action::Reassign, "watch-reassign-cap"),
        ] {
            let mut team = super::super::tests::team(name);
            team.project_id = project.id.clone();
            insert_team(&state.store, &team).unwrap();
            let mut member = super::super::tests::sample_member(
                name,
                &format!("pending:{name}-a"),
                "甲",
                "member",
                false,
                1,
            );
            member.agent = "shell".into();
            insert_member(&state.store, &member).unwrap();
            let (sid, _) =
                ensure_member_running(&state.sessions, &state.store, &team, &mut member).unwrap();
            let runtime = running_runtime(&state.sessions, &sid).unwrap();
            runtime.wait_shell_ready();
            let mut next = super::super::tests::sample_member(
                name,
                &format!("pending:{name}-b"),
                "乙",
                "member",
                false,
                2,
            );
            next.agent = "shell".into();
            insert_member(&state.store, &next).unwrap();
            let task = super::super::tests::task(name, name, &sid, "blocked");
            let attempt = format!("{name}-attempt");
            let id = format!("{attempt}:sendFailed");
            {
                let db = state.store.0.lock().unwrap();
                write_task(&db, &task, Some("q")).unwrap();
                db.execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,body) VALUES(?1,?2,?2,?3,'q','assign','',1,'failed','测试任务')",params![attempt,name,sid]).unwrap();
                let a = Attention {
                    id: id.clone(),
                    task_id: task.id.clone(),
                    attempt_id: attempt.clone(),
                    session_id: Some(sid.clone()),
                    kind: Kind::SendFailed,
                    since: 1,
                    last_progress_at: None,
                    evidence_level: "confirmed".into(),
                    delivery_state: "none".into(),
                    reason: "消息尚未写入".into(),
                    actions: vec![action.key().into()],
                    approval_id: None,
                    reply_key: None,
                };
                reconcile(&db, name, &[], &[a], 2).unwrap();
            }
            let payload = json!({"entries":[{"kind":"turn","taskId":task.id}]});
            for _ in 0..notice::TASK_NOTICE_LIMIT {
                notice::record_delivery(&state.store, name, &payload);
            }
            assert!(!queue_notice(
                &state.store,
                &team,
                &member,
                Notice::new(NoticeKind::Turn, &member, Some(&task))
            ));
            assert_eq!(notice::task_notice_state(name, &task.id), (3, true));
            let req = Request {
                incident_id: id,
                attempt_id: attempt,
                request_id: format!("req-{name}"),
                confirm_possible_duplicate: Some(true),
                assignee_session_id: Some(next.session_id),
                note: None,
                page: None,
                owner_key: None,
            };
            assert!(act(&state, &credential, name, &task.id, action, req).is_ok());
            assert_eq!(notice::task_notice_state(name, &task.id), (0, false));
        }
    }

    #[test]
    fn watchdog_legacy_deadlines_begin_at_real_activity_and_stop_for_a_projected_conclusion() {
        let store = super::super::tests::temp_store();
        let team = super::super::tests::team("watch");
        insert_team(&store, &team).unwrap();
        let task = super::super::tests::task("watch", "existing", "member", "running");
        insert_task(&store, &task).unwrap();
        let found = candidates(&store, "watch", 1000).unwrap();
        let legacy = &found[0];
        assert_eq!(legacy.phase, "legacy");
        let busy = Observed {
            cli: CliState::Busy,
            ..observed()
        };
        assert_eq!(kind(legacy, &busy, Profile::Standard, 901_000), None);
        let idle = Observed {
            idle_since: Some(900_100),
            ..observed()
        };
        assert_eq!(kind(legacy, &idle, Profile::Standard, 910_000), None);
        let working = Observed {
            member_progress_at: Some(900_000),
            ..busy
        };
        assert_eq!(kind(legacy, &working, Profile::Standard, 1_799_999), None);
        assert_eq!(
            kind(legacy, &working, Profile::Standard, 1_800_000),
            Some(Kind::NoProgress)
        );
        let idle = Observed {
            member_progress_at: Some(900_000),
            ..idle
        };
        assert_eq!(
            kind(legacy, &idle, Profile::Standard, 910_000),
            Some(Kind::NoConclusion)
        );
        assert_eq!(
            conclude_current(&store.0.lock().unwrap(), &task, "last-reply", 900_101).unwrap()
                ["workKind"],
            "conclusion"
        );
        let updated = candidates(&store, "watch", 909_000).unwrap();
        assert_eq!(kind(&updated[0], &idle, Profile::Standard, 910_000), None);
        assert_eq!(
            kind(
                &updated[0],
                &Observed {
                    member_progress_at: Some(915_000),
                    cli: CliState::Busy,
                    ..observed()
                },
                Profile::Standard,
                1_815_000
            ),
            Some(Kind::NoProgress)
        );
        let exited = Observed {
            presence: Presence::Exited,
            ..observed()
        };
        assert_eq!(
            kind(legacy, &exited, Profile::Relaxed, 121_000),
            Some(Kind::Exited)
        );
    }

    #[test]
    fn watchdog_late_task_report_clears_unconfirmed_start() {
        let store = super::super::tests::temp_store();
        let (reported_task, attempt) = fixture(&store, "T158", "member", "q158");
        let (_, other) = fixture(&store, "T159", "member", "q159");
        {
            let db = store.0.lock().unwrap();
            db.execute("UPDATE team_task_attempts SET confirmed_at=NULL", [])
                .unwrap();
        }
        let at = 660_000; // 超過寫入前游標的十分鐘觀察窗。
        let observation = Observed {
            cli: CliState::Busy,
            ..observed()
        };
        let finding = |id: &str, at| {
            let all = candidates(&store, "watch", at).unwrap();
            kind(
                all.iter().find(|task| task.id == id).unwrap(),
                &observation,
                Profile::Standard,
                at,
            )
        };
        assert_eq!(finding(&attempt, at), Some(Kind::NotStarted));
        assert_eq!(finding(&other, at), Some(Kind::NotStarted));
        assert_eq!(
            reported(
                &store.0.lock().unwrap(),
                &reported_task,
                "member",
                Some("running"),
                "进度",
                false,
                at
            )
            .unwrap()["workKind"],
            "progress"
        );
        assert_eq!(finding(&attempt, at), None);
        assert_eq!(finding(&other, at), Some(Kind::NotStarted));
    }

    #[test]
    fn watchdog_reopens_approval_stagnation_and_stopped_work_as_new_episodes() {
        let store = super::super::tests::temp_store();
        let team = super::super::tests::team("watch");
        insert_team(&store, &team).unwrap();
        let candidate = candidate();
        for kind in [Kind::AwaitingApproval, Kind::NoProgress, Kind::NoConclusion] {
            let (task, attempt) = fixture(&store, kind.key(), "member", kind.key());
            let make = |since, approval_id| Attention {
                id: format!("{attempt}:{}", kind.key()),
                task_id: task.id.clone(),
                attempt_id: attempt.clone(),
                session_id: Some(candidate.session.clone()),
                kind,
                since,
                last_progress_at: None,
                evidence_level: "inferred".into(),
                delivery_state: "none".into(),
                reason: "需要关注".into(),
                actions: vec![],
                approval_id,
                reply_key: None,
            };
            let first = make(
                1000,
                (kind == Kind::AwaitingApproval).then(|| "approval-a".into()),
            );
            let next = make(
                2000,
                (kind == Kind::AwaitingApproval).then(|| "approval-b".into()),
            );
            let db = store.0.lock().unwrap();
            assert!(reconcile(&db, "watch", &[], std::slice::from_ref(&first), 1100).unwrap());
            db.execute("UPDATE team_watchdog_outbox SET phase='acknowledged',queue_id='first' WHERE incident_id=?1",[&first.id]).unwrap();
            let previous = if kind == Kind::AwaitingApproval {
                vec![first.clone()]
            } else {
                // 有新的工作或受提醒後開始執行，舊事故解除；下一次停滯才重新打開。
                assert!(reconcile(&db, "watch", std::slice::from_ref(&first), &[], 1500).unwrap());
                Vec::new()
            };
            assert!(reconcile(&db, "watch", &previous, std::slice::from_ref(&next), 2100).unwrap());
            let active = open_incidents(&db, "watch")
                .unwrap()
                .into_iter()
                .find(|a| a.task_id == task.id)
                .unwrap();
            assert_ne!(active.id, first.id);
            assert_eq!(
                outbox::phase(&db, &active.id).unwrap().as_deref(),
                Some("pending")
            );
            assert_eq!(
                outbox::phase(&db, &first.id).unwrap().as_deref(),
                Some("acknowledged")
            );
            assert!(!reconcile(&db, "watch", &[active], &[next], 2200).unwrap());
        }
    }

    #[test]
    fn watchdog_member_attention_ignores_old_assignments_before_ordering_by_priority() {
        let task = |id, owner| super::super::tests::task("watch", id, owner, "running");
        let tasks = [
            task("moved", "other"),
            task("active", "member"),
            task("later", "member"),
        ];
        let attention = |id: &str, kind| Attention {
            id: id.into(),
            task_id: id.into(),
            attempt_id: id.into(),
            session_id: Some("member".into()),
            kind,
            since: 1,
            last_progress_at: None,
            evidence_level: "confirmed".into(),
            delivery_state: "none".into(),
            reason: "需要关注".into(),
            actions: vec![],
            approval_id: None,
            reply_key: None,
        };
        let active = HashMap::from([
            ("moved".into(), attention("moved", Kind::AwaitingApproval)),
            ("active".into(), attention("active", Kind::NoConclusion)),
            ("later".into(), attention("later", Kind::NoProgress)),
        ]);
        assert_eq!(
            member_attention(&active, &tasks, "member").unwrap().task_id,
            "active"
        );
        assert!(member_attention(&active, &tasks, "other").is_none());
    }

    #[test]
    fn watchdog_reuses_incident_ids_and_does_not_show_old_versions() {
        let store = super::super::tests::temp_store();
        let team = super::super::tests::team("watch");
        insert_team(&store, &team).unwrap();
        let (task, attempt) = fixture(&store, "task", "member", "q1");
        let attention = Attention {
            id: "incident".into(),
            task_id: task.id.clone(),
            attempt_id: attempt,
            session_id: Some("member".into()),
            kind: Kind::NotStarted,
            since: 1000,
            last_progress_at: None,
            evidence_level: "unknown".into(),
            delivery_state: "none".into(),
            reason: "尚未确认成员已接手".into(),
            actions: vec!["resend".into()],
            approval_id: None,
            reply_key: None,
        };
        {
            let db = store.0.lock().unwrap();
            assert!(reconcile(&db, "watch", &[], std::slice::from_ref(&attention), 61000).unwrap());
            assert!(!reconcile(
                &db,
                "watch",
                std::slice::from_ref(&attention),
                std::slice::from_ref(&attention),
                62000
            )
            .unwrap());
        }
        let current = || active(&store.0.lock().unwrap(), "watch").unwrap();
        assert!(current().contains_key(&task.id));
        let _other = fixture(&store, "new-steering-task", "member", "q2");
        assert!(current().contains_key(&task.id));
        for (status, owner) in [("cancelled", "member"), ("running", "new-member")] {
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "UPDATE team_tasks SET status=?2,assignee_session_id=?3 WHERE id=?1",
                    params![task.id, status, owner],
                )
                .unwrap();
            assert!(current().is_empty());
        }
        let db = store.0.lock().unwrap();
        assert!(reconcile(&db, "watch", std::slice::from_ref(&attention), &[], 63000).unwrap());
        let events: u64 = db
            .query_row(
                "SELECT COUNT(*) FROM team_events WHERE kind='team_watchdog'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(events, 2);
    }

    #[test]
    fn watchdog_detail_uses_the_same_incidents_as_its_summary() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team = super::super::tests::team("watch");
        insert_team(&state.store, &team).unwrap();
        let member = super::super::tests::sample_member(
            &team.id,
            "pending:worker",
            "开发",
            "member",
            false,
            1,
        );
        insert_member(&state.store, &member).unwrap();
        let (task, attempt) = fixture(&state.store, "task", &member.session_id, "q1");

        let snapshot = TaskSnapshot::load(&state.store, &team.id, TaskScope::Open).unwrap();
        let summary = summary_from_tasks(&state, team.clone(), &snapshot).unwrap();
        assert_eq!(summary.stats.attention_tasks, 0);
        assert!(summary.members[0].attention.is_none());

        // 背景掃描在摘要組好後、任務列尚未組好前公布事故。
        let incident = Attention {
            id: "send-failed".into(),
            task_id: task.id.clone(),
            attempt_id: attempt,
            session_id: Some(member.session_id),
            kind: Kind::SendFailed,
            since: 2,
            last_progress_at: None,
            evidence_level: "confirmed".into(),
            delivery_state: "none".into(),
            reason: "消息可能仅写入了一部分".into(),
            actions: vec!["resend".into()],
            approval_id: None,
            reply_key: None,
        };
        reconcile(
            &state.store.0.lock().unwrap(),
            &team.id,
            &[],
            &[incident],
            2,
        )
        .unwrap();

        let views = task_views(
            &state.store,
            &team.id,
            &snapshot.tasks,
            &snapshot.attention,
            vec![json!(task)],
        )
        .unwrap();
        assert!(views[0]["attention"].is_null());

        let detail = latest_detail(&state, team).unwrap();
        assert_eq!(detail.summary.stats.attention_tasks, 1);
        let attention = detail.summary.members[0].attention.as_ref().unwrap();
        assert_eq!(attention.kind, Kind::SendFailed);
        assert_eq!(detail.tasks[0]["attention"], json!(attention));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn heartbeat_tick_reminds_once_and_does_not_alter_watchdog_stuck_detection() {
        let f = ProgressFixture::new();
        let attempt = f.task("T773", "assign", 0);
        let min = 60_000u64;

        // 記錄一次 native_progress（原生進度在第 9 分鐘有在動）。
        {
            let db = f.state.store.0.lock().unwrap();
            native_progress(
                &db,
                &attempt,
                "user:u1",
                f.base,
                true,
                false,
                &[
                    (
                        0,
                        transcript::Event::User {
                            uuid: Some("u1".into()),
                            at: Some(f.base),
                            text: "start".into(),
                            images: None,
                            origin: None,
                        },
                    ),
                    (
                        10,
                        transcript::Event::Notice {
                            at: Some(f.base + 9 * min),
                            text: "工具仍在运行".into(),
                            tool: None,
                        },
                    ),
                ],
            )
            .unwrap();
        }

        // 1. 規則未設 progressMinutes：不提醒。
        assert!(!heartbeat::tick(&f.state, &f.team, f.base + 11 * min).unwrap());
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        assert!(rt.queue.lock().unwrap().items().is_empty());

        // 2. 規則設 progressMinutes = 10：原生進度在動且超過 10 分鐘未回報，提醒一次；重複掃描不再提醒。
        let mut r = rules::TeamRules::legacy();
        r.heartbeat.progress_minutes = Some(10);
        rules::write(&f.state.store.0.lock().unwrap(), &f.team.id, &r).unwrap();

        assert!(heartbeat::tick(&f.state, &f.team, f.base + 10 * min).unwrap());
        {
            let q = rt.queue.lock().unwrap();
            let texts: Vec<&str> = q.items().iter().map(|i| i.text.as_str()).collect();
            assert_eq!(texts, vec![heartbeat::PROGRESS_REMINDER_TEXT]);
        }
        // 再次呼叫 heartbeat::tick：同一派送絕不重複提醒。
        assert!(!heartbeat::tick(&f.state, &f.team, f.base + 20 * min).unwrap());
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);

        // 模擬後端重啟（清空記憶體去重快取）：仍能從資料庫部分索引識別同次派送已提醒，不重複。
        heartbeat::clear_team_cache(&f.team.id);
        assert!(!heartbeat::tick(&f.state, &f.team, f.base + 21 * min).unwrap());
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);

        // 3. 模擬改派／換人（建立新負責人 member2 與新派送 attempt2，舊負責人 60 分鐘前有過進度回報）：
        //    新派送第 1 分鐘不提醒，超過 10 分鐘後會提醒新負責人一次，模擬重啟後也不重複。
        let mut member2 = super::super::tests::sample_member(
            &f.team.id,
            "pending:progress-member-2",
            "开发二",
            "member",
            false,
            2,
        );
        member2.agent = "shell".into();
        insert_member(&f.state.store, &member2).unwrap();
        ensure_member_running(&f.state.sessions, &f.state.store, &f.team, &mut member2).unwrap();
        let rt2 = running_runtime(&f.state.sessions, &member2.session_id).unwrap();
        rt2.wait_shell_ready();
        let reassign_at = f.base + 60 * min;
        rt2.observe_cli(CliState::Busy, Default::default(), reassign_at);
        {
            let mut db = f.state.store.0.lock().unwrap();
            let tx = db.transaction().unwrap();
            let old_task =
                super::super::tests::task(&f.team.id, "T773", &f.member.session_id, "running");
            heartbeat::replace_task_progress_event(
                &tx,
                &f.team.id,
                &f.member.session_id,
                &old_task,
                "上一位负责人的旧进度",
                &json!({"attemptId": attempt}),
                true,
            )
            .unwrap();
            let attempt2 = "a-T773-2";
            tx.execute(
                "UPDATE team_tasks SET assignee_session_id = ?2, queue_id = 'q-2', status = 'running' WHERE id = 'T773'",
                params![f.team.id, member2.session_id],
            )
            .unwrap();
            tx.execute(
                "INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,write_started_at,written_at,confirmed_at)
                 VALUES(?1,?2,'T773',?3,'q-2','reassign','',?4,'written',?4,?4,?4)",
                params![attempt2, f.team.id, member2.session_id, reassign_at as i64],
            )
            .unwrap();
            native_progress(
                &tx,
                attempt2,
                "user:u2",
                reassign_at,
                true,
                false,
                &[
                    (
                        0,
                        transcript::Event::User {
                            uuid: Some("u2".into()),
                            at: Some(reassign_at),
                            text: "reassign".into(),
                            images: None,
                            origin: None,
                        },
                    ),
                    (
                        10,
                        transcript::Event::Notice {
                            at: Some(reassign_at + 30_000),
                            text: "新负责人开工".into(),
                            tool: None,
                        },
                    ),
                ],
            )
            .unwrap();
            tx.commit().unwrap();
        }

        // 換人後第 1 分鐘：不應沿用上一位負責人的舊回報而誤提醒。
        assert!(!heartbeat::tick(&f.state, &f.team, reassign_at + min).unwrap());
        assert!(rt2.queue.lock().unwrap().items().is_empty());

        // 推進新負責人原生進度到第 9 分鐘，滿 10 分鐘後應提醒新負責人一次（不受舊負責人已提醒過影響）。
        {
            let db = f.state.store.0.lock().unwrap();
            native_progress(
                &db,
                "a-T773-2",
                "user:u2",
                reassign_at,
                false,
                false,
                &[(
                    20,
                    transcript::Event::Notice {
                        at: Some(reassign_at + 9 * min),
                        text: "新负责人持续推进".into(),
                        tool: None,
                    },
                )],
            )
            .unwrap();
        }
        assert!(heartbeat::tick(&f.state, &f.team, reassign_at + 10 * min).unwrap());
        {
            let q = rt2.queue.lock().unwrap();
            let texts: Vec<&str> = q.items().iter().map(|i| i.text.as_str()).collect();
            assert_eq!(texts, vec![heartbeat::PROGRESS_REMINDER_TEXT]);
        }
        // 再次掃描與模擬重啟後：不對新派送重複提醒。
        heartbeat::clear_team_cache(&f.team.id);
        assert!(!heartbeat::tick(&f.state, &f.team, reassign_at + 12 * min).unwrap());
        assert_eq!(rt2.queue.lock().unwrap().items().len(), 1);

        // 4. 看守判斷卡住仍以原生進度為準：距離新負責人最後原生進度（reassign_at + 9m）達 15 分鐘照常回 NoProgress。
        let stuck = f.scan(reassign_at + 9 * min + Profile::Standard.progress());
        assert_eq!(stuck.len(), 1);
        assert_eq!(stuck[0].kind, Kind::NoProgress);

        heartbeat::clear_team_cache(&f.team.id);
    }

    #[cfg(target_os = "linux")]
    fn enqueue_progress_reminder_for(
        f: &ProgressFixture,
        task_code: &str,
        offset_min: u64,
    ) -> (String, String) {
        let min = 60_000u64;
        let attempt = f.task(task_code, "assign", offset_min * min);
        let started = f.base + offset_min * min;
        {
            let db = f.state.store.0.lock().unwrap();
            let mut r = rules::TeamRules::legacy();
            r.heartbeat.progress_minutes = Some(10);
            rules::write(&db, &f.team.id, &r).unwrap();
            native_progress(
                &db,
                &attempt,
                &format!("user:u-{task_code}"),
                started,
                true,
                false,
                &[
                    (
                        0,
                        transcript::Event::User {
                            uuid: Some(format!("u-{task_code}")),
                            at: Some(started),
                            text: "start".into(),
                            images: None,
                            origin: None,
                        },
                    ),
                    (
                        10,
                        transcript::Event::Notice {
                            at: Some(started + 9 * min),
                            text: "工具仍在运行".into(),
                            tool: None,
                        },
                    ),
                ],
            )
            .unwrap();
        }
        assert!(heartbeat::tick(&f.state, &f.team, started + 10 * min).unwrap());
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        let queue_id = {
            let q = rt.queue.lock().unwrap();
            let item = q
                .items()
                .iter()
                .find(|i| {
                    i.progress_reminder
                        .as_ref()
                        .is_some_and(|r| r.task_id == task_code && r.attempt_id == attempt)
                })
                .expect("进度提醒应已入列并绑定任务与派送");
            assert_eq!(item.text, heartbeat::PROGRESS_REMINDER_TEXT);
            item.id.clone()
        };
        (attempt, queue_id)
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn progress_reminder_withdrawn_when_member_reports_done_in_same_turn() {
        let f = ProgressFixture::new();
        let (attempt, queue_id) = enqueue_progress_reminder_for(&f, "T857-done", 0);
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        let before_input = rt.input_at.load(Ordering::Relaxed);

        // 同一輪內成員回報完成：第一道防線應立即撤回佇列裡尚未送出的進度提醒並記錄撤回事件。
        ipc_report(
            &f.state,
            &f.team,
            &f.member,
            &json!({
                "task": "T857-done",
                "status": "done",
                "commits": ["无"],
                "changes": "已完成功能与测试",
                "verification": "单元测试通过",
                "notes": "无",
            }),
        )
        .unwrap();

        assert!(
            rt.queue.lock().unwrap().items().is_empty(),
            "回报 done 后队列里不应残留进度提醒"
        );
        assert!(
            f.state
                .store
                .session_queue(&f.member.session_id)
                .unwrap()
                .is_empty(),
            "持久化队列也应同步移除已撤回的进度提醒"
        );
        assert_eq!(
            rt.input_at.load(Ordering::Relaxed),
            before_input,
            "成员 CLI 不应收到已撤回的进度提醒"
        );
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        let withdrawn = events
            .iter()
            .find(|e| e.kind == "system" && e.payload["heartbeatReminderWithdrawn"] == true)
            .expect("时间线应记录进度提醒已撤回");
        assert_eq!(withdrawn.task_id.as_deref(), Some("T857-done"));
        assert_eq!(withdrawn.payload["attemptId"], attempt);
        assert_eq!(withdrawn.payload["queueId"], queue_id);
        assert!(
            withdrawn.payload["text"]
                .as_str()
                .unwrap_or("")
                .contains("已撤回任务 T857-done"),
            "撤回文案应标明任务编号：{:?}",
            withdrawn.payload
        );

        heartbeat::clear_team_cache(&f.team.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn progress_reminder_withdrawn_on_cancel_and_reassign() {
        let f = ProgressFixture::new();
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();

        // 情境 A：任務被取消後撤回進度提醒。
        let (attempt_cancel, q_cancel) = enqueue_progress_reminder_for(&f, "T857-cancel", 0);
        cancel_team_task(&f.state, &f.team.id, "T857-cancel", None)
            .unwrap()
            .expect("取消任务应成功");
        assert!(
            rt.queue.lock().unwrap().items().is_empty(),
            "任务取消后队列里不应残留进度提醒"
        );
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            events.iter().any(|e| {
                e.kind == "system"
                    && e.payload["heartbeatReminderWithdrawn"] == true
                    && e.task_id.as_deref() == Some("T857-cancel")
                    && e.payload["attemptId"] == attempt_cancel
                    && e.payload["queueId"] == q_cancel
            }),
            "任务取消后应记录进度提醒撤回事件"
        );

        // 情境 B：任務被改派給另一位成員後，原負責人的進度提醒被撤回、不會送出。
        let mut member2 = super::super::tests::sample_member(
            &f.team.id,
            "pending:progress-member-reassign",
            "开发二",
            "member",
            false,
            2,
        );
        member2.agent = "shell".into();
        insert_member(&f.state.store, &member2).unwrap();
        ensure_member_running(&f.state.sessions, &f.state.store, &f.team, &mut member2).unwrap();
        running_runtime(&f.state.sessions, &member2.session_id)
            .unwrap()
            .wait_shell_ready();

        let (attempt_reassign, q_reassign) = enqueue_progress_reminder_for(&f, "T857-reassign", 20);
        let before_input = rt.input_at.load(Ordering::Relaxed);
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let _ = runtime
            .block_on(reassign_task(
                State(f.state.clone()),
                Path((f.team.id.clone(), "T857-reassign".into())),
                Json(ReassignTaskRequest {
                    assignee_session_id: member2.session_id.clone(),
                    note: None,
                }),
            ))
            .unwrap();
        assert!(
            rt.queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .all(|i| i.progress_reminder.is_none()),
            "任务改派后原负责人队列里不应残留进度提醒"
        );
        assert_eq!(
            rt.input_at.load(Ordering::Relaxed),
            before_input,
            "改派后原负责人 CLI 不应收到进度提醒"
        );
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            events.iter().any(|e| {
                e.kind == "system"
                    && e.payload["heartbeatReminderWithdrawn"] == true
                    && e.task_id.as_deref() == Some("T857-reassign")
                    && e.payload["attemptId"] == attempt_reassign
                    && e.payload["queueId"] == q_reassign
            }),
            "任务改派后应记录进度提醒撤回事件"
        );

        heartbeat::clear_team_cache(&f.team.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn progress_reminder_delivers_normally_while_task_is_still_running() {
        let f = ProgressFixture::new();
        let (_attempt, queue_id) = enqueue_progress_reminder_for(&f, "T857-live", 0);
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();
        let before_input = rt.input_at.load(Ordering::Relaxed);

        let item = {
            let mut q = rt.queue.lock().unwrap();
            assert!(q.next(CliState::Idle, f.base + 700_000).is_none());
            q.next(CliState::Idle, f.base + 701_000)
                .expect("空闲 settle 后应取出进度提醒")
        };
        assert_eq!(item.id, queue_id);
        crate::queue::deliver(&f.state, &rt, &item).unwrap();

        assert!(
            rt.input_at.load(Ordering::Relaxed) > before_input,
            "任务仍在进行中时进度提醒应照常写入成员 CLI"
        );
        assert!(rt.queue.lock().unwrap().items().is_empty());
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            !events
                .iter()
                .any(|e| e.payload["heartbeatReminderWithdrawn"] == true),
            "正常送出的进度提醒不应记录撤回事件"
        );

        heartbeat::clear_team_cache(&f.team.id);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn progress_reminder_discarded_before_send_on_stale_race_and_unblocks_next_item() {
        let f = ProgressFixture::new();
        let rt = running_runtime(&f.state.sessions, &f.member.session_id).unwrap();

        // 情境 A：模擬撤回漏掉的競態（直接把資料庫任務改為 done），送出前第二道防線必須丟棄不送、
        // 記錄撤回事件，並清掉 sent 占位讓下一則訊息立刻可送。
        let (attempt_done, q_done) = enqueue_progress_reminder_for(&f, "T857-race-done", 0);
        let follow = rt
            .queue
            .lock()
            .unwrap()
            .push_group_with_origins(
                &["下一项待发消息".to_string()],
                f.base + 601_000,
                crate::queue::TeamKind::Task,
                None,
                None,
                false,
                |_, _| Ok(()),
            )
            .unwrap()
            .remove(0);
        f.state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET status = 'done' WHERE id = 'T857-race-done'",
                [],
            )
            .unwrap();
        let before_input = rt.input_at.load(Ordering::Relaxed);
        let item = {
            let mut q = rt.queue.lock().unwrap();
            assert!(q.next(CliState::Idle, f.base + 700_000).is_none());
            q.next(CliState::Idle, f.base + 701_000).unwrap()
        };
        assert_eq!(item.id, q_done);
        crate::queue::deliver(&f.state, &rt, &item).unwrap();

        assert_eq!(
            rt.input_at.load(Ordering::Relaxed),
            before_input,
            "任务已完成后第二道防线必须丢弃，不得写入任何字节到 CLI"
        );
        let next_item = {
            let mut q = rt.queue.lock().unwrap();
            assert_eq!(q.items().len(), 1);
            assert_eq!(q.items()[0].id, follow.id);
            // 丟棄後不應白等 PICKUP_MS（8 秒），2 次 Idle 後立刻取出下一則。
            assert!(q.next(CliState::Idle, f.base + 701_100).is_none());
            q.next(CliState::Idle, f.base + 701_200)
                .expect("丢弃后下一则排队消息应立即可送")
        };
        assert_eq!(next_item.id, follow.id);
        rt.queue.lock().unwrap().finish(&follow.id, None).unwrap();
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            events.iter().any(|e| {
                e.kind == "system"
                    && e.payload["heartbeatReminderWithdrawn"] == true
                    && e.task_id.as_deref() == Some("T857-race-done")
                    && e.payload["attemptId"] == attempt_done
                    && e.payload["queueId"] == q_done
            }),
            "第二道防线丢弃时也应记录撤回事件"
        );

        // 情境 B：任務仍是 running，但已有更新的派送（同成員續派），舊派送的提醒在送出前同樣丟棄不送。
        let (attempt_old, q_old) = enqueue_progress_reminder_for(&f, "T857-race-attempt", 20);
        {
            let db = f.state.store.0.lock().unwrap();
            db.execute(
                "UPDATE team_tasks SET queue_id = 'q-newer' WHERE id = 'T857-race-attempt'",
                [],
            )
            .unwrap();
            db.execute(
                "INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state,written_at,confirmed_at)
                 VALUES('a-T857-race-attempt-2',?1,'T857-race-attempt',?2,'q-newer','resume','',?3,'written',?3,?3)",
                params![f.team.id, f.member.session_id, (f.base + 2_000_000) as i64],
            )
            .unwrap();
        }
        let before_input = rt.input_at.load(Ordering::Relaxed);
        let stale_item = {
            let mut q = rt.queue.lock().unwrap();
            assert!(q.next(CliState::Idle, f.base + 2_010_000).is_none());
            q.next(CliState::Idle, f.base + 2_011_000).unwrap()
        };
        assert_eq!(stale_item.id, q_old);
        crate::queue::deliver(&f.state, &rt, &stale_item).unwrap();
        assert_eq!(
            rt.input_at.load(Ordering::Relaxed),
            before_input,
            "旧派送的进度提醒在送出前必须丢弃，不得写入 CLI"
        );
        assert!(rt.queue.lock().unwrap().items().is_empty());
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            events.iter().any(|e| {
                e.kind == "system"
                    && e.payload["heartbeatReminderWithdrawn"] == true
                    && e.task_id.as_deref() == Some("T857-race-attempt")
                    && e.payload["attemptId"] == attempt_old
                    && e.payload["queueId"] == q_old
            }),
            "旧派送提醒被第二道防线丢弃后应记录撤回事件"
        );
        f.state
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET status = 'done' WHERE id = 'T857-race-attempt'",
                [],
            )
            .unwrap();

        // 情境 C：提醒已被排程取出標成 Sending 時成員才回報 done（第一道防線不碰 Sending，由第二道防線接手丟棄）。
        let (attempt_inflight, q_inflight) =
            enqueue_progress_reminder_for(&f, "T857-in-flight", 40);
        let inflight_item = {
            let mut q = rt.queue.lock().unwrap();
            assert!(q.next(CliState::Idle, f.base + 3_200_000).is_none());
            q.next(CliState::Idle, f.base + 3_201_000).unwrap()
        };
        assert_eq!(inflight_item.id, q_inflight);
        assert_eq!(inflight_item.state, crate::queue::Delivery::Sending);

        ipc_report(
            &f.state,
            &f.team,
            &f.member,
            &json!({
                "task": "T857-in-flight",
                "status": "done",
                "commits": ["无"],
                "changes": "刚好在发送前完成",
                "verification": "单元测试通过",
                "notes": "无",
            }),
        )
        .unwrap();
        // 第一道防線不強刪 Sending，由接下來的 deliver（第二道防線）丟棄。
        assert_eq!(rt.queue.lock().unwrap().items().len(), 1);
        let before_input = rt.input_at.load(Ordering::Relaxed);
        crate::queue::deliver(&f.state, &rt, &inflight_item).unwrap();
        assert_eq!(
            rt.input_at.load(Ordering::Relaxed),
            before_input,
            "Sending 期间任务完成时，第二道防线应丢弃且不写入 CLI"
        );
        assert!(rt.queue.lock().unwrap().items().is_empty());
        let events = load_events(&f.state.store, &f.team.id, 0).unwrap();
        assert!(
            events.iter().any(|e| {
                e.kind == "system"
                    && e.payload["heartbeatReminderWithdrawn"] == true
                    && e.task_id.as_deref() == Some("T857-in-flight")
                    && e.payload["attemptId"] == attempt_inflight
                    && e.payload["queueId"] == q_inflight
            }),
            "Sending 竞态被第二道防线丢弃后应记录撤回事件"
        );

        heartbeat::clear_team_cache(&f.team.id);
    }
}

#[cfg(test)]
mod delivery_tests {
    use super::*;

    #[test]
    fn watchdog_round_receipts_deduplicate_and_pause_only_the_current_task() {
        let store = super::super::tests::temp_store();
        let team = super::super::tests::team("watch");
        insert_team(&store, &team).unwrap();
        let make = |code: &str| {
            let mut task = super::super::tests::task("watch", code, "member", "running");
            task.status = "running".into();
            let db = store.0.lock().unwrap();
            write_task(&db, &task, Some(code)).unwrap();
            db.execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state) VALUES(?1,'watch',?1,'member',?1,'assign','',1,'written')", [code]).unwrap();
            task
        };
        let a = make("task-a");
        let b = make("task-b");
        let db = store.0.lock().unwrap();
        let send = |task: &str, cycle: &str, queue: &str, key: &str, progress: bool| {
            let entry = json!({"kind":"turn","taskId":task,"attemptId":task,"cycleId":cycle,"conclusionKey":key,"progress":progress});
            record_notice_rounds(&db, "watch", queue, &json!({"entries":[entry,entry]}), 10)
                .unwrap();
        };
        send(&a.id, &a.id, "progress", "never-counts", true);
        send(&a.id, &a.id, "first", "same", false);
        send(&a.id, &a.id, "replay", "same", false);
        send(&a.id, &a.id, "first", "different-in-same-batch", false);
        assert_eq!(rounds(&db, "watch", &a.id, Some(&a.id)).unwrap().used, 1);
        send(&a.id, &a.id, "second", "k2", false);
        send(&a.id, &a.id, "third", "k3", false);
        let capped = rounds(&db, "watch", &a.id, Some(&a.id)).unwrap();
        assert_eq!((capped.used, capped.paused_by_limit), (3, true));
        assert_eq!(rounds(&db, "watch", &b.id, Some(&b.id)).unwrap().used, 0);
        db.execute(
            "UPDATE team_tasks SET status='running' WHERE id=?1",
            [&a.id],
        )
        .unwrap();
        reopen(&db, &a, 11).unwrap();
        send(&a.id, &a.id, "late", "stale", false);
        let reset = rounds(&db, "watch", &a.id, Some(&a.id)).unwrap();
        assert_eq!((reset.used, reset.paused_by_limit), (0, false));
        assert_ne!(reset.cycle_id, a.id);
    }
}
