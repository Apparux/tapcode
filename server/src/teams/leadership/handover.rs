//! 交接的輸入屏障與可重放的佇列交易。此層不啟動 CLI，也不接受交接包。

use super::*;
use crate::queue::{CliState, Delivery, Queue, QueueOrigin, Queued, TeamNoticeDelivery};
use crate::sessions::{LeaderInputAuth, Manager, Runtime};

pub use crate::teams::handoff::HandoffDirection as Direction;
impl Direction {
    pub(in crate::teams) fn phase(self) -> &'static str {
        match self {
            Self::Outbound => "handingOver",
            Self::Inbound => "returning",
        }
    }
}

pub struct Request<'a> {
    pub team_id: &'a str,
    pub request_id: &'a str,
    /// ⑥ 對正規化後的完整請求計算，不用臨時統籌程序資訊代替。
    pub fingerprint: &'a str,
    pub epoch: u64,
    pub direction: Direction,
    pub term_id: Option<&'a str>,
    pub revision: Option<u64>,
    pub until: Option<u64>,
}

pub enum Control<'a> {
    Device(LeaderInputAuth<'a>),
    ScheduledReturn,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Transfer {
    pub id: String,
    pub team_id: String,
    pub term_id: String,
    pub direction: Direction,
    pub source: String,
    pub epoch: u64,
    pub revision: u64,
    pub handoff_revision: u64,
    pub checkpoint_seq: u64,
    pub state: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Blocker {
    pub(crate) code: &'static str,
    pub(crate) session_id: String,
    pub(crate) text: &'static str,
}

#[derive(Debug)]
pub struct Rejected {
    pub code: &'static str,
    pub status: u16,
    pub error: &'static str,
    pub blockers: Vec<Blocker>,
}
impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.error)
    }
}
impl std::error::Error for Rejected {}

fn rejected(code: &'static str, status: u16, error: &'static str) -> anyhow::Error {
    Rejected {
        code,
        status,
        error,
        blockers: vec![],
    }
    .into()
}
pub(in crate::teams) fn busy(
    direction: Direction,
    session: &str,
    codes: &[&'static str],
) -> anyhow::Error {
    Rejected {
        code: "leader_busy",
        status: 409,
        error: if direction == Direction::Outbound {
            "统筹正在工作，请在本轮结束后重试"
        } else {
            "临时统筹正在工作，请在本轮结束后重试"
        },
        blockers: codes
            .iter()
            .map(|&code| Blocker {
                code,
                session_id: session.into(),
                text: match code {
                    "activeTurn" => "当前轮次尚未结束",
                    "backgroundCommand" => "仍有后台命令在运行",
                    "approval" => "等待批准或回答",
                    "typing" => "存在未发送的输入",
                    "sending" => "消息正在发送",
                    "partial" => "消息尚未完整送达",
                    "groupStarted" => "分段消息尚未发送完毕",
                    "draftWriting" => "正在撰写交接说明",
                    _ => "尚未确认会话空闲",
                },
            })
            .collect(),
    }
    .into()
}

fn stale() -> anyhow::Error {
    rejected("stale_revision", 409, "交接内容已变化，请刷新后重试")
}
fn missing() -> anyhow::Error {
    rejected("leave_not_found", 404, "未找到统筹休假记录")
}
fn fields(row: &rusqlite::Row<'_>) -> rusqlite::Result<(Transfer, String)> {
    let direction: String = row.get(3)?;
    let parsed = Direction::parse(&direction).ok_or(rusqlite::Error::InvalidQuery)?;
    Ok((
        Transfer {
            id: row.get(0)?,
            team_id: row.get(1)?,
            term_id: row.get(2)?,
            direction: parsed,
            source: row.get(4)?,
            epoch: row.get(5)?,
            revision: row.get(6)?,
            checkpoint_seq: row.get(7)?,
            state: row.get(8)?,
            handoff_revision: row.get(10)?,
        },
        row.get(9)?,
    ))
}
const COLUMNS: &str = "id,team_id,term_id,direction,source_session_id,epoch,revision,checkpoint_seq,state,fingerprint,handoff_revision";

pub(in crate::teams) fn by_id(db: &Connection, id: &str) -> Result<Option<Transfer>> {
    Ok(db
        .query_row(
            &format!("SELECT {COLUMNS} FROM team_leader_transfers WHERE id=?1"),
            [id],
            fields,
        )
        .optional()?
        .map(|(transfer, _)| transfer))
}
pub(crate) fn frozen(db: &Connection, team: &str) -> Result<Option<Transfer>> {
    Ok(db
        .query_row(
            &format!(
                "SELECT {COLUMNS} FROM team_leader_transfers WHERE team_id=?1 AND state='frozen'"
            ),
            [team],
            fields,
        )
        .optional()?
        .map(|(transfer, _)| transfer))
}
pub(crate) fn session_frozen(db: &Connection, session: &str) -> Result<bool> {
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_transfers WHERE source_session_id=?1 AND state='frozen')",[session], |r| r.get(0))?)
}

/// 開機在接回 holder 之後交給⑥核對交接包。已提交的操作絕不列入可回滾清單。
pub fn recover(store: &Store) -> Result<Vec<Transfer>> {
    let db = store.0.lock().unwrap();
    let mut stmt = db.prepare(&format!("SELECT {COLUMNS} FROM team_leader_transfers WHERE state IN ('frozen','rollbackPending') ORDER BY rowid"))?;
    let rows = stmt.query_map([], fields)?;
    Ok(rows
        .map(|row| row.map(|(transfer, _)| transfer))
        .collect::<rusqlite::Result<_>>()?)
}

fn check_source(db: &Connection, req: &Request<'_>) -> Result<(View, String)> {
    let status: Option<String> = db
        .query_row("SELECT status FROM teams WHERE id=?1", [req.team_id], |r| {
            r.get(0)
        })
        .optional()?;
    if status.as_deref() == Some("archived") {
        return Err(rejected("archived", 409, "团队已归档"));
    }
    if status.is_none() {
        return Err(missing());
    }
    let view = effective_leader(db, req.team_id)?;
    if view.is_frozen() {
        return Err(rejected("leave_in_progress", 409, "已有交接正在进行"));
    }
    if view.leadership_epoch != req.epoch {
        return Err(stale());
    }
    match req.direction {
        Direction::Outbound if view.leader_vacation.is_some() => {
            return Err(rejected("nested_leave", 409, "临时统筹不能休假"))
        }
        Direction::Inbound => {
            let term = view
                .leader_vacation
                .as_ref()
                .filter(|term| term.phase == "active" && Some(term.id.as_str()) == req.term_id)
                .ok_or_else(missing)?;
            if Some(term.revision) != req.revision {
                return Err(stale());
            }
        }
        _ => (),
    }
    let source = view
        .effective_leader_session_id
        .clone()
        .ok_or_else(|| rejected("not_effective_leader", 403, "当前会话没有此项交接权限"))?;
    Ok((view, source))
}

pub(in crate::teams) fn add(codes: &mut Vec<&'static str>, code: &'static str) {
    if !codes.contains(&code) {
        codes.push(code);
    }
}

pub(in crate::teams) fn runtime_blockers(
    sessions: &Manager,
    runtime: &Runtime,
    at: u64,
) -> Vec<&'static str> {
    let (cli, detail) = sessions.cli_view(runtime);
    runtime_blockers_for(runtime, at, cli, detail)
}
fn runtime_blockers_for(
    runtime: &Runtime,
    at: u64,
    cli: CliState,
    detail: crate::harness::CliDetail,
) -> Vec<&'static str> {
    let mut codes = vec![];
    if matches!(cli, CliState::Busy)
        || detail.agents > 0
        || detail.workflows > 0
        || (cli == CliState::Background && !detail.shells)
    {
        add(&mut codes, "activeTurn");
    }
    if detail.shells || !runtime.step.lock().unwrap().tasks.is_empty() {
        add(&mut codes, "backgroundCommand");
    }
    if cli == CliState::Waiting
        || runtime
            .approvals
            .lock()
            .unwrap()
            .iter()
            .any(|item| item.open())
    {
        add(&mut codes, "approval");
    }
    if runtime.typing.load(Ordering::Relaxed) {
        add(&mut codes, "typing");
    }
    if runtime.sending.load(Ordering::Relaxed) != 0 {
        add(&mut codes, "sending");
    }
    if cli == CliState::Unknown
        || runtime.ending.load(Ordering::Relaxed)
        || runtime.reconnect.lock().unwrap().running
        || at.saturating_sub(runtime.input_at.load(Ordering::Relaxed)) < 3_000
    {
        add(&mut codes, "unknown");
    }
    codes
}
pub(in crate::teams) fn queue_blockers(queue: &Queue, at: u64, codes: &mut Vec<&'static str>) {
    for item in queue.items() {
        if item.state == Delivery::Sending {
            add(codes, "sending");
        }
        if item.partial {
            add(codes, "partial");
        }
        if item.group_started {
            add(codes, "groupStarted");
        }
    }
    if !queue.at_rest(at) && !codes.contains(&"sending") {
        add(codes, "unknown");
    }
}
/// 已送達的提示等 CLI 本輪結束；尚未送達的提示只在派送期限內阻擋。
pub(crate) fn draft_writing(
    db: &Connection,
    team_id: &str,
    session_id: &str,
    epoch: u64,
) -> Result<bool> {
    draft_writing_at(db, team_id, session_id, epoch, now())
}

fn draft_writing_at(
    db: &Connection,
    team: &str,
    session: &str,
    epoch: u64,
    at: u64,
) -> Result<bool> {
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_handoff_drafts WHERE team_id=?1 AND author_session_id=?2 AND epoch=?3 AND state='writing' AND (delivered_at IS NOT NULL OR expires_at IS NULL OR expires_at>?4))",params![team,session,epoch,at],|r|r.get(0))?)
}

pub(in crate::teams) fn durable_blockers(
    db: &Connection,
    team: &str,
    session: &str,
    epoch: u64,
    codes: &mut Vec<&'static str>,
) -> Result<()> {
    if draft_writing(db, team, session, epoch)? {
        add(codes, "draftWriting");
    }
    if attempts::has_open_write(db, session)? || outbox::has_open_write(db, session)? {
        add(codes, "sending");
    }
    Ok(())
}

fn duty_item(item: &Queued, route: &Route) -> bool {
    if task_item(item) {
        return false;
    }
    if let Some(stamp) = &item.leader_route {
        return route.covers_queued(Some(stamp));
    }
    route.epoch == 0
        && item.team_notice.as_ref().is_some_and(|n| {
            n.team_id == route.team_id
                && (n.payload["notice"] == true || n.payload["directVerification"] == true)
        })
}

fn task_item(item: &Queued) -> bool {
    matches!(
        item.origin,
        Some(QueueOrigin::Team {
            kind: crate::queue::TeamKind::Task
        })
    )
}

fn split_queue(queue: &[Queued], route: &Route) -> (Vec<Queued>, Vec<Queued>) {
    let groups: std::collections::HashSet<_> = queue
        .iter()
        .filter(|item| duty_item(item, route))
        .filter_map(|item| item.group.as_deref())
        .collect();
    let (moved, mut retained): (Vec<_>, Vec<_>) = queue.iter().cloned().partition(|item| {
        item.state == Delivery::Pending
            && !item.partial
            && !item.group_started
            && (duty_item(item, route)
                || (item.leader_route.is_none()
                    && item.group.as_deref().is_some_and(|g| groups.contains(g))))
            && item.group.as_deref().is_none_or(|group| {
                queue
                    .iter()
                    .filter(|other| other.group.as_deref() == Some(group))
                    .all(|other| {
                        !task_item(other)
                            && other.state == Delivery::Pending
                            && !other.partial
                            && !other.group_started
                            && other
                                .leader_route
                                .as_ref()
                                .is_none_or(|stamp| route.covers_queued(Some(stamp)))
                    })
            })
    });
    // 舊版看守任務已帶當值路由；改標個人投遞，導向原會話而非下一席。
    for item in &mut retained {
        if task_item(item) {
            if let Some(stamp) = item
                .leader_route
                .as_mut()
                .filter(|stamp| route.covers_queued(Some(*stamp)))
            {
                stamp.personal = true;
            }
        }
    }
    (moved, retained)
}

/// 順序固定：團隊 slow → write → 會話 input_gate → controller → queue → SQLite。
/// 不等 CLI 或已佔用的輸入入口；在提交 SQLite 前不動記憶體。
/// `validate` 可在提交前核對並快照草稿版本；不能啟動程序或取得其他 runtime 鎖。
pub fn freeze_validated(
    sessions: &Manager,
    store: &Store,
    req: Request<'_>,
    control: Control<'_>,
    validate: impl FnOnce(&Connection, &Transfer) -> Result<()>,
) -> Result<Transfer> {
    freeze_transaction(
        sessions,
        store,
        req,
        control,
        |runtime, at| runtime_blockers(sessions, runtime, at),
        Some(validate),
    )?
    .context("交接未冻结")
}

/// 使用與凍結相同的門檻與控制權核對，但不寫 SQLite、不預留輸入，也不重播已受理的請求。
/// 回傳後已放鎖；呼叫方後續寫入仍須核對世代與控制權。
pub fn check_idle(
    sessions: &Manager,
    store: &Store,
    req: Request<'_>,
    control: Control<'_>,
) -> Result<()> {
    freeze_transaction(
        sessions,
        store,
        req,
        control,
        |runtime, at| runtime_blockers(sessions, runtime, at),
        None::<fn(&Connection, &Transfer) -> Result<()>>,
    )
    .map(|_| ())
}

pub fn freeze(
    sessions: &Manager,
    store: &Store,
    req: Request<'_>,
    control: Control<'_>,
) -> Result<Transfer> {
    freeze_validated(sessions, store, req, control, |_, _| Ok(()))
}

#[cfg(test)]
fn freeze_with(
    sessions: &Manager,
    store: &Store,
    req: Request<'_>,
    control: Control<'_>,
    blockers: impl Fn(&Runtime, u64) -> Vec<&'static str>,
) -> Result<Transfer> {
    freeze_transaction(
        sessions,
        store,
        req,
        control,
        blockers,
        Some(|_: &Connection, _: &Transfer| Ok(())),
    )?
    .context("交接未冻结")
}

fn freeze_transaction(
    sessions: &Manager,
    store: &Store,
    req: Request<'_>,
    control: Control<'_>,
    blockers: impl Fn(&Runtime, u64) -> Vec<&'static str>,
    validate: Option<impl FnOnce(&Connection, &Transfer) -> Result<()>>,
) -> Result<Option<Transfer>> {
    let freeze = validate.is_some();
    let locks = team_locks(req.team_id);
    let deferred = matches!(control, Control::ScheduledReturn);
    anyhow::ensure!(
        !deferred || req.direction == Direction::Inbound,
        "自动操作只能用于到期销假"
    );
    let snapshot = || -> Result<_> {
        let db = store.0.lock().unwrap();
        let previous = if freeze {
            db.query_row(&format!("SELECT {COLUMNS} FROM team_leader_transfers WHERE team_id=?1 AND request_id=?2"),params![req.team_id,req.request_id],fields).optional()?
        } else {
            None
        };
        if let Some((transfer, fingerprint)) = previous {
            if fingerprint != req.fingerprint || transfer.direction != req.direction {
                return Err(rejected(
                    "request_conflict",
                    409,
                    "同一请求的内容已变化，请重新操作",
                ));
            }
            return Ok(Err(transfer));
        }
        Ok(Ok(check_source(&db, &req)?))
    };
    let (_, source) = match snapshot()? {
        Ok(found) => found,
        Err(previous) => return Ok(Some(previous)),
    };
    let at = now();
    let runtime = sessions.live_runtime(&source);
    let rejected_busy = |initial| -> anyhow::Error {
        let mut codes = runtime
            .as_ref()
            .map_or_else(|| vec!["unknown"], |runtime| blockers(runtime, at));
        add(&mut codes, initial);
        if let Some(queue) = runtime
            .as_ref()
            .and_then(|runtime| runtime.queue.try_lock().ok())
        {
            queue_blockers(&queue, at, &mut codes);
        }
        let _ = durable_blockers(
            &store.0.lock().unwrap(),
            req.team_id,
            &source,
            req.epoch,
            &mut codes,
        );
        busy(req.direction, &source, &codes)
    };
    if req.direction == Direction::Outbound && req.until.is_some_and(|until| until <= at) {
        return Err(rejected("invalid_until", 400, "回归时间必须晚于当前时间"));
    }
    let lock_error = || {
        // 「unknown」可能是鎖外觀測尚未取得；自動銷假須等完整空閒檢查，才會消耗到期紀錄。
        if deferred {
            rejected("handoff_retry", 409, "暂时无法核对会话，请重试")
        } else {
            rejected_busy("unknown")
        }
    };
    let _slow = locks.slow.try_lock().map_err(|_| lock_error())?;
    let _write = locks.write.try_lock().map_err(|_| lock_error())?;
    let (_, check) = match snapshot()? {
        Ok(found) => found,
        Err(previous) => return Ok(Some(previous)),
    };
    if check != source {
        return Err(stale());
    }
    let runtime = runtime.as_ref().ok_or_else(|| rejected_busy("unknown"))?;
    let auth = match control {
        Control::Device(auth) => Some(auth),
        Control::ScheduledReturn => None,
    };
    let result = runtime.try_team_handoff(|| {
        runtime.with_handover_control(auth, || -> Result<Option<Transfer>> {
            let mut codes = blockers(runtime,at);
            let mut queue = runtime.queue.try_lock().map_err(|_| {
                if deferred { return lock_error(); }
                add(&mut codes,"unknown");
                let _ = durable_blockers(&store.0.lock().unwrap(),req.team_id,&source,req.epoch,&mut codes);
                busy(req.direction,&source,&codes)
            })?;
            queue_blockers(&queue,at,&mut codes);
            // 審批在獨立 hook 執行緒出現；在 SQLite 提交前保留這份最後的快照。
            let approvals = runtime.approvals.lock().unwrap();
            if approvals.iter().any(|item|item.open()) { add(&mut codes,"approval"); }
            let mut db = store.0.lock().unwrap();
            let tx = db.transaction_with_behavior(if freeze { rusqlite::TransactionBehavior::Immediate } else { rusqlite::TransactionBehavior::Deferred })?;
            let (current, check) = check_source(&tx,&req)?;
            if source!=check { return Err(stale()); }
            durable_blockers(&tx,req.team_id,&source,req.epoch,&mut codes)?;
            if runtime.sending.load(Ordering::Relaxed)!=0 { add(&mut codes,"sending"); }
            if runtime.ending.load(Ordering::Relaxed) || !tx.query_row("SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1 AND json_extract(data,'$.status')='running')",[&source],|r|r.get::<_,bool>(0))? { add(&mut codes,"unknown"); }
            if !codes.is_empty() { return Err(busy(req.direction,&source,&codes)); }

            // 上一趟已發布但尚未放得下的職務項仍屬這個席位；先入列，再受理下一趟。
            if tx.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_transfer_items WHERE team_id=?1 AND (state IN ('ready','returnReady') OR (state='held' AND operation_id IN (SELECT id FROM team_leader_transfers WHERE team_id=?1 AND state='rollbackPending'))))",[req.team_id],|r|r.get::<_,bool>(0))? {
                return Err(busy(req.direction,&source,&["unknown"]));
            }
            // 先等失敗的接替退出並解除連結，否則新回程會凍結團隊，反過來擋住舊工作收尾。
            if req.direction == Direction::Inbound && tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM team_leader_leave_work w
                 JOIN team_leader_transfers x ON x.id=w.operation_id
                 JOIN sessions s ON s.id=w.target_session_id
                 WHERE x.team_id=?1 AND x.term_id=?2 AND x.direction='inbound'
                   AND x.state IN ('rolledBack','rollbackPending') AND w.target_owned=1
                   AND json_extract(s.data,'$.replaces')=?3
                   AND NOT EXISTS(SELECT 1 FROM team_members WHERE session_id=s.id))",
                params![req.team_id,req.term_id,current.primary_leader_session_id], |r|r.get::<_,bool>(0),
            )? {
                return Err(if deferred { lock_error() } else { rejected("leave_in_progress",409,"上一次交接正在收尾，请稍后重试") });
            }
            if deferred && !current.leader_vacation.as_ref().and_then(|term|term.until).is_some_and(|until|until<=at) { return Err(rejected("return_not_due",409,"尚未到回归时间")); }
            let Some(validate) = validate else { return Ok(None); };
            let route = current.route(req.team_id).ok_or_else(stale)?;
            let (moved, retained) = split_queue(queue.items(),&route);
            let checkpoint_seq = tx.query_row("SELECT COALESCE(MAX(seq),0) FROM team_events WHERE team_id=?1",[req.team_id], |r| r.get(0))?;
            let id=Uuid::new_v4().to_string();
            let (term_id, revision, handoff_revision) = match req.direction {
                Direction::Outbound => {
                    let term_id = Uuid::new_v4().to_string();
                    tx.execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,phase,epoch,until_ms,start_request_id,checkpoint_seq,created_at,handoff_revision) VALUES (?1,?2,?3,'handingOver',?4,?5,?6,?7,?8,1)",params![term_id,req.team_id,source,req.epoch,req.until,req.request_id,checkpoint_seq,at])?;
                    (term_id,1,1)
                }
                Direction::Inbound => {
                    let term = current.leader_vacation.as_ref().context("缺少休假任期")?;
                    tx.execute("UPDATE team_leader_terms SET phase='returning',effective_holder_id=NULL,revision=revision+1,handoff_revision=handoff_revision+1,return_request_id=?2,checkpoint_seq=?3,error_code=NULL WHERE term_id=?1",params![term.id,req.request_id,checkpoint_seq])?;
                    (term.id.clone(),term.revision+1,term.handoff_revision+1)
                }
            };
            let transfer = Transfer { id, team_id:req.team_id.into(), term_id, direction:req.direction, source:source.clone(), epoch:req.epoch, revision, handoff_revision, checkpoint_seq,state:"frozen".into() };
            tx.execute("INSERT INTO team_leader_transfers VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,'frozen',?11)",params![transfer.id,transfer.team_id,transfer.term_id,transfer.direction.as_str(),transfer.source,transfer.epoch,transfer.revision,transfer.checkpoint_seq,req.request_id,req.fingerprint,transfer.handoff_revision])?;
            tx.execute("INSERT INTO team_leader_requests VALUES (?1,?2,?3,?4)",params![req.team_id,req.request_id,req.fingerprint,transfer.term_id])?;
            stage(&tx,&transfer,&moved,true)?;
            Store::write_queue(&tx,&source,&retained)?;
            validate(&tx,&transfer)?;
            tx.commit()?;
            queue.handover_committed(retained,true);
            drop(approvals);
            Ok(Some(transfer))
        }).map_err(|_|rejected("control_required",409,"请先取得本设备的输入权"))?
    }).ok_or_else(|| if deferred { lock_error() } else { rejected_busy("sending") })??;
    if result.is_some() {
        runtime.touch();
        sessions.changed.notify_waiters();
        bump_revision();
    }
    Ok(result)
}

fn stage(db: &Connection, transfer: &Transfer, items: &[Queued], original: bool) -> Result<()> {
    let mut positions = HashMap::<&str, u64>::new();
    let offset: u64 = db.query_row(
        "SELECT COALESCE(MAX(ordinal)+1,0) FROM team_leader_transfer_items WHERE operation_id=?1",
        [&transfer.id],
        |r| r.get(0),
    )?;
    for (index, item) in items.iter().enumerate() {
        let message = item.group.as_deref().unwrap_or(&item.id);
        let segment = positions.entry(message).or_default();
        anyhow::ensure!(db.execute("INSERT INTO team_leader_transfer_items VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,'held',NULL,?10)
            ON CONFLICT(term_id,direction,message_id,segment) DO UPDATE SET operation_id=excluded.operation_id,ordinal=excluded.ordinal,data=excluded.data,state='held',destination_session_id=NULL,original=excluded.original
            WHERE team_leader_transfer_items.state='returned' AND team_leader_transfer_items.queue_id=excluded.queue_id",
            params![transfer.team_id,transfer.term_id,transfer.direction.as_str(),message,*segment,transfer.id,offset+index as u64,item.id,serde_json::to_string(item)?,original])?==1,"交接消息已经登记");
        *segment += 1;
        outbox::hold_for_handover(db, &transfer.team_id, &transfer.source, &item.id)?;
    }
    Ok(())
}

/// 呼叫者已持有團隊路由鎖，副作用在同一 SQLite 交易寫入（例如通知 outbox 或原事件）。
#[cfg(test)]
pub(crate) fn enqueue(
    db: &Connection,
    transfer: &Transfer,
    parts: &[String],
    at: u64,
    origin: QueueOrigin,
    notice: Option<(usize, TeamNoticeDelivery)>,
    write: impl FnOnce(&Connection, &[Queued]) -> Result<()>,
) -> Result<Vec<Queued>> {
    enqueue_with_origins(db, transfer, parts, at, origin, notice, None, write)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn enqueue_with_origins(
    db: &Connection,
    transfer: &Transfer,
    parts: &[String],
    at: u64,
    origin: QueueOrigin,
    notice: Option<(usize, TeamNoticeDelivery)>,
    origins: Option<&[crate::message_origin::QueuedOrigin]>,
    write: impl FnOnce(&Connection, &[Queued]) -> Result<()>,
) -> Result<Vec<Queued>> {
    anyhow::ensure!(
        frozen(db, &transfer.team_id)?.as_ref() == Some(transfer),
        "交接状态已变化"
    );
    let items = Queue::handover_parts_with_origins(parts, at, origin, notice, origins)?;
    stage(db, transfer, &items, false)?;
    write(db, &items)?;
    Ok(items)
}

pub(crate) fn staged(db: &Connection, transfer: &Transfer) -> Result<Vec<Queued>> {
    let mut stmt=db.prepare("SELECT data FROM team_leader_transfer_items WHERE operation_id=?1 AND state='held' ORDER BY ordinal")?;
    let rows = stmt.query_map([&transfer.id], |r| r.get::<_, String>(0))?;
    rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
}

/// 供交接包列出凍結當下已接受的職務項；交接期間新來的項目另從暫存匣釋出。
pub fn original_message_ids(
    db: &Connection,
    transfer: &Transfer,
) -> Result<Vec<(String, u64, String)>> {
    let mut stmt=db.prepare("SELECT message_id,segment,queue_id FROM team_leader_transfer_items WHERE operation_id=?1 AND original=1 ORDER BY ordinal")?;
    let rows = stmt.query_map([&transfer.id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

pub enum Resolution<'a> {
    Commit { target: &'a str },
    Rollback { error_code: &'a str },
}

/// ⑥ 的 `authorize` 必須在此交易內核對候任程序、完整包收據與 accept 版本；回滾不呼叫它。
/// `destination` 僅用於送回已恢復的原席；正常回滾為 None。
pub fn finish(
    sessions: &Manager,
    store: &Store,
    id: &str,
    resolution: Resolution<'_>,
    destination: Option<&str>,
    authorize: impl FnOnce(&Connection, &Transfer) -> Result<()>,
) -> Result<Transfer> {
    finish_with_rollback(
        sessions,
        store,
        id,
        resolution,
        destination,
        authorize,
        |_, _| Ok(()),
    )
}

pub(in crate::teams) fn finish_with_rollback(
    sessions: &Manager,
    store: &Store,
    id: &str,
    resolution: Resolution<'_>,
    destination: Option<&str>,
    authorize: impl FnOnce(&Connection, &Transfer) -> Result<()>,
    on_rollback: impl FnOnce(&Connection, &Transfer) -> Result<()>,
) -> Result<Transfer> {
    let transfer = by_id(&store.0.lock().unwrap(), id)?.ok_or_else(missing)?;
    let locks = team_locks(&transfer.team_id);
    let _slow = hold(&locks.slow);
    let _write = hold(&locks.write);
    let transfer = by_id(&store.0.lock().unwrap(), id)?.ok_or_else(missing)?;
    if !matches!(transfer.state.as_str(), "frozen" | "rollbackPending") {
        anyhow::ensure!(
            matches!(
                (&resolution, transfer.state.as_str()),
                (Resolution::Commit { .. }, "committed")
                    | (Resolution::Rollback { .. }, "rolledBack")
            ),
            "交接已结束"
        );
        return Ok(transfer);
    }
    let forward = matches!(resolution, Resolution::Commit { .. });
    anyhow::ensure!(!forward || transfer.state == "frozen", "交接已撤回");
    let dest = match resolution {
        Resolution::Commit { target } => target,
        Resolution::Rollback { .. } => destination.unwrap_or(&transfer.source),
    };
    let source_runtime = sessions.live_runtime(&transfer.source);
    let dest_runtime = running_runtime(sessions, dest);
    anyhow::ensure!(!forward || dest_runtime.is_some(), "候任统筹会话未在运行");
    let mut runtimes = source_runtime
        .into_iter()
        .chain(dest_runtime.clone())
        .collect::<Vec<_>>();
    runtimes.sort_by_key(|rt| rt.info.lock().unwrap().id.clone());
    runtimes.dedup_by(|stranger, same| Arc::ptr_eq(stranger, same));
    let mut queues = runtimes
        .iter()
        .map(|rt| rt.queue.lock().unwrap())
        .collect::<Vec<_>>();
    let destination_index = dest_runtime
        .as_ref()
        .and_then(|rt| runtimes.iter().position(|item| Arc::ptr_eq(item, rt)));
    let source_index = runtimes
        .iter()
        .position(|rt| rt.info.lock().unwrap().id == transfer.source);
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let mut result = transfer.clone();
    if transfer.state == "frozen" {
        let view = effective_leader(&tx, &transfer.team_id)?;
        let term = view
            .leader_vacation
            .as_ref()
            .filter(|term| {
                view.leadership_epoch == transfer.epoch
                    && term.id == transfer.term_id
                    && term.phase == transfer.direction.phase()
                    && term.revision == transfer.revision
                    && term.handoff_revision == transfer.handoff_revision
            })
            .ok_or_else(stale)?;
        let at = now();
        let epoch = transfer.epoch.checked_add(1).ok_or_else(stale)?;
        match resolution {
            Resolution::Commit { target } => {
                authorize(&tx, &transfer)?;
                let primary = view
                    .primary_leader_session_id
                    .as_deref()
                    .context("缺少原统筹")?;
                anyhow::ensure!(target != transfer.source, "候任统筹必须是另一个会话");
                if transfer.direction == Direction::Outbound {
                    anyhow::ensure!(term.deputy_session_id.as_deref().is_none_or(|sid|sid==target) && tx.query_row("SELECT EXISTS(SELECT 1 FROM team_members WHERE team_id=?1 AND session_id=?2 AND role='acting_leader')",params![transfer.team_id,target],|r|r.get::<_,bool>(0))?,"会话不是本任期的候任统筹");
                    tx.execute("UPDATE team_members SET vacation_since=?3,vacation_until=?4 WHERE team_id=?1 AND session_id=?2",params![transfer.team_id,primary,at,term.until])?;
                    tx.execute("UPDATE team_leader_terms SET phase='active',deputy_session_id=?2,effective_holder_id=?2,started_at=?3,epoch=?4,revision=revision+1 WHERE term_id=?1",params![transfer.term_id,target,at,epoch])?;
                } else {
                    anyhow::ensure!(primary == target, "会话不是原统筹");
                    tx.execute("UPDATE team_members SET vacation_since=NULL,vacation_until=NULL WHERE team_id=?1 AND session_id=?2",params![transfer.team_id,primary])?;
                    tx.execute("UPDATE team_leader_terms SET effective_holder_id=?2,ended_at=?3,epoch=?4,revision=revision+1 WHERE term_id=?1",params![transfer.term_id,target,at,epoch])?;
                }
            }
            Resolution::Rollback { error_code } => {
                if transfer.direction == Direction::Outbound {
                    tx.execute("UPDATE team_leader_terms SET ended_at=?2,epoch=?3,error_code=?4,revision=revision+1 WHERE term_id=?1",params![transfer.term_id,at,epoch,error_code])?;
                } else {
                    tx.execute("UPDATE team_leader_terms SET phase='active',effective_holder_id=deputy_session_id,epoch=?2,error_code=?3,revision=revision+1 WHERE term_id=?1",params![transfer.term_id,epoch,error_code])?;
                }
                // 回滾不換撰寫者；保留同一方向及任期的草稿版本供手動、定時重試。
                let draft_term =
                    (transfer.direction == Direction::Inbound).then_some(&transfer.term_id);
                tx.execute(
                    "UPDATE team_leader_handoff_drafts SET epoch=?4
                     WHERE team_id=?1 AND author_session_id=?2 AND epoch=?3 AND direction=?5 AND term_id IS ?6
                       AND (state!='writing' OR (delivered_at IS NULL AND expires_at<=?7))",
                    params![transfer.team_id, transfer.source, transfer.epoch, epoch, transfer.direction.as_str(), draft_term, at],
                )?;
                on_rollback(&tx, &transfer)?;
                insert_event(
                    &tx,
                    &transfer.team_id,
                    "leader_leave_failed",
                    Some(&transfer.source),
                    None,
                    json!({"termId":transfer.term_id,"direction":transfer.direction.as_str(),"epoch":epoch,"revision":transfer.revision+1,"code":error_code}),
                )?;
            }
        }
    }
    let mut resumed = None;
    if let Some(index) = destination_index {
        let route = effective_leader(&tx, &transfer.team_id)?
            .route(&transfer.team_id)
            .filter(|route| route.session_id == dest)
            .ok_or_else(stale)?;
        let mut items = queues[index].items().to_vec();
        tx.execute("UPDATE team_leader_transfer_items SET state=?2,destination_session_id=?3 WHERE operation_id=?1 AND state='held'",params![transfer.id,if forward {"ready"} else {"returnReady"},dest])?;
        release_ready(&tx, &route, &mut items)?;
        Store::write_queue(&tx, dest, &items)?;
        resumed = Some((index, items));
    } else if forward {
        bail!("候任统筹会话未在运行");
    }
    result.state = if forward {
        "committed"
    } else if destination_index.is_some() || staged(&tx, &transfer)?.is_empty() {
        "rolledBack"
    } else {
        "rollbackPending"
    }
    .into();
    tx.execute(
        "UPDATE team_leader_transfers SET state=?2 WHERE id=?1",
        params![transfer.id, result.state],
    )?;
    tx.commit()?;
    if let Some((index, items)) = resumed {
        queues[index].handover_committed(items, false);
    }
    if let Some(index) = source_index.filter(|i| Some(*i) != destination_index) {
        let items = queues[index].items().to_vec();
        queues[index].handover_committed(items, false);
    }
    drop(queues);
    drop(db);
    for rt in runtimes {
        rt.touch();
    }
    sessions.changed.notify_waiters();
    bump_revision();
    Ok(result)
}

/// 只釋出放得下的完整組，未入列的項目仍保存在 SQLite。
fn release_ready(db: &Connection, route: &Route, items: &mut Vec<Queued>) -> Result<bool> {
    let mut query = db.prepare(
        "SELECT t.operation_id,t.state,t.message_id,t.data FROM team_leader_transfer_items t
        JOIN team_leader_transfers op ON op.id=t.operation_id
        WHERE t.team_id=?1 AND t.destination_session_id=?2 AND t.state IN ('ready','returnReady')
        ORDER BY op.rowid,t.ordinal",
    )?;
    let pending = query
        .query_map(params![route.team_id, route.session_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut changed = false;
    for group in
        pending.chunk_by(|a, b| (a.0.as_str(), a.2.as_str()) == (b.0.as_str(), b.2.as_str()))
    {
        if items.len() + group.len() > crate::queue::LIMIT {
            break;
        }
        let added = group
            .iter()
            .map(|(_, _, _, data)| serde_json::from_str::<Queued>(data))
            .collect::<std::result::Result<Vec<_>, _>>()?;
        for mut item in added {
            anyhow::ensure!(
                !items.iter().any(|other| other.id == item.id),
                "交接消息已存在于目的队列"
            );
            anyhow::ensure!(!task_item(&item), "交接暂存含已派任务，不能改派");
            item.leader_route = Some(Route {
                handover: true,
                handover_id: Some(group[0].0.clone()),
                ..route.clone()
            });
            outbox::release_handover(db, &route.team_id, &route.session_id, &item.id, now())?;
            items.push(item);
        }
        db.execute("UPDATE team_leader_transfer_items SET state=?4 WHERE operation_id=?1 AND message_id=?2 AND state=?3",params![group[0].0,group[0].2,group[0].1,if group[0].1=="ready" {"released"}else{"returned"}])?;
        changed = true;
    }
    Ok(changed)
}

/// 交接完成後，佇列有空間才繼續釋出。仍依團隊鎖 → 佇列 → SQLite，並核對最新當值路由。
pub(in crate::teams) fn refill(sessions: &Manager, store: &Store, team: &str) -> Result<()> {
    let route = {
        let db = store.0.lock().unwrap();
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_transfer_items WHERE team_id=?1 AND state IN ('ready','returnReady'))",[team],|r|r.get::<_,bool>(0))? { return Ok(()); }
        effective_leader(&db, team)?.route(team)
    };
    let Some(route) = route else {
        return Ok(());
    };
    let locks = team_locks(team);
    let Ok(_slow) = locks.slow.try_lock() else {
        return Ok(());
    };
    let Ok(_write) = locks.write.try_lock() else {
        return Ok(());
    };
    let Some(runtime) = running_runtime(sessions, &route.session_id) else {
        return Ok(());
    };
    let mut queue = runtime.queue.lock().unwrap();
    if queue.items().len() >= crate::queue::LIMIT {
        return Ok(());
    }
    let mut items = queue.items().to_vec();
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    route.require(&tx)?;
    if !release_ready(&tx, &route, &mut items)? {
        return Ok(());
    }
    Store::write_queue(&tx, &route.session_id, &items)?;
    tx.commit()?;
    queue.handover_committed(items, false);
    drop(db);
    drop(queue);
    runtime.touch();
    sessions.changed.notify_waiters();
    bump_revision();
    Ok(())
}

/// 歸檔與待送項撤回同一交易；半送與寫入不明項保留原樣供使用者檢查。
/// 呼叫端依序持有團隊 slow、write，再由此取得各席佇列。
pub(in crate::teams) fn archive(
    sessions: &Manager,
    store: &Store,
    team: &str,
    update: impl FnOnce(&Connection) -> Result<()>,
) -> Result<()> {
    let members = load_members(store, team)?;
    let mut ids = members
        .into_iter()
        .filter(|member| is_leadership_seat(&member.role))
        .map(|member| member.session_id)
        .collect::<Vec<_>>();
    ids.sort();
    let runtimes = ids
        .iter()
        .filter_map(|id| sessions.live_runtime(id).map(|rt| (id, rt)))
        .collect::<Vec<_>>();
    let mut queues = runtimes
        .iter()
        .map(|(_, runtime)| runtime.queue.lock().unwrap())
        .collect::<Vec<_>>();
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    update(&tx)?;
    tx.execute(
        "DELETE FROM team_leader_notice_buffer WHERE team_id=?1",
        [team],
    )?;
    let term = effective_leader(&tx, team)?
        .leader_vacation
        .map(|term| term.id);
    let mut changes = vec![];
    if let Some(term) = term {
        for ((id, _), queue) in runtimes.iter().zip(queues.iter()) {
            let safe = |item: &Queued| {
                item.state == Delivery::Pending
                    && !item.partial
                    && !item.group_started
                    && !task_item(item)
                    && item.leader_route.as_ref().is_some_and(|route| {
                        route.team_id == team
                            && route.term.as_deref() == Some(term.as_str())
                            && !route.personal
                    })
            };
            let mut keep = vec![];
            for item in queue.items() {
                if safe(item)
                    && item.group.as_deref().is_none_or(|group| {
                        queue
                            .items()
                            .iter()
                            .filter(|entry| entry.group.as_deref() == Some(group))
                            .all(safe)
                    })
                {
                    outbox::dismiss(&tx, &item.id)?;
                    attempts::cancel_handover(&tx, team, &item.id)?;
                } else {
                    keep.push(item.clone());
                }
            }
            if keep.len() != queue.items().len() {
                Store::write_queue(&tx, id, &keep)?;
            }
            changes.push(keep);
        }
        tx.execute("UPDATE team_watchdog_outbox SET phase='dismissed' WHERE team_id=?1 AND phase='handover' AND queue_id IN
           (SELECT queue_id FROM team_leader_transfer_items WHERE term_id=?2 AND state IN ('held','ready','returnReady'))",params![team,term])?;
        tx.execute("UPDATE team_task_attempts SET write_state='cancelled' WHERE team_id=?1 AND write_state='handover' AND queue_id IN
           (SELECT queue_id FROM team_leader_transfer_items WHERE term_id=?2 AND state='held')",params![team,term])?;
        tx.execute("UPDATE team_leader_transfer_items SET state='withdrawn' WHERE term_id=?1 AND state IN ('held','ready','returnReady')",[&term])?;
        tx.execute("UPDATE team_leader_transfers SET state='withdrawn' WHERE term_id=?1 AND state IN ('frozen','rollbackPending')",[&term])?;
        tx.execute("UPDATE team_members SET vacation_since=NULL,vacation_until=NULL WHERE team_id=?1 AND role='leader'",[team])?;
        tx.execute("UPDATE team_leader_terms SET ended_at=?2,effective_holder_id=NULL,revision=revision+1,epoch=epoch+1,error_code='archived' WHERE term_id=?1",params![term,now()])?;
    }
    tx.commit()?;
    for (queue, items) in queues.iter_mut().zip(changes) {
        queue.handover_committed(items, false);
    }
    drop(queues);
    for (_, runtime) in runtimes {
        runtime.touch();
    }
    sessions.changed.notify_waiters();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, team};

    const PRIMARY: &str = "377dce05-00f3-49f4-82b3-d952b7bce821";
    const DEPUTY: &str = "add104de-7c1d-4365-aae6-522cf5a84372";
    const PAGE: &str = "cb231cab-41b9-437e-9180-5a096bcca772";
    const OWNER: &str = "99763f3e-6f68-4cc7-b4d5-edb929779faa";

    struct Fixture {
        root: tempfile::TempDir,
        team_id: String,
        store: Arc<Store>,
        sessions: Manager,
    }
    impl Fixture {
        fn new() -> Self {
            let root = tempfile::tempdir().unwrap();
            let store = Arc::new(Store::open(&root.path().join("data")).unwrap());
            let team_id = Uuid::new_v4().to_string();
            insert_team(&store, &team(&team_id)).unwrap();
            insert_team(&store, &team("other")).unwrap();
            for (id, role) in [(PRIMARY, "leader"), (DEPUTY, "acting_leader")] {
                insert_member(&store, &sample_member(&team_id, id, id, role, false, 0)).unwrap();
                let info = serde_json::from_value(json!({"id":id,"projectId":"unused","title":"Fixture","agent":"shell","executable":"/bin/sh","args":[],"createdAt":1,"status":"running"})).unwrap();
                store.save_session(&info).unwrap();
            }
            let sessions = Self::manager(root.path(), store.clone());
            let result = Self {
                root,
                team_id,
                store,
                sessions,
            };
            for id in [PRIMARY, DEPUTY] {
                let rt = result.reattach_fixture(id);
                rt.attend(crate::sessions::Attendee {
                    id: "attachment".into(),
                    device: "device".into(),
                    page: Some(PAGE.into()),
                    owner_key: Some(OWNER.into()),
                    name: "Fixture".into(),
                    agent: None,
                    client: None,
                    active: true,
                    since: 1,
                });
                rt.claim_control("attachment", true);
            }
            result
        }
        fn manager(path: &std::path::Path, store: Arc<Store>) -> Manager {
            Manager::new(
                path.join("replay"),
                store,
                Arc::new(crate::native::Native::new(
                    path.join("claude"),
                    path.join("codex"),
                )),
            )
        }
        fn reattach_fixture(&self, id: &str) -> Arc<Runtime> {
            let runtime = self.sessions.find(id).unwrap();
            *runtime.queue.lock().unwrap() = Queue::reattach(self.store.clone(), id).unwrap();
            self.sessions
                .live
                .lock()
                .unwrap()
                .insert(id.into(), runtime.clone());
            runtime
        }
        fn freeze(
            &self,
            direction: Direction,
            key: &str,
            epoch: u64,
            term: Option<&Transfer>,
            cli: CliState,
        ) -> Result<Transfer> {
            freeze_with(
                &self.sessions,
                &self.store,
                Req::make(&self.team_id, direction, key, epoch, term),
                auth(),
                |runtime, at| runtime_blockers_for(runtime, at, cli, Default::default()),
            )
        }
        fn route(&self) -> Route {
            load(&self.store, &self.team_id)
                .unwrap()
                .route(&self.team_id)
                .unwrap()
        }
        fn add(&self, source: &str, parts: &[&str], personal: bool) -> Vec<String> {
            let texts = parts.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
            let runtime = self.sessions.live_runtime(source).unwrap();
            let mut route = self.route();
            route.personal = personal;
            let mut ids = vec![];
            runtime
                .queue
                .lock()
                .unwrap()
                .push_to_leader(&texts, 1, QueueOrigin::User, None, &route, |_, items| {
                    ids = items.iter().map(|item| item.id.clone()).collect();
                    Ok(())
                })
                .unwrap();
            ids
        }
    }
    struct Req;
    impl Req {
        fn make<'a>(
            team_id: &'a str,
            direction: Direction,
            key: &'a str,
            epoch: u64,
            term: Option<&'a Transfer>,
        ) -> Request<'a> {
            Request {
                team_id,
                request_id: key,
                fingerprint: key,
                epoch,
                direction,
                term_id: term.map(|t| t.term_id.as_str()),
                revision: term.map(|t| t.revision + 1),
                until: None,
            }
        }
    }
    fn auth() -> Control<'static> {
        Control::Device(LeaderInputAuth {
            credential_id: "device",
            page: Some(PAGE),
            owner_key: Some(OWNER),
            freshly_woken: false,
        })
    }
    fn failure(err: &anyhow::Error) -> &Rejected {
        err.downcast_ref().unwrap()
    }
    fn assert_codes(err: anyhow::Error, codes: &[&str]) {
        let rejected = failure(&err);
        assert_eq!(rejected.code, "leader_busy");
        assert_eq!(rejected.status, 409);
        for code in codes {
            assert!(
                rejected.blockers.iter().any(|block| block.code == *code),
                "{code}: {:?}",
                rejected.blockers
            );
        }
    }

    #[test]
    fn scheduled_return_retries_team_lock_contention_instead_of_consuming_the_due_time() {
        let f = Fixture::new();
        let out = f
            .freeze(Direction::Outbound, "start", 0, None, CliState::Idle)
            .unwrap();
        finish(
            &f.sessions,
            &f.store,
            &out.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        f.store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_terms SET until_ms=1 WHERE term_id=?1",
                [&out.term_id],
            )
            .unwrap();
        let req = || Req::make(&f.team_id, Direction::Inbound, "return", 1, Some(&out));
        let locks = team_locks(&f.team_id);
        for held in [&locks.slow, &locks.write] {
            let _guard = hold(held);
            let error = freeze_validated(
                &f.sessions,
                &f.store,
                req(),
                Control::ScheduledReturn,
                |_, _| Ok(()),
            )
            .unwrap_err();
            assert_eq!(failure(&error).code, "handoff_retry");
            assert!(failure(&error).blockers.is_empty());
        }
        let x = freeze_transaction(
            &f.sessions,
            &f.store,
            req(),
            Control::ScheduledReturn,
            |_, _| Vec::new(),
            Some(|_: &Connection, _: &Transfer| Ok(())),
        )
        .unwrap()
        .unwrap();
        assert_eq!(x.direction, Direction::Inbound);
    }

    #[test]
    fn an_unadopted_return_must_finish_cleanup_before_a_new_return() {
        let f = Fixture::new();
        let out = f
            .freeze(Direction::Outbound, "start", 0, None, CliState::Idle)
            .unwrap();
        finish(
            &f.sessions,
            &f.store,
            &out.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        let returning = f
            .freeze(
                Direction::Inbound,
                "first-return",
                1,
                Some(&out),
                CliState::Idle,
            )
            .unwrap();
        let orphan = Uuid::new_v4().to_string();
        let mut replacement = f.store.session(PRIMARY).unwrap();
        replacement.id = orphan.clone();
        replacement.replaces = Some(PRIMARY.into());
        f.store.save_session(&replacement).unwrap();
        f.store.0.lock().unwrap().execute(
            "INSERT INTO team_leader_leave_work(operation_id,team_id,target_session_id,started_at,target_owned) VALUES (?1,?2,?3,1,1)",
            params![returning.id,f.team_id,orphan],
        ).unwrap();
        let rolled_back = finish(
            &f.sessions,
            &f.store,
            &returning.id,
            Resolution::Rollback { error_code: "test" },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        f.store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_terms SET until_ms=1 WHERE term_id=?1",
                [&out.term_id],
            )
            .unwrap();
        let req = || Request {
            revision: Some(rolled_back.revision + 1),
            ..Req::make(&f.team_id, Direction::Inbound, "retry", 2, Some(&out))
        };
        let retry = |control| {
            freeze_transaction(
                &f.sessions,
                &f.store,
                req(),
                control,
                |_, _| Vec::new(),
                Some(|_: &Connection, _: &Transfer| Ok(())),
            )
        };
        assert_eq!(
            failure(&retry(auth()).unwrap_err()).code,
            "leave_in_progress"
        );
        assert_eq!(
            failure(&retry(Control::ScheduledReturn).unwrap_err()).code,
            "handoff_retry"
        );
        assert!(!f
            .sessions
            .detach_unadopted_handoff_replacement(&orphan)
            .unwrap());
        replacement.status = "exited".into();
        f.store.update_session(&replacement).unwrap();
        assert!(f
            .sessions
            .detach_unadopted_handoff_replacement(&orphan)
            .unwrap());
        assert!(f.store.session(&orphan).unwrap().replaces.is_none());
        assert!(retry(Control::ScheduledReturn).unwrap().is_some());
    }

    #[test]
    fn reserving_first_rejects_and_freezing_first_invalidates_old_writers() {
        let fixture = Fixture::new();
        let rt = fixture.sessions.live_runtime(PRIMARY).unwrap();
        let ids = fixture.add(PRIMARY, &["queued"], false);
        let original = rt.queue.lock().unwrap().items()[0].clone();
        rt.queue.lock().unwrap().start(&ids[0]).unwrap();
        assert_codes(
            fixture
                .freeze(Direction::Outbound, "first", 0, None, CliState::Idle)
                .unwrap_err(),
            &["sending"],
        );
        assert!(recover(&fixture.store).unwrap().is_empty());
        rt.queue.lock().unwrap().restore_started(original).unwrap();
        let ticket = rt.handover_ticket();
        let accepted = fixture
            .freeze(Direction::Outbound, "first", 0, None, CliState::Idle)
            .unwrap();
        assert_eq!(
            fixture
                .freeze(Direction::Outbound, "first", 0, None, CliState::Idle)
                .unwrap(),
            accepted
        );
        assert!(rt.require_handover_input(ticket).is_err());
        assert!(rt
            .input_with_ticket("attachment", b"old", ticket)
            .unwrap_err()
            .to_string()
            .contains("交接"));
        assert!(rt
            .submit("queued writer")
            .unwrap_err()
            .message()
            .contains("交接"));
        let retained = rt.queue.lock().unwrap().push("personal", now()).unwrap();
        assert!(rt.queue.lock().unwrap().start(&retained.id).is_err());
        finish(
            &fixture.sessions,
            &fixture.store,
            &accepted.id,
            Resolution::Rollback {
                error_code: "fixture",
            },
            None,
            |_, _| unreachable!(),
        )
        .unwrap();
        assert!(rt.require_handover_input(ticket).is_err());
        assert!(rt.require_handover_input(rt.handover_ticket()).is_ok());
    }

    #[test]
    fn blockers_leave_both_directions_untouched_and_return_every_known_reason() {
        let fixture = Fixture::new();
        let destination = fixture.sessions.live_runtime(DEPUTY).unwrap();
        for (direction, source) in [(Direction::Outbound, PRIMARY), (Direction::Inbound, DEPUTY)] {
            let runtime = fixture.sessions.live_runtime(source).unwrap();
            let route = fixture.route();
            let epoch = route.epoch;
            let mut values = Queue::handover_parts(
                &["sending".into(), "group".into(), "partial".into()],
                1,
                QueueOrigin::User,
                None,
            )
            .unwrap();
            values[0].state = Delivery::Sending;
            values[1].group_started = true;
            values[2].state = Delivery::Failed;
            values[2].partial = true;
            for item in &mut values {
                item.leader_route = Some(route.clone());
            }
            runtime
                .queue
                .lock()
                .unwrap()
                .handover_committed(values.clone(), false);
            fixture.store.save_queue(source, &values).unwrap();
            runtime.typing.store(true, Ordering::Relaxed);
            fixture.store.0.lock().unwrap().execute("INSERT OR REPLACE INTO team_leader_handoff_drafts(draft_id,team_id,direction,author_session_id,epoch,state,revision,created_at,updated_at) VALUES('fixture',?3,'outbound',?1,?2,'writing',1,1,1)",params![source,epoch,fixture.team_id]).unwrap();
            let req = Request {
                team_id: &fixture.team_id,
                request_id: "busy",
                fingerprint: "busy",
                epoch,
                direction,
                term_id: route.term.as_deref(),
                revision: Some(2),
                until: None,
            };
            let err = freeze_with(&fixture.sessions, &fixture.store, req, auth(), |rt, at| {
                runtime_blockers_for(
                    rt,
                    at,
                    CliState::Waiting,
                    crate::harness::CliDetail {
                        agents: 1,
                        shells: true,
                        ..Default::default()
                    },
                )
            })
            .unwrap_err();
            assert_codes(
                err,
                &[
                    "sending",
                    "partial",
                    "groupStarted",
                    "typing",
                    "approval",
                    "activeTurn",
                    "backgroundCommand",
                    "draftWriting",
                ],
            );
            assert_eq!(fixture.store.session_queue(source).unwrap(), values);
            assert_eq!(runtime.queue.lock().unwrap().items(), values);
            assert!(recover(&fixture.store).unwrap().is_empty());
            runtime.typing.store(false, Ordering::Relaxed);
            fixture
                .store
                .0
                .lock()
                .unwrap()
                .execute("DELETE FROM team_leader_handoff_drafts", [])
                .unwrap();
            runtime
                .queue
                .lock()
                .unwrap()
                .handover_committed(vec![], false);
            fixture.store.save_queue(source, &[]).unwrap();
            if direction == Direction::Outbound {
                let accepted = fixture
                    .freeze(Direction::Outbound, "out", 0, None, CliState::Idle)
                    .unwrap();
                finish(
                    &fixture.sessions,
                    &fixture.store,
                    &accepted.id,
                    Resolution::Commit { target: DEPUTY },
                    None,
                    |_, _| Ok(()),
                )
                .unwrap();
                assert!(!destination.queue.lock().unwrap().input_frozen());
            }
        }
    }

    #[test]
    fn queue_and_term_commit_together_and_reopen_never_delivers_to_both_sides() {
        let fixture = Fixture::new();
        let ids = fixture.add(PRIMARY, &["a1", "a2"], false);
        let private = fixture.add(PRIMARY, &["private"], true);
        let db = &fixture.store.0;
        db.lock().unwrap().execute_batch("CREATE TEMP TRIGGER fail_shift BEFORE INSERT ON team_leader_transfer_items BEGIN SELECT RAISE(ABORT,'test'); END;").unwrap();
        assert!(fixture
            .freeze(Direction::Outbound, "out", 0, None, CliState::Idle)
            .is_err());
        assert_eq!(fixture.store.session_queue(PRIMARY).unwrap().len(), 3);
        assert_eq!(
            fixture
                .sessions
                .live_runtime(PRIMARY)
                .unwrap()
                .queue
                .lock()
                .unwrap()
                .items()
                .len(),
            3
        );
        assert!(recover(&fixture.store).unwrap().is_empty());
        db.lock()
            .unwrap()
            .execute_batch("DROP TRIGGER fail_shift;")
            .unwrap();
        let frozen = fixture
            .freeze(Direction::Outbound, "out", 0, None, CliState::Idle)
            .unwrap();
        let late = {
            let mut db = db.lock().unwrap();
            let tx = db.transaction().unwrap();
            let added = enqueue(
                &tx,
                &frozen,
                &["new".into()],
                2,
                QueueOrigin::User,
                None,
                |_, _| Ok(()),
            )
            .unwrap();
            tx.commit().unwrap();
            added[0].id.clone()
        };
        let reopened = Arc::new(Store::open(&fixture.root.path().join("data")).unwrap());
        let resumed = Fixture::manager(fixture.root.path(), reopened.clone());
        for id in [PRIMARY, DEPUTY] {
            let rt = resumed.find(id).unwrap();
            *rt.queue.lock().unwrap() = Queue::reattach(reopened.clone(), id).unwrap();
            resumed.live.lock().unwrap().insert(id.into(), rt);
        }
        assert_eq!(recover(&reopened).unwrap(), [frozen.clone()]);
        assert!(resumed
            .live_runtime(PRIMARY)
            .unwrap()
            .queue
            .lock()
            .unwrap()
            .input_frozen());
        assert!(finish(
            &resumed,
            &reopened,
            &frozen.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| bail!("未验收")
        )
        .is_err());
        assert!(reopened.session_queue(DEPUTY).unwrap().is_empty());
        let read = |session| {
            reopened
                .session_queue(session)
                .unwrap()
                .into_iter()
                .map(|item| item.id)
                .collect::<Vec<_>>()
        };
        assert_eq!(read(PRIMARY), private);
        let finished = finish(
            &resumed,
            &reopened,
            &frozen.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        assert_eq!(finished.state, "committed");
        assert_eq!(read(DEPUTY), [ids[0].clone(), ids[1].clone(), late]);
        assert_eq!(read(PRIMARY), private);
        assert!(recover(&reopened).unwrap().is_empty());
        assert!(finish(
            &resumed,
            &reopened,
            &frozen.id,
            Resolution::Rollback { error_code: "late" },
            None,
            |_, _| Ok(())
        )
        .is_err());
        assert_eq!(load(&reopened, "other").unwrap().leadership_epoch, 0);
    }

    #[test]
    fn leave_return_archive_keeps_post_return_route_deliverable() {
        let fixture = Fixture::new();
        let accepted = fixture
            .freeze(Direction::Outbound, "out", 0, None, CliState::Idle)
            .unwrap();
        finish(
            &fixture.sessions,
            &fixture.store,
            &accepted.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        let returning = fixture
            .freeze(Direction::Inbound, "in", 1, Some(&accepted), CliState::Idle)
            .unwrap();
        finish(
            &fixture.sessions,
            &fixture.store,
            &returning.id,
            Resolution::Commit { target: PRIMARY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        let route = fixture.route();
        let ids = fixture.add(PRIMARY, &["post-return"], false);
        archive(&fixture.sessions, &fixture.store, &fixture.team_id, |db| {
            db.execute(
                "UPDATE teams SET status='archived' WHERE id=?1",
                [&fixture.team_id],
            )?;
            Ok(())
        })
        .unwrap();
        assert!(route
            .require_delivery(&fixture.store.0.lock().unwrap(), PRIMARY)
            .is_ok());
        assert_eq!(fixture.store.session_queue(PRIMARY).unwrap()[0].id, ids[0]);
    }

    #[test]
    fn rollback_after_reopen_preserves_fifo_and_migrates_outbox_without_replay() {
        let fixture = Fixture::new();
        let old = fixture.add(PRIMARY, &["held-first"], false)[0].clone();
        fixture.store.0.lock().unwrap().execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES('fixture',?1,'fixture','attempt','noProgress',1,'{}')",[&fixture.team_id]).unwrap();
        fixture.store.0.lock().unwrap().execute("INSERT INTO team_watchdog_outbox(incident_id,team_id,created_at,phase,queue_id,leader_id) VALUES('fixture',?3,1,'queued',?1,?2)",params![old,PRIMARY,fixture.team_id]).unwrap();

        let frozen = fixture
            .freeze(Direction::Outbound, "rollback", 0, None, CliState::Idle)
            .unwrap();
        let new = {
            let mut db = fixture.store.0.lock().unwrap();
            assert_eq!(
                db.query_row("SELECT phase FROM team_watchdog_outbox", [], |r| r
                    .get::<_, String>(0))
                    .unwrap(),
                "handover"
            );
            let tx = db.transaction().unwrap();
            let new = enqueue(
                &tx,
                &frozen,
                &["arrived-after".into()],
                2,
                QueueOrigin::User,
                None,
                |_, _| Ok(()),
            )
            .unwrap()[0]
                .id
                .clone();
            assert_eq!(
                original_message_ids(&tx, &frozen).unwrap(),
                [(old.clone(), 0, old.clone())]
            );
            tx.commit().unwrap();
            new
        };
        let store = Arc::new(Store::open(&fixture.root.path().join("data")).unwrap());
        let manager = Fixture::manager(fixture.root.path(), store.clone());
        let runtime = manager.find(PRIMARY).unwrap();
        *runtime.queue.lock().unwrap() = Queue::reattach(store.clone(), PRIMARY).unwrap();
        manager
            .live
            .lock()
            .unwrap()
            .insert(PRIMARY.into(), runtime.clone());
        finish(
            &manager,
            &store,
            &frozen.id,
            Resolution::Rollback {
                error_code: "fixture",
            },
            None,
            |_, _| unreachable!(),
        )
        .unwrap();
        assert_eq!(
            store
                .session_queue(PRIMARY)
                .unwrap()
                .iter()
                .map(|i| i.id.as_str())
                .collect::<Vec<_>>(),
            [old.as_str(), new.as_str()]
        );
        assert!(store.session_queue(DEPUTY).unwrap().is_empty());
        assert!(recover(&store).unwrap().is_empty());
        assert!(!runtime.queue.lock().unwrap().input_frozen());
        let db = store.0.lock().unwrap();
        assert_eq!(
            db.query_row("SELECT phase FROM team_watchdog_outbox", [], |r| r
                .get::<_, String>(0))
                .unwrap(),
            "queued"
        );
    }

    fn notification_fixture() -> (tempfile::TempDir, Arc<AppState>, TeamRecord) {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let team_id = Uuid::new_v4().to_string();
        let team = team(&team_id);
        insert_team(&state.store, &team).unwrap();
        for (session, role) in [(PRIMARY, "leader"), (DEPUTY, "acting_leader")] {
            insert_member(
                &state.store,
                &sample_member(&team_id, session, session, role, false, 0),
            )
            .unwrap();
            let info=serde_json::from_value(json!({"id":session,"projectId":"unused","title":"Fixture","agent":"shell","executable":"/bin/sh","args":[],"createdAt":1,"status":"running"})).unwrap();
            state.store.save_session(&info).unwrap();
            let rt = state.sessions.find(session).unwrap();
            *rt.queue.lock().unwrap() = Queue::reattach(state.store.clone(), session).unwrap();
            rt.attend(crate::sessions::Attendee {
                id: "attachment".into(),
                device: "device".into(),
                name: "Fixture".into(),
                agent: None,
                client: None,
                active: true,
                since: 1,
                page: Some(PAGE.into()),
                owner_key: Some(OWNER.into()),
            });
            rt.claim_control("attachment", true);
            state
                .sessions
                .live
                .lock()
                .unwrap()
                .insert(session.into(), rt);
        }
        (dir, state, team)
    }

    #[tokio::test]
    async fn frozen_sources_stay_durable_and_member_progress_is_batched_after_commit() {
        let (dir, state, team) = notification_fixture();
        let team_id = team.id.clone();
        let worker = sample_member(&team_id, "pending:worker", "成员", "member", false, 2);
        insert_member(&state.store, &worker).unwrap();
        let task = crate::teams::tests::task(&team_id, "progress", &worker.session_id, "running");
        insert_task(&state.store, &task).unwrap();
        let transfer = freeze_with(
            &state.sessions,
            &state.store,
            Req::make(&team_id, Direction::Outbound, "fixture", 0, None),
            auth(),
            |_, _| vec![],
        )
        .unwrap();
        for text in ["first progress", "second progress", "last progress"] {
            assert!(notice::queue_notice(
                &state.store,
                &team,
                &worker,
                notice::Notice::new(notice::NoticeKind::Turn, &worker, Some(&task)).summary(text)
            ));
        }
        let at = now();
        {
            let db = state.store.0.lock().unwrap();
            db.execute("INSERT INTO team_watchdog_incidents(id,team_id,task_id,attempt_id,kind,since,data) VALUES('watchdog-fixture',?1,?2,'attempt','notStarted',?3,?4)",params![team_id,task.id,at,json!({"id":"watchdog-fixture","taskId":task.id,"attemptId":"attempt","sessionId":worker.session_id,"kind":"notStarted","since":at,"lastProgressAt":null,"evidenceLevel":"unknown","deliveryState":"none","reason":"尚未确认成员已接手","actions":[],"approvalId":null,"replyKey":null}).to_string()]).unwrap();
            outbox::open(&db, &team_id, "watchdog-fixture", at).unwrap();
        }
        assert!(outbox::tick(&state, &team, at + 60_000).unwrap());
        verify::notify_handover_fixture(&state, dir.path(), &team_id, PRIMARY).unwrap();
        let _ = reviews::request(
            axum::extract::State(state.clone()),
            axum::extract::Path(team_id.clone()),
            None,
        )
        .await
        .unwrap();
        let axum::Json(sent) = send_message(
            axum::extract::State(state.clone()),
            axum::Extension(crate::storage::Credential {
                id: "device".into(),
                token_id: "device".into(),
                device: true,
            }),
            axum::extract::Path(team_id.clone()),
            axum::Json(SendMessageRequest {
                text: "team page duty".into(),
                target_session_id: None,
                page: Some(PAGE.into()),
                owner_key: Some(OWNER.into()),
            }),
        )
        .await
        .unwrap();
        assert_eq!(sent["queued"], true);
        {
            let db = state.store.0.lock().unwrap();
            let pending = staged(&db, &transfer).unwrap();
            assert_eq!(
                pending
                    .iter()
                    .filter_map(|item| item.team_notice.as_ref())
                    .filter(|n| n.payload["watchdog"] == true)
                    .count(),
                1
            );
            assert_eq!(
                pending
                    .iter()
                    .filter_map(|item| item.team_notice.as_ref())
                    .filter(|n| n.payload["directVerification"] == true)
                    .count(),
                1
            );
            assert_eq!(
                pending
                    .iter()
                    .filter_map(|item| item.team_notice.as_ref())
                    .filter(|n| n.payload["reviewRequestId"].is_string())
                    .count(),
                1
            );
            assert!(pending.iter().any(|item| item.text == "team page duty"));
            assert_eq!(
                db.query_row(
                    "SELECT COUNT(*) FROM team_leader_notice_buffer WHERE team_id=?1",
                    [&team_id],
                    |r| r.get::<_, u32>(0)
                )
                .unwrap(),
                1
            );
        }
        assert!(state.store.session_queue(PRIMARY).unwrap().is_empty());
        assert!(state.store.session_queue(DEPUTY).unwrap().is_empty());
        finish(
            &state.sessions,
            &state.store,
            &transfer.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        let deputy = state.sessions.live_runtime(DEPUTY).unwrap();
        let ids = deputy
            .queue
            .lock()
            .unwrap()
            .items()
            .iter()
            .map(|item| item.id.clone())
            .collect::<Vec<_>>();
        for id in ids {
            deputy.queue.lock().unwrap().finish(&id, None).unwrap();
        }
        assert!(notice::deliver_pending(&state.sessions, &state.store, &team_id).unwrap());
        let items = state.store.session_queue(DEPUTY).unwrap();
        assert_eq!(items.len(), 1);
        assert!(items[0].text.contains("last progress"));
        assert!(!items[0].text.contains("first progress"));
        assert_eq!(
            state
                .store
                .0
                .lock()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM team_leader_notice_buffer WHERE team_id=?1",
                    [&team_id],
                    |r| r.get::<_, u32>(0)
                )
                .unwrap(),
            0
        );
        notice::clear_notice_memory(&team_id);
    }

    #[test]
    fn cancelled_task_progress_does_not_reappear_after_handover() {
        let (_dir, state, team) = notification_fixture();
        let member = sample_member(&team.id, "pending:worker", "成员", "member", false, 2);
        insert_member(&state.store, &member).unwrap();
        let task = crate::teams::tests::task(&team.id, "cancelled", &member.session_id, "running");
        insert_task(&state.store, &task).unwrap();
        let transfer = freeze_with(
            &state.sessions,
            &state.store,
            Req::make(&team.id, Direction::Outbound, "out", 0, None),
            auth(),
            |_, _| vec![],
        )
        .unwrap();
        assert!(notice::queue_notice(
            &state.store,
            &team,
            &member,
            Notice::new(NoticeKind::Turn, &member, Some(&task)).summary("stale cancelled progress")
        ));
        // 同任務的額度提示保留，但不能再附著已取消任務。
        assert!(notice::queue_notice(
            &state.store,
            &team,
            &member,
            Notice::new(NoticeKind::QuotaExhausted, &member, Some(&task))
        ));
        cancel_team_task(&state, &team.id, &task.id, None)
            .unwrap()
            .unwrap();
        finish(
            &state.sessions,
            &state.store,
            &transfer.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        assert!(notice::deliver_pending(&state.sessions, &state.store, &team.id).unwrap());
        let queue = state.store.session_queue(DEPUTY).unwrap();
        assert!(!queue
            .iter()
            .any(|item| item.text.contains("stale cancelled progress")));
        let entries = queue
            .iter()
            .filter_map(|item| item.team_notice.as_ref())
            .flat_map(|notice| notice.payload["entries"].as_array().into_iter().flatten())
            .collect::<Vec<_>>();
        assert!(entries.iter().all(|entry| entry["kind"] != "turn"));
        assert!(entries
            .iter()
            .any(|entry| entry["kind"] == "quota_exhausted" && entry["taskId"].is_null()));
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn a_role_edit_discards_the_previous_persisted_notice() {
        let (_dir, state, team) = notification_fixture();
        let member = sample_member(&team.id, "pending:worker", "成员", "member", false, 2);
        insert_member(&state.store, &member).unwrap();
        let transfer = freeze_with(
            &state.sessions,
            &state.store,
            Req::make(&team.id, Direction::Outbound, "out", 0, None),
            auth(),
            |_, _| vec![],
        )
        .unwrap();
        assert!(notice::queue_notice(
            &state.store,
            &team,
            &member,
            Notice::role_updated(&member, "old instructions")
        ));
        finish(
            &state.sessions,
            &state.store,
            &transfer.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        let deputy = load_members(&state.store, &team.id)
            .unwrap()
            .into_iter()
            .find(|m| m.session_id == DEPUTY)
            .unwrap();
        ipc_role(
            &state.store,
            &team,
            &deputy,
            &json!({"to":member.session_id,"prompt":"new instructions"}),
        )
        .unwrap();
        assert!(!notice::deliver_pending(&state.sessions, &state.store, &team.id).unwrap());
        assert!(state.store.session_queue(DEPUTY).unwrap().is_empty());
        assert_eq!(
            load_members(&state.store, &team.id)
                .unwrap()
                .into_iter()
                .find(|m| m.session_id == member.session_id)
                .unwrap()
                .role_prompt
                .as_deref(),
            Some("new instructions")
        );
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn discarding_a_verification_result_clears_its_persisted_notice() {
        let (_dir, state, team) = notification_fixture();
        let member = sample_member(&team.id, "pending:worker", "成员", "member", false, 2);
        insert_member(&state.store, &member).unwrap();
        let transfer = freeze_with(
            &state.sessions,
            &state.store,
            Req::make(&team.id, Direction::Outbound, "out", 0, None),
            auth(),
            |_, _| vec![],
        )
        .unwrap();
        for job in ["old-job", "keep-job"] {
            assert!(notice::queue_notice(
                &state.store,
                &team,
                &member,
                Notice::verification(&member, job, job, None)
            ));
        }
        verify::discard_leader_notice(&state.store, &team.id, "old-job").unwrap();
        finish(
            &state.sessions,
            &state.store,
            &transfer.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        assert!(notice::deliver_pending(&state.sessions, &state.store, &team.id).unwrap());
        let queue = state.store.session_queue(DEPUTY).unwrap();
        assert!(queue.iter().any(|item| item.text.contains("keep-job")));
        assert!(!queue.iter().any(|item| item.text.contains("old-job")));
        notice::clear_notice_memory(&team.id);
    }

    #[test]
    fn checking_idle_does_not_freeze_or_consume_the_request() {
        let fixture = Fixture::new();
        let request = || Req::make(&fixture.team_id, Direction::Outbound, "idle", 0, None);
        assert_codes(
            check_idle(&fixture.sessions, &fixture.store, request(), auth()).unwrap_err(),
            &["unknown"],
        );
        let runtime = fixture.sessions.live_runtime(PRIMARY).unwrap();
        let ticket = runtime.handover_ticket();
        let run = || {
            freeze_transaction(
                &fixture.sessions,
                &fixture.store,
                request(),
                auth(),
                |_, _| vec![],
                None::<fn(&Connection, &Transfer) -> Result<()>>,
            )
        };
        assert!(run().unwrap().is_none());
        assert!(recover(&fixture.store).unwrap().is_empty());
        assert!(runtime.require_handover_input(ticket).is_ok());
        fixture.add(PRIMARY, &["queued after precheck"], false);
        let accepted = fixture
            .freeze(Direction::Outbound, "idle", 0, None, CliState::Idle)
            .unwrap();
        assert_eq!(accepted.state, "frozen");
    }

    fn activate(fixture: &Fixture) -> Transfer {
        let transfer = fixture
            .freeze(Direction::Outbound, "away", 0, None, CliState::Idle)
            .unwrap();
        finish(
            &fixture.sessions,
            &fixture.store,
            &transfer.id,
            Resolution::Commit { target: DEPUTY },
            None,
            |_, _| Ok(()),
        )
        .unwrap();
        transfer
    }

    #[test]
    fn queued_assignments_keep_their_assignee_and_attempt_across_handover() {
        let fixture = Fixture::new();
        let runtime = fixture.sessions.live_runtime(PRIMARY).unwrap();
        let route = fixture.route();
        let id = runtime
            .queue
            .lock()
            .unwrap()
            .push_group_with(
                &["task prompt".into()],
                1,
                crate::queue::TeamKind::Task,
                None,
                false,
                |_, _| Ok(()),
            )
            .unwrap()[0]
            .id
            .clone();
        // 舊版看守製造的任務帶職務路由。
        let mut queue = runtime.queue.lock().unwrap();
        let mut items = queue.items().to_vec();
        items[0].leader_route = Some(route);
        fixture.store.save_queue(PRIMARY, &items).unwrap();
        queue.handover_committed(items, false);
        drop(queue);
        let task =
            crate::teams::tests::task(&fixture.team_id, "pending-original", PRIMARY, "pending");
        insert_task(&fixture.store, &task).unwrap();
        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_tasks SET queue_id=?1 WHERE id=?2",
                params![id, task.id],
            )
            .unwrap();
        fixture.store.0.lock().unwrap().execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at) VALUES('attempt',?1,?2,?3,?4,'assign','hash',1)",params![fixture.team_id,task.id,PRIMARY,id]).unwrap();
        let transfer = activate(&fixture);
        let db = fixture.store.0.lock().unwrap();
        assert!(original_message_ids(&db, &transfer).unwrap().is_empty());
        assert_eq!(
            db.query_row(
                "SELECT assignee_session_id FROM team_tasks WHERE id=?1",
                [&task.id],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            PRIMARY
        );
        assert_eq!(
            db.query_row(
                "SELECT session_id,write_state,queue_id FROM team_task_attempts WHERE id='attempt'",
                [],
                |r| Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?
                ))
            )
            .unwrap(),
            (PRIMARY.into(), "queued".into(), id.clone())
        );
        drop(db);
        let item = fixture.store.session_queue(PRIMARY).unwrap().pop().unwrap();
        assert_eq!(item.id, id);
        assert!(item
            .leader_route
            .unwrap()
            .require_delivery(&fixture.store.0.lock().unwrap(), PRIMARY)
            .is_ok());
        assert!(fixture.store.session_queue(DEPUTY).unwrap().is_empty());
    }

    #[test]
    fn archiving_withdraws_held_items_and_unfreezes_but_keeps_personal_messages() {
        for frozen in [true, false] {
            let fixture = Fixture::new();
            let transfer = if frozen {
                fixture.add(PRIMARY, &["duty"], false);
                fixture.add(PRIMARY, &["personal"], true);
                fixture
                    .freeze(Direction::Outbound, "away", 0, None, CliState::Idle)
                    .unwrap()
            } else {
                let transfer = activate(&fixture);
                fixture.add(DEPUTY, &["duty"], false);
                fixture.add(DEPUTY, &["personal"], true);
                transfer
            };
            let source = if frozen { PRIMARY } else { DEPUTY };
            archive(&fixture.sessions, &fixture.store, &fixture.team_id, |db| {
                db.execute(
                    "UPDATE teams SET status='archived' WHERE id=?1",
                    [&fixture.team_id],
                )?;
                Ok(())
            })
            .unwrap();
            assert!(!fixture
                .sessions
                .live_runtime(source)
                .unwrap()
                .queue
                .lock()
                .unwrap()
                .input_frozen());
            assert!(recover(&fixture.store).unwrap().is_empty());
            let items = fixture.store.session_queue(source).unwrap();
            assert_eq!(items.len(), 1);
            assert_eq!(items[0].text, "personal");
            let db = fixture.store.0.lock().unwrap();
            assert!(items[0]
                .leader_route
                .as_ref()
                .unwrap()
                .require_delivery(&db, source)
                .is_ok());
            if frozen {
                assert_eq!(
                    by_id(&db, &transfer.id).unwrap().unwrap().state,
                    "withdrawn"
                );
                assert_eq!(
                    db.query_row(
                        "SELECT state FROM team_leader_transfer_items WHERE operation_id=?1",
                        [&transfer.id],
                        |r| r.get::<_, String>(0)
                    )
                    .unwrap(),
                    "withdrawn"
                );
            }
        }
    }

    #[test]
    fn failed_return_keeps_deputy_and_releases_offline_rollback_only_after_restore() {
        for offline in [false, true] {
            let fixture = Fixture::new();
            let away = activate(&fixture);
            let original = fixture.add(DEPUTY, &["still on deputy"], false);
            let back = fixture
                .freeze(Direction::Inbound, "return", 1, Some(&away), CliState::Idle)
                .unwrap();
            let runtime = fixture.sessions.live_runtime(DEPUTY).unwrap();
            if offline {
                fixture.sessions.live.lock().unwrap().remove(DEPUTY);
            }
            let rollback = || Resolution::Rollback {
                error_code: "fixture",
            };
            let outcome = finish(
                &fixture.sessions,
                &fixture.store,
                &back.id,
                rollback(),
                None,
                |_, _| unreachable!(),
            )
            .unwrap();
            assert!(load(&fixture.store, &fixture.team_id)
                .unwrap()
                .is_effective(DEPUTY));
            if offline {
                assert_eq!(outcome.state, "rollbackPending");
                assert_eq!(recover(&fixture.store).unwrap(), [outcome]);
                assert!(fixture.store.session_queue(DEPUTY).unwrap().is_empty());
                let restored = Uuid::new_v4().to_string();
                let mut info = fixture.store.session(DEPUTY).unwrap();
                info.id = restored.clone();
                info.replaces = Some(DEPUTY.into());
                fixture.store.save_session(&info).unwrap();
                replace_member_session(&fixture.store, &fixture.team_id, DEPUTY, &restored)
                    .unwrap();
                fixture.reattach_fixture(&restored);
                finish(
                    &fixture.sessions,
                    &fixture.store,
                    &back.id,
                    rollback(),
                    Some(&restored),
                    |_, _| unreachable!(),
                )
                .unwrap();
                assert_eq!(
                    fixture.store.session_queue(&restored).unwrap()[0].id,
                    original[0]
                );
                assert!(fixture.store.session_queue(DEPUTY).unwrap().is_empty());
            } else {
                assert_eq!(outcome.state, "rolledBack");
                assert_eq!(
                    fixture.store.session_queue(DEPUTY).unwrap()[0].id,
                    original[0]
                );
                assert!(!runtime.queue.lock().unwrap().input_frozen());
            }
            assert!(recover(&fixture.store).unwrap().is_empty());
        }
    }

    #[test]
    fn finishing_a_handover_defers_overflow_without_splitting_groups() {
        let fixture = Fixture::new();
        let pair = fixture.add(PRIMARY, &["first", "second"], false);
        let deputy = fixture.sessions.live_runtime(DEPUTY).unwrap();
        for index in 0..crate::queue::LIMIT - 1 {
            deputy
                .queue
                .lock()
                .unwrap()
                .push(&format!("user-{index}"), 1)
                .unwrap();
        }
        activate(&fixture);
        assert_eq!(
            fixture.store.session_queue(DEPUTY).unwrap().len(),
            crate::queue::LIMIT - 1
        );
        let item = deputy.queue.lock().unwrap().items()[0].id.clone();
        deputy.queue.lock().unwrap().remove(&item).unwrap();
        refill(&fixture.sessions, &fixture.store, &fixture.team_id).unwrap();
        let items = fixture.store.session_queue(DEPUTY).unwrap();
        assert_eq!(items.len(), crate::queue::LIMIT);
        assert_eq!(
            items[items.len() - 2..]
                .iter()
                .map(|item| item.id.as_str())
                .collect::<Vec<_>>(),
            pair.iter().map(String::as_str).collect::<Vec<_>>()
        );
    }

    #[test]
    fn an_unknown_or_unclaimed_leader_cannot_freeze() {
        let fixture = Fixture::new();
        assert_codes(
            freeze(
                &fixture.sessions,
                &fixture.store,
                Req::make(&fixture.team_id, Direction::Outbound, "unknown", 0, None),
                auth(),
            )
            .unwrap_err(),
            &["unknown"],
        );
        let error = freeze_with(
            &fixture.sessions,
            &fixture.store,
            Req::make(&fixture.team_id, Direction::Outbound, "unclaimed", 0, None),
            Control::Device(LeaderInputAuth {
                credential_id: "other",
                page: Some(PAGE),
                owner_key: Some(OWNER),
                freshly_woken: false,
            }),
            |_, _| vec![],
        )
        .unwrap_err();
        assert_eq!(failure(&error).code, "control_required");
        assert!(recover(&fixture.store).unwrap().is_empty());
    }
}
