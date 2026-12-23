//! 持久保存看守通知。佇列仍是唯一寫入 CLI 的入口；保留佇列與寫入前的個別收據，讓重啟能分辨是否可安全接著送。
use super::*;
use crate::queue::{Delivery, Queued, TeamNoticeDelivery};
use crate::sessions::SendFailure;
use rusqlite::{Connection, OptionalExtension};
use std::path::Path;

const SETTLE: u64 = 5_000;
const MAX_WAIT: u64 = 30_000;
const RETRY_GRACE: u64 = 15_000;
const OBSERVE: u64 = 10 * 60_000;
/// 第一次確定寫入後才開始冷卻；結果不明的寫入不以升級方式重送。
const ESCALATION_MS: u64 = 20 * 60_000;
const BATCH: usize = 10;

pub(super) fn open(db: &Connection, team: &str, id: &str, at: u64) -> Result<()> {
    // 同一事故只排一次；重複掃描只更新事故卡，不以定時器再次開一輪。
    db.execute(
        "INSERT OR IGNORE INTO team_watchdog_outbox(incident_id,team_id,created_at,phase) VALUES(?1,?2,?3,'pending')",
        params![id, team, at],
    )?;
    Ok(())
}

#[cfg(test)]
pub(super) fn phase(db: &Connection, id: &str) -> Result<Option<String>> {
    Ok(db
        .query_row(
            "SELECT phase FROM team_watchdog_outbox WHERE incident_id=?1 ORDER BY delivery_no DESC LIMIT 1",
            [id],
            |r| r.get(0),
        )
        .optional()?)
}

pub(super) fn summary(db: &Connection, team: &str) -> Result<(usize, Option<u64>)> {
    Ok(db.query_row("SELECT COUNT(DISTINCT o.incident_id),MIN(o.created_at) FROM team_watchdog_outbox o
        JOIN team_watchdog_incidents i ON i.id=o.incident_id WHERE o.team_id=?1 AND i.resolved_at IS NULL AND o.phase NOT IN ('acknowledged','dismissed','paused','unconfirmed')",
        [team], |r| Ok((r.get(0)?,r.get(1)?)))?)
}

pub(super) fn pause(db: &Connection, team: &str, id: &str, at: u64) -> Result<()> {
    db.execute("INSERT INTO team_watchdog_outbox(incident_id,team_id,created_at,phase) VALUES(?1,?2,?3,'paused')",params![id,team,at])?;
    Ok(())
}

pub(crate) fn dismiss(db: &Connection, queue: &str) -> Result<()> {
    db.execute("UPDATE team_watchdog_outbox SET phase='dismissed' WHERE queue_id=?1 AND phase IN ('queued','failed')",[queue])?;
    Ok(())
}

pub(crate) fn is_item(item: &Queued) -> bool {
    item.team_notice
        .as_ref()
        .is_some_and(|notice| notice.payload["watchdog"] == true)
}

fn counts(db: &Connection, queue: &str) -> Result<(usize, usize)> {
    let effective = watchdog::EFFECTIVE_CONCLUSION;
    Ok(db.query_row(&format!("SELECT COUNT(*),COUNT(CASE WHEN i.resolved_at IS NULL AND t.status NOT IN ('done','cancelled')
        AND t.assignee_session_id=a.session_id AND NOT EXISTS(SELECT 1 FROM team_watchdog_work w WHERE w.attempt_id=i.attempt_id AND ({effective}) AND (w.concluded_at IS NULL OR w.concluded_at>=i.since))
        AND a.id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)
        THEN 1 END) FROM team_watchdog_outbox o JOIN team_watchdog_incidents i ON i.id=o.incident_id
        LEFT JOIN team_tasks t ON t.id=i.task_id AND t.team_id=i.team_id LEFT JOIN team_task_attempts a ON a.id=i.attempt_id
        WHERE o.queue_id=?1 AND o.phase='queued'"), [queue], |r| Ok((r.get(0)?,r.get(1)?)))?)
}

fn target(db: &Connection, team: &str, session: &str) -> Result<bool> {
    let enabled: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM teams
         WHERE id=?1 AND status!='archived' AND notify_leader=1)",
        [team],
        |r| r.get(0),
    )?;
    Ok(enabled && leadership::effective_leader(db, team)?.is_effective(session))
}

fn release(db: &Connection, queue: &str) -> Result<()> {
    db.execute("UPDATE team_watchdog_outbox SET phase='pending',queue_id=NULL,leader_id=NULL,queued_at=NULL
        WHERE queue_id=?1 AND phase='queued'", [queue])?;
    Ok(())
}

/// 呼叫端持有輸入鎖。成功後即使後端還沒寫第一個位元組就停止，也不能猜測未寫入。
pub(crate) fn begin(
    sessions: &Manager,
    store: &Store,
    runtime: &Runtime,
    session: &str,
    item: &Queued,
) -> Result<bool> {
    let Some(notice) = item.team_notice.as_ref().filter(|_| is_item(item)) else {
        return Ok(true);
    };
    let (conversation, cursor) = replies::before_write(sessions, store, runtime);
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let (count, live) = counts(&tx, &item.id)?;
    let expected: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM team_watchdog_outbox WHERE queue_id=?1 AND leader_id=?2 AND phase='queued')", params![item.id,session], |r|r.get(0))?;
    let same_epoch = match &item.leader_route {
        Some(route) => route.team_id == notice.team_id && route.accepts_delivery(&tx, session)?,
        None => leadership::effective_leader(&tx, &notice.team_id)?.leadership_epoch == 0,
    };
    let accepted = count > 0
        && count == live
        && expected
        && same_epoch
        && target(&tx, &notice.team_id, session)?;
    if accepted {
        let cursor = cursor.map(|c| serde_json::to_string(&c)).transpose()?;
        tx.execute("UPDATE team_watchdog_outbox SET phase='writing', started_at=?2, conversation_id=?3,
           checkpoint=?4, anchored=?5, digest=?6 WHERE queue_id=?1 AND phase='queued' AND leader_id=?7",
           params![item.id,now(),conversation,cursor,cursor.is_some(),attempts::digest(&item.text),session])?;
    } else {
        release(&tx, &item.id)?;
    }
    tx.commit()?;
    Ok(accepted)
}

pub(crate) fn written(db: &Connection, queue: &str, at: u64) -> Result<()> {
    db.execute("UPDATE team_watchdog_outbox SET phase='written',finished_at=?2,written_at=?2 WHERE queue_id=?1 AND phase='writing'", params![queue,at])?;
    Ok(())
}

pub(crate) fn failed(store: &Store, queue: &str, failure: &SendFailure, at: u64) -> Result<()> {
    store.0.lock().unwrap().execute(
        "UPDATE team_watchdog_outbox SET phase=?2,finished_at=?3,block_reason='queueFailed'
        WHERE queue_id=?1 AND phase IN ('queued','writing')",
        params![
            queue,
            if failure.partial {
                "uncertain"
            } else {
                "failed"
            },
            at
        ],
    )?;
    Ok(())
}

/// 持久的 Sending 可能只代表佇列已保留此項。只有在尚無寫入前收據時才繼續原項。
pub(crate) fn recovered_item(store: &Store, queue: &str) -> Result<Option<Delivery>> {
    let db = store.0.lock().unwrap();
    let phase: Option<String> = db
        .query_row(
            "SELECT phase FROM team_watchdog_outbox WHERE queue_id=?1 LIMIT 1",
            [queue],
            |r| r.get(0),
        )
        .optional()?;
    Ok(match phase.as_deref() {
        Some("queued") => Some(Delivery::Pending),
        Some("writing" | "uncertain" | "failed") => Some(Delivery::Failed),
        _ => None,
    })
}

pub(super) fn replace_leader(
    db: &Connection,
    team: &str,
    previous: &str,
    next: &str,
    conversation: Option<&str>,
) -> Result<()> {
    db.execute(
        "UPDATE team_watchdog_outbox SET leader_id=?3 WHERE team_id=?1 AND leader_id=?2 AND
      (phase='queued' OR (phase IN ('written','uncertain') AND conversation_id=?4))",
        params![team, previous, next, conversation],
    )?;
    Ok(())
}

pub(super) fn recover(store: &Store) -> Result<()> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    tx.execute("UPDATE team_watchdog_outbox SET phase='uncertain', block_reason='queueFailed' WHERE phase='writing'", [])?;
    tx.execute("INSERT OR IGNORE INTO team_watchdog_outbox(incident_id,team_id,created_at,phase)
       SELECT id,team_id,since,'pending' FROM team_watchdog_incidents WHERE resolved_at IS NULL AND kind NOT IN ('roundLimit','awaitingInstruction')",[])?;
    tx.commit()?;
    Ok(())
}

/// 背景命令仍可輸入；等待子代理、壓縮或輸入交接時不接收自動看守通知。
pub(crate) fn input_block(runtime: &Runtime) -> Option<&'static str> {
    if runtime.reconnect.lock().unwrap().running || runtime.typing.load(Ordering::Relaxed) {
        return Some("handoff");
    }
    if runtime
        .approvals
        .lock()
        .unwrap()
        .iter()
        .any(|approval| approval.open())
    {
        return Some("approval");
    }
    let cli = *runtime.cli.lock().unwrap();
    let detail = runtime.cli_extra.lock().unwrap().detail;
    match cli {
        Some((CliState::Idle, _)) if detail.agents == 0 && detail.workflows == 0 => None,
        Some((CliState::Background, _))
            if detail.shells && detail.agents == 0 && detail.workflows == 0 =>
        {
            None
        }
        Some((CliState::Idle | CliState::Busy | CliState::Background, _)) => Some("busy"),
        Some((CliState::Waiting, _)) => Some("approval"),
        _ => Some("unknown"),
    }
}

pub(super) fn leader_block(
    sessions: &Manager,
    leader: Option<&TeamMemberRecord>,
) -> Option<&'static str> {
    let Some(leader) = leader else {
        return Some("missing");
    };
    if let Some(runtime) = running_runtime(sessions, &leader.session_id) {
        if runtime.queue.lock().unwrap().automatic_blocked_by_failure() {
            return Some("queueFailed");
        }
        return input_block(&runtime);
    }
    if leader.sleeping_at.is_some() && !is_pending_session(&leader.session_id) {
        Some("sleeping")
    } else {
        Some("offline")
    }
}

fn batch_ready(first: u64, last: u64, at: u64) -> bool {
    at.saturating_sub(last) >= SETTLE || at.saturating_sub(first) >= MAX_WAIT
}

fn enqueue(
    sessions: &Manager,
    store: &Store,
    team: &TeamRecord,
    destination: Option<(&TeamMemberRecord, &leadership::Route, &Runtime)>,
    at: u64,
) -> Result<bool> {
    let locks = team_locks(&team.id);
    let Ok(_slow) = locks.slow.try_lock() else {
        return Ok(false);
    };
    let Ok(_write) = locks.write.try_lock() else {
        return Ok(false);
    };
    let batch = {
        let db = store.0.lock().unwrap();
        let mut stmt = db.prepare_cached("SELECT o.incident_id,i.data,o.delivery_no FROM team_watchdog_outbox o
           JOIN team_watchdog_incidents i ON i.id=o.incident_id WHERE o.team_id=?1 AND o.phase='pending' AND i.resolved_at IS NULL
           ORDER BY o.created_at,o.incident_id")?;
        let batch = stmt
            .query_map([&team.id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, u64>(2)?,
                ))
            })?
            .map(|r| {
                let (id, data, delivery) = r?;
                Ok((
                    id,
                    serde_json::from_str::<watchdog::Attention>(&data)?,
                    delivery,
                ))
            })
            .collect::<Result<Vec<_>>>()?;
        batch
    };
    if batch.is_empty() {
        return Ok(false);
    }
    let mut batch = batch;
    batch.sort_by_key(|(id, a, _)| (a.kind.priority(), a.since, id.clone()));
    batch.truncate(BATCH);
    let mut text = format!(
        "{}\n以下任务需要关注。请先核对状态，再决定是否人工重送或转派。\n\n",
        super::headers::WATCHDOG
    );
    for (_, attention, delivery) in &batch {
        let label = if *delivery == 1 {
            "仍需关注："
        } else {
            ""
        };
        text.push_str(&format!("- {label}{}\n", attention.reason));
    }
    // 收這則的統筹：交接中送到交出的一方（`transfer.source`）。先放開資料庫再查它的 CLI。
    let recipient = match destination {
        Some((leader, _, _)) => Some(leader.session_id.clone()),
        None => leadership::handover::frozen(&store.0.lock().unwrap(), &team.id)?
            .map(|transfer| transfer.source),
    };
    let shell = shell_of(sessions, recipient.as_deref().unwrap_or_default());
    text.push_str(&format!(
        "\n查看任务：{} team status",
        command_base(sessions, shell)
    ));
    let entries: Vec<_> = batch.iter().map(|(id,a,delivery)| json!({"incidentId":id,"taskId":a.task_id,"attemptId":a.attempt_id,"kind":"watchdog","detail":a.reason,"escalated":*delivery==1})).collect();
    let notice = TeamNoticeDelivery {
        team_id: team.id.clone(),
        payload: json!({"notice":true,"markdown":true,"text":"团队看守：有任务需要关注","watchdog":true,"entries":entries}),
    };
    let write = |db: &Connection, added: &[Queued], leader: &str, phase: &str| -> Result<()> {
        for (id, _, delivery) in &batch {
            anyhow::ensure!(db.execute("UPDATE team_watchdog_outbox SET phase=?6,queue_id=?2,leader_id=?3,queued_at=?4,block_reason=NULL
                WHERE incident_id=?1 AND phase='pending' AND delivery_no=?5", params![id,added[0].id,leader,at,delivery,phase])? == 1,"团队看守状态已变化");
        }
        Ok(())
    };
    let origin = crate::queue::QueueOrigin::Team {
        kind: crate::queue::TeamKind::Notice,
    };
    let origins = [crate::message_origin::QueuedOrigin::tapcode(
        crate::message_origin::TapCodeKind::Watchdog,
    )];
    if let Some((leader, route, runtime)) = destination {
        let mut queue = runtime.queue.lock().unwrap();
        if !queue.is_empty()
            || !queue.at_rest(at)
            || runtime.sending.load(Ordering::Relaxed) > 0
            || input_block(runtime).is_some()
        {
            return Ok(false);
        }
        queue.push_to_leader_with_origins(
            &[text],
            at,
            origin,
            Some((0, notice)),
            Some(&origins),
            route,
            |db, added| {
                anyhow::ensure!(target(db, &team.id, &leader.session_id)?, "统筹已变更");
                write(db, added, &leader.session_id, "queued")
            },
        )?;
    } else {
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        let Some(transfer) = leadership::handover::frozen(&tx, &team.id)? else {
            return Ok(false);
        };
        leadership::handover::enqueue_with_origins(
            &tx,
            &transfer,
            &[text],
            at,
            origin,
            Some((0, notice)),
            Some(&origins),
            |db, added| write(db, added, &transfer.source, "handover"),
        )?;
        tx.commit()?;
    }
    sessions.changed.notify_waiters();
    Ok(true)
}

fn withdraw_stale(sessions: &Manager, store: &Store, team: &str) -> Result<bool> {
    let targets = {
        let db = store.0.lock().unwrap();
        let mut stmt=db.prepare_cached("SELECT DISTINCT leader_id,queue_id FROM team_watchdog_outbox WHERE team_id=?1 AND phase='queued'")?;
        let rows = stmt.query_map([team], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let mut changed = false;
    for (leader, id) in targets {
        let Some(runtime) = running_runtime(sessions, &leader) else {
            continue;
        };
        changed |= runtime.queue.lock().unwrap().withdraw_watchdog(&id, |db| {
            let (count, live) = counts(db, &id)?;
            if count == live && count > 0 && target(db, team, &leader)? {
                return Ok(false);
            }
            release(db, &id)?;
            Ok(true)
        })?;
    }
    if changed {
        sessions.changed.notify_waiters();
    }
    Ok(changed)
}

/// 佇列項被刪、會話退出或換 ID 之後，只有仍確定未開始寫入者可以重新合批。
fn reconcile_queues(store: &Store, team: &str) -> Result<bool> {
    let db = store.0.lock().unwrap();
    Ok(db.execute("UPDATE team_watchdog_outbox AS o SET phase='pending',queue_id=NULL,leader_id=NULL,queued_at=NULL
        WHERE team_id=?1 AND phase='queued' AND NOT EXISTS(SELECT 1 FROM session_queues q,json_each(q.data) item
          WHERE q.id=o.leader_id AND json_extract(item.value,'$.id')=o.queue_id)", [team])? > 0)
}

pub(super) fn tick(state: &Arc<AppState>, team: &TeamRecord, at: u64) -> Result<bool> {
    let store = &state.store;
    let sessions = &state.sessions;
    let mut changed = withdraw_stale(sessions, store, &team.id)?;
    changed |= reconcile_queues(store, &team.id)?;
    changed |= expire_unconfirmed(store, &team.id, at)?;
    if !team.notify_leader || team.status == "archived" {
        return Ok(changed);
    }
    changed |= paused(state, team, at)?;
    changed |= schedule_escalations(store, &team.id, at)?;
    if summary(&store.0.lock().unwrap(), &team.id)?.0 == 0 {
        return Ok(changed);
    }
    let members = load_members(store, &team.id)?;
    let duty = leadership::load(store, &team.id)?;
    let route = duty.route(&team.id);
    let leader = members.iter().find(|m| duty.is_effective(&m.session_id));
    let reason = if duty.is_frozen() {
        Some("handoff")
    } else {
        leader_block(sessions, leader)
    };
    let bounds: (Option<u64>, Option<u64>) = store.0.lock().unwrap().query_row(
        "SELECT MIN(o.created_at),MAX(o.created_at)
        FROM team_watchdog_outbox o JOIN team_watchdog_incidents i ON i.id=o.incident_id
        WHERE o.team_id=?1 AND o.phase='pending' AND i.resolved_at IS NULL",
        [&team.id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if let (Some(first), Some(last)) = bounds {
        if batch_ready(first, last, at) {
            match (reason, leader) {
                (None, Some(leader)) => {
                    if let Some(runtime) = running_runtime(sessions, &leader.session_id) {
                        let eligible = {
                            let queue = runtime.queue.lock().unwrap();
                            queue.is_empty()
                                && queue.at_rest(at)
                                && runtime.sending.load(Ordering::Relaxed) == 0
                        };
                        if eligible {
                            let Some(route) = &route else {
                                return Ok(changed);
                            };
                            match enqueue(
                                sessions,
                                store,
                                team,
                                Some((leader, route, &runtime)),
                                at,
                            ) {
                                Ok(true) => changed = true,
                                // 鎖競爭、已有輸入在途或 CLI 狀態改變都是本輪未取得送達資格。
                                Ok(false) => clear_eligible(store, &team.id)?,
                                Err(error) => {
                                    changed |= delayed(state, team, at)?;
                                    crate::log_warn!("团队看守通知未能入列：{error:#}");
                                }
                            }
                        } else {
                            clear_eligible(store, &team.id)?;
                        }
                    }
                }
                (Some("handoff"), None) => match enqueue(sessions, store, team, None, at) {
                    Ok(enqueued) => changed |= enqueued,
                    Err(error) => crate::log_warn!("团队看守通知未能暂存：{error:#}"),
                },
                (Some("sleeping"), Some(leader)) => {
                    let Some(route) = route.clone() else {
                        return Ok(changed);
                    };
                    if !wake_once(state, team, leader, route)? {
                        changed |= delayed(state, team, at)?;
                    }
                }
                (Some(reason @ ("missing" | "offline" | "queueFailed")), _) => {
                    changed |= fallback(state, team, reason, at)?;
                }
                _ => {
                    clear_eligible(store, &team.id)?;
                }
            }
        }
    }
    // 已開始寫入但不能證實結果時，仍保留待處理卡，不送同一則第二次。
    if reason == Some("queueFailed") || matches!(reason, Some("missing" | "offline")) {
        changed |= fallback(state, team, reason.unwrap(), at)?;
    }
    Ok(changed)
}

/// 超過原生拾取觀察窗，只保留確定的「已寫入」，不再算待送或待確認。
fn expire_unconfirmed(store: &Store, team: &str, at: u64) -> Result<bool> {
    Ok(store.0.lock().unwrap().execute(
        "UPDATE team_watchdog_outbox SET phase='unconfirmed'
        WHERE team_id=?1 AND phase='written' AND started_at < ?2",
        params![team, at.saturating_sub(OBSERVE)],
    )? > 0)
}

fn schedule_escalations(store: &Store, team: &str, at: u64) -> Result<bool> {
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    let created = tx.execute(
        "INSERT OR IGNORE INTO team_watchdog_outbox(incident_id,team_id,created_at,phase,delivery_no)
            SELECT o.incident_id,o.team_id,?2,'pending',1 FROM team_watchdog_outbox o
            JOIN team_watchdog_incidents i ON i.id=o.incident_id JOIN team_tasks t ON t.id=i.task_id AND t.team_id=i.team_id
            WHERE o.team_id=?1 AND o.delivery_no=0 AND i.resolved_at IS NULL
            AND t.status NOT IN ('done','cancelled') AND t.assignee_session_id=json_extract(i.data,'$.sessionId')
            AND i.attempt_id=(SELECT id FROM team_task_attempts WHERE team_id=t.team_id AND task_id=t.id ORDER BY rowid DESC LIMIT 1)
            AND o.phase IN ('acknowledged','written','unconfirmed') AND o.written_at+?3<=?2
            AND NOT EXISTS(SELECT 1 FROM team_watchdog_outbox second WHERE second.incident_id=i.id AND second.delivery_no=1)
            ", params![team,at,ESCALATION_MS])?;
    tx.commit()?;
    Ok(created > 0)
}

fn clear_eligible(store: &Store, team: &str) -> Result<()> {
    store.0.lock().unwrap().execute("UPDATE team_watchdog_outbox SET eligible_at=NULL WHERE team_id=?1 AND phase='pending' AND eligible_at IS NOT NULL",[team])?;
    Ok(())
}

fn paused(state: &AppState, team: &TeamRecord, at: u64) -> Result<bool> {
    let sent=state.store.0.lock().unwrap().execute("UPDATE team_watchdog_outbox AS o SET user_notified_at=?2
        WHERE team_id=?1 AND phase='paused' AND user_notified_at IS NULL AND EXISTS(SELECT 1 FROM team_watchdog_incidents i
         JOIN team_tasks t ON t.id=i.task_id AND t.team_id=i.team_id JOIN teams ON teams.id=t.team_id
         WHERE i.id=o.incident_id AND i.resolved_at IS NULL AND t.status='blocked' AND teams.notify_leader=1 AND teams.status!='archived')",params![team.id,at])?>0;
    if sent && !state.push.quiet(at) {
        state
            .push
            .dispatch(crate::push::Message::watchdog(&team.id, at, true));
    }
    Ok(sent)
}

fn claim_wake(
    db: &Connection,
    team: &str,
    leader: &str,
    sleeping_at: u64,
    epoch: u64,
) -> Result<bool> {
    Ok(db.execute("INSERT INTO team_watchdog_wake(team_id,leader_id,sleeping_at,leadership_epoch) VALUES(?1,?2,?3,?4)
        ON CONFLICT(team_id) DO UPDATE SET leader_id=excluded.leader_id,sleeping_at=excluded.sleeping_at,leadership_epoch=excluded.leadership_epoch
        WHERE leader_id!=excluded.leader_id OR sleeping_at!=excluded.sleeping_at OR leadership_epoch!=excluded.leadership_epoch", params![team,leader,sleeping_at,epoch])? > 0)
}

// 有看守通知等待休眠中的統籌時，共用一次持久喚醒，不讓普通進展再開第二次。
pub(super) fn owns_wake(store: &Store, team: &str) -> bool {
    store.0.lock().unwrap().query_row("SELECT EXISTS(SELECT 1 FROM team_watchdog_outbox o JOIN team_watchdog_incidents i ON i.id=o.incident_id
        WHERE o.team_id=?1 AND o.phase='pending' AND i.resolved_at IS NULL)",[team],|r|r.get(0)).unwrap_or(false)
}

fn wake_once(
    state: &Arc<AppState>,
    team: &TeamRecord,
    leader: &TeamMemberRecord,
    route: leadership::Route,
) -> Result<bool> {
    let Some(sleeping_at) = leader.sleeping_at else {
        return Ok(false);
    };
    let fresh = {
        let db = state.store.0.lock().unwrap();
        if !route.accepts_delivery(&db, &leader.session_id)?
            || !target(&db, &team.id, &leader.session_id)?
        {
            return Ok(false);
        }
        claim_wake(&db, &team.id, &leader.session_id, sleeping_at, route.epoch)?
    };
    if fresh {
        let state = Arc::clone(state);
        let id = team.id.clone();
        let session = leader.session_id.clone();
        std::thread::spawn(move || {
            let locks = team_locks(&id);
            let _slow = hold(&locks.slow);
            let result = (|| -> Result<()> {
                let Some(team) = load_team(&state.store, &id)?
                    .filter(|t| t.notify_leader && t.status != "archived")
                else {
                    return Ok(());
                };
                if !route.accepts_delivery(&state.store.0.lock().unwrap(), &session)? {
                    return Ok(());
                }
                let Some(mut leader) = load_members(&state.store, &id)?
                    .into_iter()
                    .find(|m| m.session_id == session && m.sleeping_at == Some(sleeping_at))
                else {
                    return Ok(());
                };
                ensure_member_running(&state.sessions, &state.store, &team, &mut leader)?;
                Ok(())
            })();
            if let Err(error) = result {
                crate::log_warn!("团队看守未能唤醒统筹：{error:#}");
            }
            bump_revision();
        });
    }
    Ok(fresh)
}

fn delayed(state: &AppState, team: &TeamRecord, at: u64) -> Result<bool> {
    let eligible: bool = state.store.0.lock().unwrap().query_row("SELECT EXISTS(SELECT 1 FROM team_watchdog_outbox o JOIN team_watchdog_incidents i ON i.id=o.incident_id
        WHERE o.team_id=?1 AND o.phase='pending' AND i.resolved_at IS NULL AND o.eligible_at<=?2)", params![team.id,at.saturating_sub(RETRY_GRACE)],|r|r.get(0))?;
    if eligible {
        return fallback(state, team, "unknown", at);
    }
    state.store.0.lock().unwrap().execute("UPDATE team_watchdog_outbox SET eligible_at=?2 WHERE team_id=?1 AND phase='pending' AND eligible_at IS NULL",params![team.id,at])?;
    Ok(false)
}

fn fallback(state: &AppState, team: &TeamRecord, reason: &str, at: u64) -> Result<bool> {
    let incidents = {
        let mut db = state.store.0.lock().unwrap();
        let tx = db.transaction()?;
        let enabled: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM teams WHERE id=?1 AND notify_leader=1 AND status!='archived')", [&team.id],|r|r.get(0))?;
        if !enabled {
            return Ok(false);
        }
        let candidates = {
            let mut stmt = tx.prepare_cached("SELECT i.data FROM team_watchdog_incidents i JOIN team_watchdog_outbox o ON i.id=o.incident_id
                JOIN team_tasks t ON t.team_id=i.team_id AND t.id=i.task_id WHERE o.team_id=?1 AND i.resolved_at IS NULL
                AND o.phase IN ('pending','queued','failed','uncertain')
                AND NOT EXISTS(SELECT 1 FROM team_watchdog_outbox notified WHERE notified.incident_id=i.id AND notified.user_notified_at IS NOT NULL) AND t.status NOT IN ('done','cancelled','blocked')
                AND i.kind!='awaitingApproval'")?;
            let rows = stmt.query_map([&team.id], |r| r.get::<_, String>(0))?;
            rows.map(|r| Ok(serde_json::from_str::<watchdog::Attention>(&r?)?))
                .collect::<Result<Vec<_>>>()?
        };
        for a in &candidates {
            tx.execute("UPDATE team_watchdog_outbox SET block_reason=?2,user_notified_at=?3 WHERE incident_id=?1",params![a.id,reason,at])?;
            watchdog::publish_delivery(&tx, &team.id, a, "unavailable", Some("leaderUnavailable"))?;
        }
        tx.commit()?;
        candidates
    };
    if !state.push.quiet(at) && !incidents.is_empty() {
        state
            .push
            .dispatch(crate::push::Message::watchdog(&team.id, at, false));
    }
    Ok(!incidents.is_empty())
}

/// 統籌接手和成員派工共用原生紀錄、寫入前游標與正文比對。只有相符的 User 事件才確認。
pub(super) fn observe(
    store: &Store,
    session: &str,
    conversation: &str,
    path: &Path,
    at: u64,
    parser: impl Fn() -> Box<dyn crate::transcript::LineParser>,
) -> Result<bool> {
    let rows = {
        let db = store.0.lock().unwrap();
        let mut stmt=db.prepare_cached("SELECT DISTINCT queue_id,digest,checkpoint,anchored,started_at FROM team_watchdog_outbox
           WHERE leader_id=?1 AND (conversation_id IS NULL OR conversation_id=?2) AND started_at>=?3 AND phase IN ('written','uncertain')")?;
        let rows = stmt.query_map(
            params![session, conversation, at.saturating_sub(OBSERVE)],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get::<_, bool>(3)?,
                    r.get::<_, u64>(4)?,
                ))
            },
        )?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let mut changed = false;
    for (queue, digest, old, anchored, started) in rows {
        let Some((mut cursor, reset, events)) = replies::pickup_page(
            path,
            old.as_deref().map(serde_json::from_str).transpose()?,
            &parser,
        )?
        else {
            continue;
        };
        let evidence = attempts::cursor_evidence(
            &mut cursor,
            reset,
            &events,
            &digest,
            started,
            anchored,
            false,
        );
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        let key = evidence.as_ref().map(|e| e.key.as_str());
        let duplicate = if let Some(evidence) = &evidence {
            let upper = if evidence.at % 1000 == 0 {
                evidence.at.saturating_add(999)
            } else {
                evidence.at
            };
            tx.query_row("SELECT EXISTS(SELECT 1 FROM team_watchdog_outbox WHERE leader_id=?1 AND (conversation_id IS NULL OR conversation_id=?2)
               AND queue_id!=?4 AND (event_key=?3 OR (digest=?5 AND started_at<=?6 AND phase IN ('writing','written','uncertain'))))",
                params![session,conversation,key,queue,digest,upper], |r|r.get::<_,bool>(0))?
        } else {
            false
        };
        let confirmed = key.is_some() && !duplicate;
        let saved=tx.execute("UPDATE team_watchdog_outbox SET checkpoint=?2,conversation_id=?3,
            phase=CASE WHEN ?4 THEN 'acknowledged' ELSE phase END, acknowledged_at=CASE WHEN ?4 THEN ?5 ELSE acknowledged_at END,
            event_key=CASE WHEN ?4 THEN ?7 ELSE event_key END,block_reason=CASE WHEN ?4 THEN NULL ELSE block_reason END
            WHERE queue_id=?1 AND checkpoint IS ?6 AND phase IN ('written','uncertain')",params![queue,serde_json::to_string(&cursor)?,conversation,confirmed,at,old,key])?;
        changed |= confirmed && saved > 0;
        tx.commit()?;
    }
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn watchdog_batch_has_quiet_and_hard_deadlines() {
        assert!(!batch_ready(100, 20_000, 24_999));
        assert!(batch_ready(100, 20_000, 25_000));
        assert!(!batch_ready(100, 30_000, 30_099));
        assert!(batch_ready(100, 30_000, 30_100));
    }

    #[test]
    fn watchdog_keeps_a_missing_leader_incident_and_notifies_once() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let mut team = super::super::tests::team("missing-watchdog-leader");
        insert_team(&state.store, &team).unwrap();
        let task = super::super::tests::task(&team.id, "task", "worker", "running");
        insert_task(&state.store, &task).unwrap();
        {
            let db = state.store.0.lock().unwrap();
            db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES('incident',?1,'task','attempt','notStarted',1,?2)",params![team.id,json!({"id":"incident","taskId":"task","attemptId":"attempt","sessionId":"worker","kind":"notStarted","since":1,"lastProgressAt":null,"evidenceLevel":"unknown","deliveryState":"none","reason":"尚未确认成员已接手","actions":[],"approvalId":null,"replyKey":null}).to_string()]).unwrap();
            open(&db, &team.id, "incident", 1).unwrap();
        }
        assert_eq!(leader_block(&state.sessions, None), Some("missing"));
        assert!(tick(&state, &team, 10_000).unwrap());
        assert!(!tick(&state, &team, 10_001).unwrap());
        assert_eq!(
            summary(&state.store.0.lock().unwrap(), &team.id).unwrap(),
            (1, Some(1))
        );
        let events = load_events(&state.store, &team.id, 0).unwrap();
        assert_eq!(
            events
                .iter()
                .filter(|event| event.payload["userNoticeReason"] == "leaderUnavailable")
                .count(),
            1
        );
        team.notify_leader = false;
        state
            .store
            .0
            .lock()
            .unwrap()
            .execute("UPDATE teams SET notify_leader=0 WHERE id=?1", [&team.id])
            .unwrap();
        assert!(!tick(&state, &team, 10_002).unwrap());
    }

    #[test]
    fn watchdog_only_reserves_one_wake_per_sleep_even_after_restart() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::open(tmp.path()).unwrap();
        assert!(claim_wake(&store.0.lock().unwrap(), "team", "leader", 100, 0).unwrap());
        assert!(!claim_wake(&store.0.lock().unwrap(), "team", "leader", 100, 0).unwrap());
        drop(store);
        let store = Store::open(tmp.path()).unwrap();
        let db = store.0.lock().unwrap();
        assert!(!claim_wake(&db, "team", "leader", 100, 0).unwrap());
        assert!(claim_wake(&db, "team", "leader", 200, 0).unwrap());
        assert!(claim_wake(&db, "team", "new-leader", 200, 0).unwrap());
        assert!(claim_wake(&db, "team", "new-leader", 200, 1).unwrap());
        assert!(!claim_wake(&db, "team", "new-leader", 200, 1).unwrap());
    }

    fn incident(store: &Store, team: &str, id: &str, at: u64) -> String {
        let task = super::super::tests::task(team, id, "worker", "running");
        insert_task(store, &task).unwrap();
        let db = store.0.lock().unwrap();
        db.execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state) VALUES(?1,?2,?1,'worker',?1,'assign','',?3,'written')",params![id,team,at]).unwrap();
        let incident = format!("{id}:notStarted");
        db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES(?1,?2,?3,?3,'notStarted',?4,?5)",params![incident,team,id,at,json!({"id":incident,"taskId":id,"attemptId":id,"sessionId":"worker","kind":"notStarted","since":at,"lastProgressAt":null,"evidenceLevel":"unknown","deliveryState":"none","reason":"尚未确认成员已接手","actions":[],"approvalId":null,"replyKey":null}).to_string()]).unwrap();
        open(&db, team, &incident, at).unwrap();
        incident
    }

    #[test]
    fn watchdog_expires_pickup_and_escalates_at_most_once_after_twenty_minutes() {
        let store = super::super::tests::temp_store();
        let team = super::super::tests::team("wheel");
        insert_team(&store, &team).unwrap();
        let first = incident(&store, &team.id, "active", 1_000);
        let uncertain = incident(&store, &team.id, "possibly-written", 1_000);
        {
            let db = store.0.lock().unwrap();
            db.execute("UPDATE team_watchdog_outbox SET phase='written',queue_id='original',started_at=1000,written_at=1001 WHERE incident_id=?1",[&first]).unwrap();
            db.execute("UPDATE team_watchdog_outbox SET phase='uncertain',queue_id='original-unknown',started_at=1000 WHERE incident_id=?1",[&uncertain]).unwrap();
        }
        assert!(!expire_unconfirmed(&store, &team.id, 1_000 + OBSERVE).unwrap());
        assert!(expire_unconfirmed(&store, &team.id, 1_001 + OBSERVE).unwrap());
        assert_eq!(summary(&store.0.lock().unwrap(), &team.id).unwrap().0, 1); // 只剩可能寫入的項目需人工檢查。
        assert!(!schedule_escalations(&store, &team.id, 1_000 + ESCALATION_MS).unwrap());
        assert!(schedule_escalations(&store, &team.id, 1_001 + ESCALATION_MS).unwrap());
        assert!(!schedule_escalations(&store, &team.id, 1_001 + 2 * ESCALATION_MS).unwrap());
        let db = store.0.lock().unwrap();
        assert_eq!(phase(&db, &first).unwrap().as_deref(), Some("pending"));
        assert_eq!(
            phase(&db, &uncertain).unwrap().as_deref(),
            Some("uncertain")
        );
        let original:(String,String)=db.query_row("SELECT phase,queue_id FROM team_watchdog_outbox WHERE incident_id=?1 AND delivery_no=0",[&first],|r|Ok((r.get(0)?,r.get(1)?))).unwrap();
        assert_eq!(original, ("unconfirmed".into(), "original".into()));
        assert_eq!(summary(&db, &team.id).unwrap().0, 2);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watchdog_wakes_a_sleeping_leader_once_delivers_twenty_batches_and_keeps_the_next_after_a_crash(
    ) {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        struct Stop<'a>(&'a Manager);
        impl Drop for Stop<'_> {
            fn drop(&mut self) {
                self.0.shutdown();
            }
        }
        let _stop = Stop(&state.sessions);
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let mut team = super::super::tests::team(&Uuid::new_v4().to_string());
        team.project_id = state
            .store
            .add_project("测试", project.to_str().unwrap())
            .unwrap()
            .id;
        insert_team(&state.store, &team).unwrap();
        let mut leader = super::super::tests::sample_member(
            &team.id,
            "pending:watchdog-twenty",
            "统筹",
            "leader",
            false,
            0,
        );
        leader.agent = "shell".into();
        insert_member(&state.store, &leader).unwrap();
        let (old, _) =
            ensure_member_running(&state.sessions, &state.store, &team, &mut leader).unwrap();
        running_runtime(&state.sessions, &old)
            .unwrap()
            .wait_shell_ready();
        state.sessions.terminate(&old).unwrap();
        assert!(wait_ended(&state.sessions, &old, now() + 30_000));
        set_member_sleeping(&state.store, &team.id, &old, Some(now())).unwrap();
        let locks = team_locks(&team.id);
        let at = now();
        let first = incident(&state.store, &team.id, "task-1", at);
        {
            // 讓兩次 tick 都看到同一次休眠，避免第二次 tick 先於測試本身開始送出第一批。
            let _waiting = hold(&locks.slow);
            assert!(!tick(&state, &team, at + SETTLE).unwrap());
            assert!(!tick(&state, &team, at + SETTLE).unwrap());
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(30);
        let leader = loop {
            // 成員改指在喚醒執行緒放鎖之前。等到既已改指、又能取得同一把鎖，
            // 才能確定下一次 enqueue 不會撞上尚未完成的喚醒。
            match locks.slow.try_lock() {
                Ok(_completed) => {
                    let leader = load_members(&state.store, &team.id).unwrap().remove(0);
                    if leader.sleeping_at.is_none() && leader.session_id != old {
                        break leader;
                    }
                }
                Err(std::sync::TryLockError::WouldBlock) => (),
                Err(std::sync::TryLockError::Poisoned(_)) => panic!("slow 锁已损坏"),
            }
            assert!(
                std::time::Instant::now() < deadline,
                "休眠统筹未恢复或唤醒线程未释放锁：{:?}",
                load_members(&state.store, &team.id).unwrap()
            );
            std::thread::sleep(Duration::from_millis(20));
        };
        let runtime = running_runtime(&state.sessions, &leader.session_id).unwrap();
        runtime.wait_shell_ready();
        *runtime.cli.lock().unwrap() = Some((CliState::Idle, at));
        let lock = team_locks(&team.id);
        for guard in [&lock.slow, &lock.write] {
            let held = hold(guard);
            assert!(!tick(&state, &team, at + SETTLE + 1).unwrap());
            assert!(!tick(&state, &team, at + SETTLE + RETRY_GRACE + 1).unwrap());
            drop(held);
        }
        assert!(!load_events(&state.store, &team.id, 0)
            .unwrap()
            .iter()
            .any(|e| e.payload["userNoticeReason"] == "leaderUnavailable"));
        for n in 1..=20 {
            let time = at + n * SETTLE;
            let id = if n == 1 {
                first.clone()
            } else {
                incident(&state.store, &team.id, &format!("task-{n}"), time - SETTLE)
            };
            if n <= 2 {
                let db = state.store.0.lock().unwrap();
                let task = format!("task-{n}");
                db.execute("INSERT INTO team_watchdog_work(attempt_id,team_id,conclusion_key,concluded_at,report_kind) VALUES(?1,?2,'native-end',?3,?4)",params![task,team.id,time,(n==1).then_some("progress")]).unwrap();
                if n == 2 {
                    db.execute("INSERT INTO team_watchdog_reminders(team_id,attempt_id,queue_id) VALUES(?1,?2,'reminder')",params![team.id,task]).unwrap();
                }
            }
            assert!(tick(&state, &team, time).unwrap());
            let item = runtime.queue.lock().unwrap().items()[0].clone();
            assert_eq!(
                item.team_notice.as_ref().unwrap().payload["entries"][0]["incidentId"],
                id
            );
            assert!(begin(
                &state.sessions,
                &state.store,
                &runtime,
                &leader.session_id,
                &item
            )
            .unwrap());
            notice_delivered(
                &state.store,
                &leader.session_id,
                &item.id,
                time,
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
        let events = load_events(&state.store, &team.id, 0).unwrap();
        assert_eq!(
            events
                .iter()
                .filter(|e| e.payload["watchdog"] == true)
                .count(),
            20
        );
        assert_eq!(
            events
                .iter()
                .filter(|e| e.payload["text"]
                    .as_str()
                    .is_some_and(|s| s.contains("休眠会话")))
                .count(),
            1
        );
        // 只終止這個測試剛建立的統籌終端，模擬非正常退出。
        assert_eq!(
            unsafe { libc::kill(runtime.pid.unwrap() as libc::pid_t, libc::SIGKILL) },
            0
        );
        assert!(wait_ended(
            &state.sessions,
            &leader.session_id,
            now() + 30_000
        ));
        let id = incident(&state.store, &team.id, "task-21", at + 21 * SETTLE);
        let at = at + 22 * SETTLE;
        assert!(tick(&state, &team, at).unwrap());
        assert!(!tick(&state, &team, at + 1).unwrap());
        assert_eq!(
            phase(&state.store.0.lock().unwrap(), &id)
                .unwrap()
                .as_deref(),
            Some("pending")
        );
        assert_eq!(
            leader_block(&state.sessions, Some(&leader)),
            Some("offline")
        );
        assert_eq!(
            load_members(&state.store, &team.id).unwrap()[0].session_id,
            leader.session_id
        );
        assert_eq!(
            load_events(&state.store, &team.id, 0)
                .unwrap()
                .iter()
                .filter(|e| e.payload["userNoticeReason"] == "leaderUnavailable")
                .count(),
            1
        );
    }

    #[test]
    fn watchdog_recovery_only_resumes_a_queue_reservation_without_a_write_intent() {
        let store = super::super::tests::temp_store();
        {
            let db = store.0.lock().unwrap();
            for (id, state) in [
                ("reserved", "queued"),
                ("possibly-written", "writing"),
                ("receipt", "written"),
                ("pickup", "acknowledged"),
            ] {
                db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES(?1,'t',?1,?1,'notStarted',1,'{}')", [id]).unwrap();
                db.execute("INSERT INTO team_watchdog_outbox(incident_id,team_id,created_at,phase,queue_id) VALUES(?1,'t',1,?2,?1)",params![id,state]).unwrap();
            }
        }
        assert_eq!(
            recovered_item(&store, "reserved").unwrap(),
            Some(Delivery::Pending)
        );
        assert_eq!(
            recovered_item(&store, "possibly-written").unwrap(),
            Some(Delivery::Failed)
        );
        assert_eq!(recovered_item(&store, "receipt").unwrap(), None);
        assert_eq!(recovered_item(&store, "pickup").unwrap(), None);
        recover(&store).unwrap();
        let db = store.0.lock().unwrap();
        assert_eq!(
            phase(&db, "possibly-written").unwrap().as_deref(),
            Some("uncertain")
        );
        assert_eq!(phase(&db, "reserved").unwrap().as_deref(), Some("queued"));
        assert_eq!(summary(&db, "t").unwrap(), (3, Some(1)));
    }
}

pub(super) fn has_open_write(db: &Connection, session: &str) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM team_watchdog_outbox WHERE leader_id=?1 AND phase='writing')",
        [session],
        |r| r.get(0),
    )?)
}

pub(super) fn hold_for_handover(
    db: &Connection,
    team: &str,
    source: &str,
    queue: &str,
) -> Result<()> {
    db.execute("UPDATE team_watchdog_outbox SET phase='handover' WHERE team_id=?1 AND leader_id=?2 AND queue_id=?3 AND phase='queued'",params![team,source,queue])?;
    Ok(())
}

pub(super) fn release_handover(
    db: &Connection,
    team: &str,
    dest: &str,
    queue: &str,
    at: u64,
) -> Result<()> {
    db.execute("UPDATE team_watchdog_outbox SET phase='queued',leader_id=?2,queued_at=?4,block_reason=NULL WHERE team_id=?1 AND queue_id=?3 AND phase='handover'",params![team,dest,queue,at])?;
    Ok(())
}
