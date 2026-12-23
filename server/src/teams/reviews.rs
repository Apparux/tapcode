//! 團隊工作評價與私人反思訪談。只有使用者可要求成員評價統籌或把所選評語送給受訪者。

use super::*;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Review {
    id: String,
    team_id: String,
    member_session_id: String,
    reviewer_session_id: String,
    reviewer_name: Option<String>,
    target_role: String,
    term_id: Option<String>,
    score: u8,
    comment: String,
    created_at: u64,
    request_id: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LatestReview {
    reviewer_name: Option<String>,
    reviewer_session_id: String,
    pub(super) score: u8,
    comment: String,
    created_at: u64,
}

/// 未決評價請求的有效視窗（2 小時）：超過此時間仍未提交的舊請求不再視為等待中，避免統籌忽略或重啟後永久卡住。
pub(super) const PENDING_REVIEW_TTL_MS: u64 = 2 * 60 * 60 * 1000;
const REAL_EPOCH_FLOOR_MS: u64 = 1_000_000_000_000;

fn request_still_active(requested_at: u64, latest_review_at: Option<u64>, current_ms: u64) -> bool {
    if latest_review_at.is_some_and(|reviewed_at| reviewed_at >= requested_at) {
        return false;
    }
    if requested_at >= REAL_EPOCH_FLOOR_MS && current_ms >= REAL_EPOCH_FLOOR_MS {
        return current_ms.saturating_sub(requested_at) <= PENDING_REVIEW_TTL_MS;
    }
    true
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LeaderSeat {
    session_id: String,
    display_name: String,
    role: String,
    term_id: Option<String>,
    active_duty: bool,
    ended_at: Option<u64>,
}

pub(super) fn leader_seats(
    db: &Connection,
    team: &str,
    duty: &leadership::View,
) -> Result<Vec<LeaderSeat>> {
    // 任期保存當時的實際署名。已卸任的代理重新喚醒後，用同席接替紀錄尋回其任期。
    let mut q=db.prepare("SELECT m.session_id,m.display_name,m.role,t.term_id,t.ended_at
        FROM team_members m LEFT JOIN team_leader_terms t ON m.role='acting_leader' AND t.team_id=m.team_id
        AND t.term_id=(SELECT l.term_id FROM team_leader_terms l WHERE l.team_id=m.team_id AND
          (l.deputy_session_id=m.session_id OR l.deputy_session_id IN
            (SELECT previous_id FROM team_review_session_aliases WHERE team_id=m.team_id AND current_id=m.session_id))
          ORDER BY l.created_at DESC,l.rowid DESC LIMIT 1)
        WHERE m.team_id=?1 AND m.role IN ('leader','acting_leader') ORDER BY m.sort_order,m.rowid")?;
    let rows = q.query_map([team], |r| {
        let sid: String = r.get(0)?;
        Ok(LeaderSeat {
            active_duty: duty.is_effective(&sid),
            session_id: sid,
            display_name: r.get(1)?,
            role: r.get(2)?,
            term_id: r.get(3)?,
            ended_at: r.get(4)?,
        })
    })?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct PendingLeaderReview {
    target_session_id: String,
    target_name: String,
    target_role: String,
    term_id: Option<String>,
    request_id: String,
    requested_at: u64,
}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberReviews {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pending_leader_reviews: Vec<PendingLeaderReview>,
    pub(super) latest_review: Option<LatestReview>,
    average_score: Option<f64>,
    review_count: u64,
    pub(super) pending_review: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) pending_review_at: Option<u64>,
}

pub(super) fn member_summaries(
    store: &Store,
    team_id: &str,
) -> Result<HashMap<String, MemberReviews>> {
    let current = now();
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare_cached(
        "SELECT r.member_session_id, r.score, r.comment, r.created_at, s.average, s.count,COALESCE(r.reviewer_name,author.display_name),r.reviewer_session_id
         FROM (SELECT MAX(r.rowid) AS latest, AVG(r.score) AS average, COUNT(*) AS count
               FROM team_reviews r JOIN team_members target ON target.team_id=r.team_id AND target.session_id=r.member_session_id
               WHERE r.team_id=?1 AND COALESCE(r.target_role,'member')=CASE WHEN target.role IN ('leader','acting_leader') THEN target.role ELSE 'member' END GROUP BY r.member_session_id) s
         JOIN team_reviews r ON r.rowid = s.latest LEFT JOIN team_members author ON author.team_id=r.team_id AND author.session_id=r.reviewer_session_id",
    )?;
    let mut summaries: HashMap<String, MemberReviews> = stmt
        .query_map([team_id], |row| {
            Ok((
                row.get(0)?,
                MemberReviews {
                    latest_review: Some(LatestReview {
                        reviewer_name: row.get(6)?,
                        reviewer_session_id: row.get(7)?,
                        score: row.get(1)?,
                        comment: row.get(2)?,
                        created_at: row.get(3)?,
                    }),
                    average_score: row.get(4)?,
                    review_count: row.get(5)?,
                    pending_leader_reviews: Vec::new(),
                    pending_review: false,
                    pending_review_at: None,
                },
            ))
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut pending_stmt = conn.prepare_cached(
        "SELECT member_session_id, created_at FROM team_review_requests WHERE team_id = ?1",
    )?;
    let pending_rows: Vec<(String, u64)> = pending_stmt
        .query_map([team_id], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (sid, requested_at) in pending_rows {
        let latest_at = summaries
            .get(&sid)
            .and_then(|s| s.latest_review.as_ref())
            .map(|r| r.created_at);
        if request_still_active(requested_at, latest_at, current) {
            let entry = summaries.entry(sid).or_default();
            entry.pending_review = true;
            entry.pending_review_at = Some(requested_at);
        }
    }
    let mut stmt=conn.prepare("SELECT p.reviewer_session_id,p.target_session_id,m.display_name,p.target_role,p.term_id,p.request_id,p.created_at
      FROM team_leader_review_requests p JOIN team_members m ON m.team_id=p.team_id AND m.session_id=p.target_session_id
      WHERE p.team_id=?1 AND p.created_at>=?2 ORDER BY p.created_at,p.rowid")?;
    let pending = stmt.query_map(
        params![team_id, current.saturating_sub(PENDING_REVIEW_TTL_MS)],
        |r| {
            Ok((
                r.get::<_, String>(0)?,
                PendingLeaderReview {
                    target_session_id: r.get(1)?,
                    target_name: r.get(2)?,
                    target_role: r.get(3)?,
                    term_id: r.get(4)?,
                    request_id: r.get(5)?,
                    requested_at: r.get(6)?,
                },
            ))
        },
    )?;
    for row in pending {
        let (reviewer, request) = row?;
        let target = summaries
            .entry(request.target_session_id.clone())
            .or_default();
        target.pending_review = true;
        target.pending_review_at = Some(request.requested_at);
        summaries
            .entry(reviewer)
            .or_default()
            .pending_leader_reviews
            .push(request);
    }
    Ok(summaries)
}

pub(super) fn status_summary(summary: &TeamSummary, leader: bool) -> Result<Value> {
    let mut summary = serde_json::to_value(summary)?;
    for member in summary["members"].as_array_mut().into_iter().flatten() {
        if let Some(fields) = member.as_object_mut() {
            fields.remove("pendingLeaderReviews");
        }
        let seat = member["leadershipSeat"].is_string()
            || member["leadershipSeatArchived"] == true
            || member["isEffectiveLeader"] == true
            || member["role"] == "leader"
            || member["role"] == "acting_leader";
        if leader && !seat {
            if let Some(latest) = member["latestReview"].as_object_mut() {
                latest.remove("comment");
            }
        } else if let Some(member) = member.as_object_mut() {
            for key in [
                "latestReview",
                "averageScore",
                "reviewCount",
                "pendingReview",
                "pendingReviewAt",
            ] {
                member.remove(key);
            }
        }
    }
    Ok(summary)
}

#[derive(Deserialize)]
pub(super) struct ListQuery {
    member: Option<String>,
}

pub(super) async fn list(
    State(state): State<Arc<AppState>>,
    Path(team_id): Path<String>,
    Query(query): Query<ListQuery>,
) -> ApiResult<Json<Value>> {
    let history = blocking(move || read_history(&state.store, &team_id, query.member.as_deref()))
        .await?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(history))
}

fn read_history(store: &Store, team: &str, member: Option<&str>) -> Result<Option<Value>> {
    if load_team(store, team)?.is_none() {
        return Ok(None);
    }
    let db = store.0.lock().unwrap();
    let current = member
        .map(|sid| current_review_seat(&db, team, sid))
        .transpose()?;
    let member = current.as_deref();
    let reviews = read_reviews(&db, team, member)?;
    let mut stmt=db.prepare("SELECT id,target_session_id,target_role,review_ids_json,question,status,reply_text,created_at,replied_at
        FROM team_review_interviews WHERE team_id=?1 AND (?2 IS NULL OR target_session_id=?2) ORDER BY rowid DESC")?;
    let mut rows = stmt.query(params![team, member])?;
    let mut interviews = Vec::new();
    while let Some(r) = rows.next()? {
        let ids: Vec<String> = serde_json::from_str(&r.get::<_, String>(3)?)?;
        interviews.push(json!({
            "id":r.get::<_,String>(0)?, "targetSessionId":r.get::<_,String>(1)?, "targetRole":r.get::<_,String>(2)?,
            "reviewIds":ids, "question":r.get::<_,Option<String>>(4)?, "status":r.get::<_,String>(5)?,
            "replyText":r.get::<_,Option<String>>(6)?, "createdAt":r.get::<_,u64>(7)?, "repliedAt":r.get::<_,Option<u64>>(8)?
        }));
    }
    Ok(Some(json!({"reviews":reviews,"interviews":interviews})))
}

fn read_reviews(db: &Connection, team: &str, member: Option<&str>) -> Result<Vec<Review>> {
    let sql=format!("{REVIEW_FIELDS} WHERE r.team_id=?1 AND (?2 IS NULL OR r.member_session_id=?2) ORDER BY r.rowid DESC");
    let mut q = db.prepare(&sql)?;
    let rows = q.query_map(params![team, member], review_row)?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

const REVIEW_FIELDS:&str="SELECT r.id,r.team_id,r.member_session_id,r.reviewer_session_id,r.score,r.comment,
    r.created_at,r.request_id,COALESCE(r.reviewer_name,m.display_name),COALESCE(r.target_role,'member'),r.term_id
    FROM team_reviews r LEFT JOIN team_members m ON m.team_id=r.team_id AND m.session_id=r.reviewer_session_id";

fn review_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<Review> {
    Ok(Review {
        id: r.get(0)?,
        team_id: r.get(1)?,
        member_session_id: r.get(2)?,
        reviewer_session_id: r.get(3)?,
        score: r.get(4)?,
        comment: r.get(5)?,
        created_at: r.get(6)?,
        request_id: r.get(7)?,
        reviewer_name: r.get(8)?,
        target_role: r.get(9)?,
        term_id: r.get(10)?,
    })
}

#[derive(Default, Deserialize)]
pub(super) struct RequestBody {
    members: Option<Vec<String>>,
}

#[derive(Default, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct RequestResult {
    request_id: Option<String>,
    requested_members: Vec<String>,
    pending_members: Vec<String>,
}

/// 選定本次要排入的成員；成員維持團隊清單的順序，重複的 ID 只算一次。
fn select_members<'a>(
    store: &Store,
    team_id: &str,
    members: &'a [TeamMemberRecord],
    selected: Option<&[String]>,
) -> Result<(Vec<&'a TeamMemberRecord>, Vec<String>)> {
    if let Some(ids) = selected {
        for id in ids {
            let member = members
                .iter()
                .find(|member| &member.session_id == id)
                .context("成员不在团队中")?;
            if leadership::is_leadership_seat(&member.role) {
                bail!("不能评价统筹本人");
            }
        }
    }
    let current = now();
    let conn = store.0.lock().unwrap();
    let raw_pending: Vec<(String, u64, Option<u64>)> = conn
        .prepare_cached(
            "SELECT q.member_session_id, q.created_at,
                    (SELECT MAX(r.created_at) FROM team_reviews r
                     WHERE r.team_id = q.team_id AND r.member_session_id = q.member_session_id)
             FROM team_review_requests q WHERE q.team_id = ?1",
        )?
        .query_map([team_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let mut pending = HashSet::new();
    for (sid, requested_at, latest_at) in raw_pending {
        if request_still_active(requested_at, latest_at, current) {
            pending.insert(sid);
        } else {
            conn.execute(
                "DELETE FROM team_review_requests WHERE team_id = ?1 AND member_session_id = ?2",
                params![team_id, sid],
            )?;
        }
    }
    let mut open = Vec::new();
    let mut skipped = Vec::new();
    for member in members.iter().filter(|member| {
        !leadership::is_leadership_seat(&member.role)
            && selected.is_none_or(|ids| ids.contains(&member.session_id))
    }) {
        if pending.contains(&member.session_id) {
            skipped.push(member.session_id.clone());
        } else {
            open.push(member);
        }
    }
    Ok((open, skipped))
}

pub(super) async fn request(
    State(state): State<Arc<AppState>>,
    Path(team_id): Path<String>,
    body: Option<Json<RequestBody>>,
) -> ApiResult<Json<RequestResult>> {
    let req = body.map(|Json(body)| body).unwrap_or_default();
    let result = blocking(move || -> Result<Option<RequestResult>> {
        let store = &state.store;
        let locks = team_locks(&team_id);
        let _slow = hold(&locks.slow);
        let Some(team) = load_team(store, &team_id)? else {
            return Ok(None);
        };
        if team.status == "archived" {
            bail!("团队已归档，不能请求评价");
        }
        let mut members = load_members(store, &team_id)?;
        let selected = req.members.as_deref();
        {
            let _write = hold(&locks.write);
            let (open, pending_members) = select_members(store, &team_id, &members, selected)?;
            if open.is_empty() {
                return Ok(Some(RequestResult { pending_members, ..Default::default() }));
            }
        }
        let duty = leadership::load(store, &team_id)?;
        let (leader,route) = if let Some(route)=duty.route(&team_id) {
            let index=members.iter().position(|m|m.session_id==route.session_id).context("团队没有当值统筹")?;
            let (leader,_)=ensure_member_running(&state.sessions,store,&team,&mut members[index]).context("未能启动统筹会话")?;
            (leader,Some(route))
        } else {
            let transfer=leadership::handover::frozen(&store.0.lock().unwrap(),&team_id)?.context("团队没有当值统筹")?;
            (transfer.source,None)
        };
        let _write = hold(&locks.write);
        let route = route.map(|route|route.after_wake(&store.0.lock().unwrap(),&leader)).transpose()?;
        // 喚醒統籌期間原有成員可能已移除，或自發評價剛完成，重新取快照。
        let members = load_members(store, &team_id)?;
        let leader_member = members.iter().find(|m| m.session_id == leader).context("团队没有统筹")?;
        let (open, pending_members) = select_members(store, &team_id, &members, selected)?;
        if open.is_empty() {
            return Ok(Some(RequestResult { pending_members, ..Default::default() }));
        }
        let request_id = Uuid::new_v4().to_string();
        let requested_members: Vec<_> = open.iter().map(|m| m.session_id.clone()).collect();
        let shell = shell_of(&state.sessions, &leader);
        let command = command_base(&state.sessions, shell);
        let groups = collect_review_tasks(store, &team_id, &open)?;
        let instruction = review_instruction(&command, shell, &request_id);
        let briefing = route
            .as_ref()
            .and_then(|_| briefing_for_meta(&state.sessions, store, &team, &members, leader_member));
        let at = now();
        let write = |conn: &rusqlite::Connection, _: &[crate::queue::Queued]| -> Result<()> {
            for member in &requested_members {
                conn.execute(
                    "INSERT INTO team_review_requests (team_id, member_session_id, request_id, created_at) VALUES (?1, ?2, ?3, ?4)",
                    params![team_id, member, request_id, at],
                )?;
            }
            if route.is_some() { write_briefed(conn, &team_id, &leader, Some(at))?; }
            insert_event(conn, &team_id, "system", Some(&leader), None, json!({
                "text": "已请求统筹评价成员", "reviewRequestId": request_id, "members": requested_members, "markdown": true,
            }))?;
            Ok(())
        };
        let origin = crate::queue::QueueOrigin::Team { kind: crate::queue::TeamKind::Notice };
        if let Some(route) = route.as_ref() {
            let runtime = running_runtime(&state.sessions, &leader).context("统筹会话未在运行，未能发送评价请求")?;
            {
                let mut queue = runtime.queue.lock().unwrap();
                enqueue_review_for_leader(
                    &mut queue,
                    &team_id,
                    &requested_members,
                    &groups,
                    &instruction,
                    &request_id,
                    briefing.as_ref(),
                    at,
                    origin,
                    route,
                    write,
                )?;
            }
            runtime.touch();
        } else {
            let (parts, origins, entries) = assemble_review_parts(
                &groups,
                &instruction,
                &request_id,
                None,
                REVIEW_MAX_PARTS,
            );
            let payload = json!({
                "text": "已通知统筹评价成员", "notice": true, "markdown": true, "withMessage": false,
                "reviewRequestId": request_id, "members": requested_members, "entries": entries,
            });
            let notice = Some((
                parts.len() - 1,
                crate::queue::TeamNoticeDelivery { team_id: team_id.clone(), payload },
            ));
            let mut db = store.0.lock().unwrap();
            let tx = db.transaction()?;
            let transfer = leadership::handover::frozen(&tx, &team_id)?.context("交接状态已变化")?;
            leadership::handover::enqueue_with_origins(&tx, &transfer, &parts, at, origin, notice, Some(&origins), write)
                .map_err(|err| map_review_queue_error(err, None))?;
            tx.commit()?;
        }
        state.sessions.changed.notify_waiters();
        bump_revision();
        Ok(Some(RequestResult { request_id: Some(request_id), requested_members, pending_members }))
    })
    .await?
    .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "团队不存在".into()))?;
    Ok(Json(result))
}

/// 請求評價時每位成員預設最多列出的最近任務數。
const REVIEW_MAX_TASKS_PER_MEMBER: usize = 20;
/// 請求評價的結論摘錄上限（字元數）。
const REVIEW_CONCLUSION_EXCERPT_CHARS: usize = 80;
/// 整則評價請求（含必要時的統籌說明前言）預設最多切成的分段數。
const REVIEW_MAX_PARTS: usize = 3;
/// 超過目標段數時逐步縮減每位成員列出的任務上限，直到控制在目標段數以內。
const REVIEW_TASK_LIMIT_STEPS: &[usize] =
    &[REVIEW_MAX_TASKS_PER_MEMBER, 15, 10, 8, 6, 5, 3, 2, 1, 0];

fn map_review_queue_error(err: anyhow::Error, existing: Option<usize>) -> anyhow::Error {
    if err.to_string().contains("最多排队") {
        match existing {
            Some(count) if count > 0 => {
                anyhow::anyhow!("统筹尚有 {count} 条消息待发送，请稍后再请求评价")
            }
            _ => anyhow::anyhow!("统筹的待发送消息已满，请稍后再请求评价"),
        }
    } else {
        err
    }
}

/// 個別成員的報告才算成員的結論。轉派事件保留離任時的狀態與時間，避免評價只看到現在的負責人。
#[derive(Default)]
struct TaskContext {
    retries: usize,
    reassignments: usize,
    previous: HashMap<String, Assignment>,
    conclusions: HashMap<String, (u64, String)>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Assignment {
    session_id: String,
    status: String,
    delivered_at: Option<u64>,
    finished_at: Option<u64>,
    #[serde(skip)]
    moved_at: u64,
}

fn task_context(store: &Store, team_id: &str) -> Result<HashMap<String, TaskContext>> {
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare(
        "SELECT task_id, session_id, created_at, kind,
                json_extract(payload_json, '$.taskAction'),
                json_extract(payload_json, '$.previousAssignment'),
                substr(ltrim(replace(COALESCE(NULLIF(json_extract(payload_json, '$.text'), ''), json_extract(payload_json, '$.summary')), char(13)||char(10), char(10)), char(10)), 1, 201)
         FROM team_events WHERE team_id = ?1 AND task_id IS NOT NULL
           AND kind IN ('system', 'member_update', 'task_done', 'task_blocked', 'recovery')
         ORDER BY seq ASC",
    )?;
    let mut rows = stmt.query([team_id])?;
    let mut result = HashMap::<String, TaskContext>::new();
    while let Some(row) = rows.next()? {
        let kind: String = row.get(3)?;
        let text: Option<String> = row.get(6)?;
        let text = text.as_deref().unwrap_or_default();
        let context = result.entry(row.get(0)?).or_default();
        let at = row.get(2)?;
        if kind == "system" {
            let action: Option<String> = row.get(4)?;
            // 舊版同樣有系統事件，但只有固定格式的文字，仍可計算這兩種操作的次數。
            match action.as_deref() {
                Some("retry") => context.retries += 1,
                Some("reassign") => context.reassignments += 1,
                _ if text.starts_with("已重试任务 ") => context.retries += 1,
                _ if text.starts_with("已将任务 ") && text.contains(" 转派给「") => {
                    context.reassignments += 1
                }
                _ => {}
            }
            if let Some(raw) = row.get::<_, Option<String>>(5)? {
                let mut previous: Assignment = serde_json::from_str(&raw)?;
                previous.moved_at = at;
                context
                    .previous
                    .insert(previous.session_id.clone(), previous);
            }
        } else if !text.is_empty() && !(kind == "member_update" && text.starts_with("已将任务 "))
        {
            if let Some(session) = row.get::<_, Option<String>>(1)? {
                context.conclusions.insert(
                    session,
                    (
                        at,
                        notice_markdown::excerpt(text, REVIEW_CONCLUSION_EXCERPT_CHARS),
                    ),
                );
            }
        }
    }
    Ok(result)
}

fn timestamp(at: Option<u64>) -> String {
    at.and_then(|at| i64::try_from(at).ok())
        .and_then(|at| jiff::Timestamp::from_millisecond(at).ok())
        .map(|at| at.to_string())
        .unwrap_or_else(|| "—".to_owned())
}

/// 時間精簡到分鐘並標明 UTC（`YYYY-MM-DD HH:MM UTC`）；結束與送達同日省去重複日期與時區標記。
fn format_time_pair(delivered: Option<u64>, finished: Option<u64>) -> (String, String) {
    let to_zoned = |at: Option<u64>| {
        at.and_then(|ms| i64::try_from(ms).ok())
            .and_then(|ms| jiff::Timestamp::from_millisecond(ms).ok())
            .map(|ts| ts.to_zoned(jiff::tz::TimeZone::UTC))
    };
    let full = |dt: &jiff::Zoned| {
        format!(
            "{:04}-{:02}-{:02} {:02}:{:02} UTC",
            dt.year(),
            dt.month(),
            dt.day(),
            dt.hour(),
            dt.minute()
        )
    };
    let d = to_zoned(delivered);
    let f = to_zoned(finished);
    let d_text = d.as_ref().map_or_else(|| "—".to_owned(), full);
    let f_text = match (&d, &f) {
        (Some(ds), Some(fs)) if ds.date() == fs.date() => {
            format!("{:02}:{:02}", fs.hour(), fs.minute())
        }
        (_, Some(fs)) => full(fs),
        (_, None) => "—".to_owned(),
    };
    (d_text, f_text)
}

fn is_inline_summary(summary: &str) -> bool {
    if summary.contains('\n') {
        return false;
    }
    let trimmed = summary.trim_start();
    !(trimmed.starts_with('#')
        || trimmed.starts_with("- ")
        || trimmed.starts_with("* ")
        || trimmed.starts_with("+ ")
        || trimmed.starts_with("> ")
        || trimmed.starts_with('|')
        || trimmed.starts_with("```")
        || trimmed.starts_with("~~~"))
}

struct ReviewTaskRow {
    task_id: String,
    task_code: String,
    task_title: String,
    sort_at: u64,
    created_at: u64,
    line: String,
    detail: Option<String>,
}

struct MemberReviewTasks {
    session_id: String,
    display_name: String,
    tasks: Vec<ReviewTaskRow>,
}

fn collect_review_tasks(
    store: &Store,
    team_id: &str,
    members: &[&TeamMemberRecord],
) -> Result<Vec<MemberReviewTasks>> {
    let tasks = load_tasks(store, team_id)?;
    let contexts = task_context(store, team_id)?;
    let reviews = member_summaries(store, team_id)?;
    let mut groups = Vec::with_capacity(members.len());
    for member in members {
        let sid = &member.session_id;
        let since = reviews
            .get(sid)
            .and_then(|r| r.latest_review.as_ref())
            .map_or(0, |r| r.created_at);
        let mut rows = Vec::new();
        for task in &tasks {
            let context = contexts.get(&task.id);
            let (status, delivered, finished, changed) =
                if task.assignee_session_id.as_ref() == Some(sid) {
                    (
                        task_status_text(&task.status).to_owned(),
                        task.delivered_at,
                        task.finished_at,
                        task.updated_at,
                    )
                } else if let Some(previous) = context.and_then(|c| c.previous.get(sid)) {
                    (
                        format!("已转派（转派前：{}）", task_status_text(&previous.status)),
                        previous.delivered_at,
                        previous.finished_at,
                        previous.moved_at,
                    )
                } else {
                    continue;
                };
            let conclusion = context.and_then(|c| c.conclusions.get(sid));
            if changed <= since && conclusion.is_none_or(|(at, _)| *at <= since) {
                continue;
            }
            let (retries, reassignments) = context.map_or((0, 0), |c| (c.retries, c.reassignments));
            let (delivered_text, finished_text) = format_time_pair(delivered, finished);
            let mut heading = format!(
                "{} {}：{status}；送达 {delivered_text}；结束 {finished_text}",
                task.code, task.title
            );
            if retries > 0 {
                heading.push_str(&format!("；重试 {retries} 次"));
            }
            if reassignments > 0 {
                heading.push_str(&format!("；转派 {reassignments} 次"));
            }
            heading.push_str("；最新结论：");
            let summary = conclusion.map_or("暂无", |(_, text)| text.as_str());
            // 單行純文字結論緊接標題列，含換行或區塊語法時維持縮排分段以保護表格與程式碼圍欄。
            let body = if is_inline_summary(summary) {
                format!("{heading}{summary}")
            } else {
                format!("{heading}\n\n{summary}")
            };
            let sort_at = changed.max(conclusion.map_or(0, |(at, _)| *at));
            rows.push(ReviewTaskRow {
                task_id: task.id.clone(),
                task_code: task.code.clone(),
                task_title: task.title.clone(),
                sort_at,
                created_at: task.created_at,
                line: notice_markdown::list_item("- ", &body),
                detail: conclusion.map(|(_, text)| text.clone()),
            });
        }
        // 依最近更新時間由新到舊排序，確保截斷時保留最近任務。
        rows.sort_by(|a, b| {
            b.sort_at
                .cmp(&a.sort_at)
                .then_with(|| b.created_at.cmp(&a.created_at))
                .then_with(|| b.task_code.cmp(&a.task_code))
        });
        groups.push(MemberReviewTasks {
            session_id: sid.clone(),
            display_name: member.display_name.clone(),
            tasks: rows,
        });
    }
    Ok(groups)
}

fn render_review_lines(
    groups: &[MemberReviewTasks],
    per_member_limit: usize,
) -> (Vec<String>, Vec<Value>) {
    let mut lines = Vec::new();
    let mut entries = Vec::new();
    for group in groups {
        lines.push(format!(
            "成员「{}」（会话 ID：{}）：",
            group.display_name, group.session_id
        ));
        if group.tasks.is_empty() {
            lines.push("- 上次评价后没有新增或更新的任务。".into());
            continue;
        }
        let shown = group.tasks.len().min(per_member_limit);
        for row in &group.tasks[..shown] {
            lines.push(row.line.clone());
            entries.push(json!({
                "kind": "review",
                "sessionId": group.session_id,
                "member": group.display_name,
                "taskId": row.task_id,
                "taskCode": row.task_code,
                "taskTitle": row.task_title,
                "detail": row.detail,
            }));
        }
        let omitted = group.tasks.len().saturating_sub(shown);
        if omitted > 0 {
            if shown > 0 {
                lines.push(format!(
                    "- 另有 {omitted} 项较早的任务未列出，可用 `team status` 查看。"
                ));
            } else {
                // 降階至 0 項時不加行首 `- `，避免舊版前端退回統計行首列表時誤計為 1 項任務。
                lines.push(format!(
                    "另有 {omitted} 项较早的任务未列出，可用 `team status` 查看。"
                ));
            }
        }
    }
    (lines, entries)
}

fn review_instruction(command: &str, shell: Shell, request_id: &str) -> String {
    let command = if command.chars().count() > 1000 {
        shell.server_from_env()
    } else {
        command
    };
    let word = |text| shell_word(shell, text).unwrap_or_default();
    let example = format!(
        "{command} team review --to {} --score <0–100> --comment {} --request {request_id}",
        word("<成员名称或会话 ID>"),
        word("评价全文")
    );
    format!(
        "请按成员的近期工作逐一提交，仅供用户查看。命令：\n\n{}",
        notice_markdown::inline_code(&example)
    )
}

fn attach_briefing(
    mut parts: Vec<String>,
    briefing: Option<&super::Briefing>,
) -> (Vec<String>, Vec<crate::message_origin::QueuedOrigin>) {
    let mut origins: Vec<_> = (0..parts.len())
        .map(|_| {
            crate::message_origin::QueuedOrigin::tapcode(crate::message_origin::TapCodeKind::Notice)
        })
        .collect();
    let Some(briefing) = briefing else {
        return (parts, origins);
    };
    let text = briefing
        .text
        .strip_suffix(notice::USER_LINE)
        .unwrap_or(&briefing.text)
        .trim_end();
    let first = format!("{text}\n\n{}", parts[0]);
    if first.chars().count() <= crate::queue::TEXT_LIMIT {
        let body = parts[0].clone();
        parts[0] = first;
        origins[0] = crate::message_origin::QueuedOrigin::tapcode(
            crate::message_origin::TapCodeKind::Notice,
        )
        .with_preface_and_sections(
            briefing.kinds.clone(),
            text.to_string(),
            body,
            briefing.sections.clone(),
        );
    } else {
        // 說明放不下時先送，續段帶 `CONTINUED_HEAD` 並投影對應分段中繼資料。
        let (preface_parts, preface_origins) = super::split_preface_with_origins(text, briefing);
        parts.splice(..0, preface_parts);
        origins.splice(..0, preface_origins);
    }
    (parts, origins)
}

/// 組合評價請求通知分段（含必要時的說明前言）與頁面條目：預設每人最近 20 項；
/// 若加上前言後的總段數超過 `target_total_parts`（通常為 `min(3, LIMIT - 現有佇列數)`），
/// 依階梯逐步縮減每人列出項數，前言本身不刪減，且 `entries` 與通知實際列出的任務一致。
fn assemble_review_parts(
    groups: &[MemberReviewTasks],
    instruction: &str,
    request_id: &str,
    briefing: Option<&super::Briefing>,
    target_total_parts: usize,
) -> (
    Vec<String>,
    Vec<crate::message_origin::QueuedOrigin>,
    Vec<Value>,
) {
    let max_total = target_total_parts.max(1);
    let mut last = None;
    for &limit in REVIEW_TASK_LIMIT_STEPS {
        let (lines, entries) = render_review_lines(groups, limit);
        let body_parts = notice_parts(lines, instruction, request_id);
        let (parts, origins) = attach_briefing(body_parts, briefing);
        if parts.len() <= max_total {
            return (parts, origins, entries);
        }
        last = Some((parts, origins, entries));
    }
    last.expect("REVIEW_TASK_LIMIT_STEPS is non-empty")
}

/// 在已持有統籌佇列鎖的狀態下讀取現有排隊數、依 `min(3, LIMIT - 現有數)` 降階分段並原子入列；
/// 連 0 項仍超出佇列容量時回傳附帶現有數量的明確錯誤，不寫入資料庫。
#[allow(clippy::too_many_arguments)]
fn enqueue_review_for_leader(
    queue: &mut crate::queue::Queue,
    team_id: &str,
    requested_members: &[String],
    groups: &[MemberReviewTasks],
    instruction: &str,
    request_id: &str,
    briefing: Option<&super::Briefing>,
    at: u64,
    origin: crate::queue::QueueOrigin,
    route: &leadership::Route,
    write: impl FnOnce(&rusqlite::Connection, &[crate::queue::Queued]) -> Result<()>,
) -> Result<usize> {
    let existing = queue.items().len();
    let remaining = crate::queue::LIMIT.saturating_sub(existing);
    if remaining == 0 {
        bail!("统筹尚有 {existing} 条消息待发送，请稍后再请求评价");
    }
    let target_parts = REVIEW_MAX_PARTS.min(remaining);
    let (parts, origins, entries) =
        assemble_review_parts(groups, instruction, request_id, briefing, target_parts);
    if existing + parts.len() > crate::queue::LIMIT {
        bail!("统筹尚有 {existing} 条消息待发送，请稍后再请求评价");
    }
    let count = parts.len();
    let payload = json!({
        "text": "已通知统筹评价成员", "notice": true, "markdown": true, "withMessage": false,
        "reviewRequestId": request_id, "members": requested_members, "entries": entries,
    });
    let notice = Some((
        count - 1,
        crate::queue::TeamNoticeDelivery {
            team_id: team_id.to_owned(),
            payload,
        },
    ));
    queue
        .push_to_leader_with_origins(&parts, at, origin, notice, Some(&origins), route, write)
        .map_err(|err| map_review_queue_error(err, Some(existing)))?;
    Ok(count)
}

#[cfg(test)]
fn build_review_notice(
    store: &Store,
    team_id: &str,
    members: &[&TeamMemberRecord],
    request_id: &str,
    command: &str,
) -> Result<(Vec<String>, Vec<Value>)> {
    let groups = collect_review_tasks(store, team_id, members)?;
    let instruction = review_instruction(command, Shell::Posix, request_id);
    let (parts, _, entries) =
        assemble_review_parts(&groups, &instruction, request_id, None, REVIEW_MAX_PARTS);
    Ok((parts, entries))
}

fn is_member_heading(block: &str) -> bool {
    block.starts_with("成员「")
}

fn is_omitted_note(block: &str) -> bool {
    block.starts_with("- 另有 ") || block.starts_with("另有 ")
}

fn notice_parts(lines: Vec<String>, instruction: &str, request_id: &str) -> Vec<String> {
    let header = format!(
        "{}用户请求评价成员（请求 ID：{request_id}）。",
        super::headers::NOTICE
    );
    let mut parts = Vec::new();
    let mut part = header.clone();
    let mut size = part.chars().count();
    let mut has_body = false;
    let footer = instruction.chars().count() + 2;
    // 每段都保留對應的成員標題；提交命令放在最後一段，等完整資料送達再評價。
    let mut member = String::new();
    for idx in 0..lines.len() {
        let block = &lines[idx];
        let block_size = block.chars().count() + 2;
        // 1. 成員標題若緊接首條項目（以及其後緊跟的省略行）放不下，提前換段避免段尾留空標題。
        // 2. 成員最後一項任務若緊接「另有 N 项」放不下，兩者一起換段，避免「另有 N 项」單獨落在續段開頭。
        let needed = if is_member_heading(block) {
            match lines.get(idx + 1) {
                Some(next) if !is_member_heading(next) => {
                    let next_size = next.chars().count() + 2;
                    let extra = match lines.get(idx + 2) {
                        Some(after) if !is_omitted_note(next) && is_omitted_note(after) => {
                            after.chars().count() + 2
                        }
                        _ => 0,
                    };
                    block_size + next_size + extra
                }
                _ => block_size,
            }
        } else if !is_omitted_note(block) {
            match lines.get(idx + 1) {
                Some(next) if is_omitted_note(next) => block_size + next.chars().count() + 2,
                _ => block_size,
            }
        } else {
            block_size
        };
        if has_body && size + needed + footer > crate::queue::TEXT_LIMIT {
            parts.push(part);
            part = format!("{header}\n（续）");
            if !is_member_heading(block) {
                part.push_str("\n\n");
                part.push_str(&member);
            }
            size = part.chars().count();
        }
        part.push_str("\n\n");
        part.push_str(block);
        size += block_size;
        has_body = true;
        if is_member_heading(block) {
            member = block.clone();
        }
    }
    part.push_str("\n\n");
    part.push_str(instruction);
    parts.push(part);
    parts
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct LeaderRequest {
    reviewer_session_id: String,
    target_session_id: String,
    term_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct InterviewRequest {
    target_session_id: String,
    #[serde(default)]
    review_ids: Vec<String>,
    question: Option<String>,
}

pub(super) const PRIVATE_HEAD: &str = super::headers::PRIVATE_REVIEW;
#[derive(Debug)]
pub(super) enum ReviewDenial {
    PrimaryAway,
    Frozen,
    MissingTeam,
}
impl std::fmt::Display for ReviewDenial {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::PrimaryAway => "原统筹休假中，请待销假回归后再发起反思访谈",
            Self::Frozen => "统筹交接中，请在交接结束后发起反思访谈",
            Self::MissingTeam => "团队不存在",
        })
    }
}
impl std::error::Error for ReviewDenial {}

fn interview_available(db: &Connection, team: &str, member: &TeamMemberRecord) -> Result<()> {
    if !leadership::is_leadership_seat(&member.role) {
        return Ok(());
    }
    let duty = leadership::effective_leader(db, team)?;
    if member.role == "leader" && duty.primary_on_leave() {
        return Err(ReviewDenial::PrimaryAway.into());
    }
    if (duty.is_frozen() && (member.role == "leader" || duty.is_current_deputy(&member.session_id)))
        || leadership::handover::session_frozen(db, &member.session_id)?
    {
        return Err(ReviewDenial::Frozen.into());
    }
    Ok(())
}

fn private_member(store: &Store, team: &str, sid: &str) -> Result<TeamMemberRecord> {
    load_members(store, team)?
        .into_iter()
        .find(|m| m.session_id == sid)
        .context("所选会话不在此团队中")
}

fn active_team(store: &Store, id: &str) -> Result<TeamRecord> {
    let team = load_team(store, id)?.ok_or(ReviewDenial::MissingTeam)?;
    anyhow::ensure!(team.status != "archived", "团队已归档");
    Ok(team)
}

fn wake_private(
    state: &AppState,
    team: &TeamRecord,
    member: &mut TeamMemberRecord,
) -> Result<String> {
    if !is_pending_session(&member.session_id)
        && current_info(&state.sessions, &state.store, &member.session_id).is_none()
        && latest_replacement(&state.store, &member.session_id).is_none()
    {
        bail!("目标会话已删除，无法启动");
    }
    let (sid, _) = ensure_member_running(&state.sessions, &state.store, team, member)
        .context("无法启动目标会话")?;
    Ok(sid)
}

/// 同一會話可能在不同團隊。0/1 是未發送／曾發送，正時間戳是舊收據，負值是待確認的末段編號。
pub(super) fn turn_receipts(store: &Store, sid: &str) -> Result<Vec<i64>> {
    let db = store.0.lock().unwrap();
    let mut stmt=db.prepare_cached("SELECT private_review_turns FROM team_members WHERE session_id=?1 AND private_review_turns!=0")?;
    let rows = stmt.query_map([sid], |row| row.get(0))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// 呼叫端持有佇列鎖，在同一臨界區決定是否保留立即寫入權。
/// 送達收據涵蓋 CLI 尚未記下私人輸入的空窗；之後只有真正的一般輸入才解除保護。
pub(super) fn steer_blocked(store: &Store, sid: &str, queue: &crate::queue::Queue) -> Result<bool> {
    if queue
        .items()
        .iter()
        .any(|item| item.text.starts_with(PRIVATE_HEAD))
    {
        return Ok(true);
    }
    // 先讀收據再讀投影：輪詢先發布 private_review_turn，才清除對應的收據。
    let waiting:bool=store.0.lock().unwrap().query_row("SELECT EXISTS(SELECT 1 FROM team_members WHERE session_id=?1 AND private_review_turns NOT IN (0,1))",[sid],|r|r.get(0))?;
    Ok(waiting
        || MEMBER_STATUS
            .lock()
            .unwrap()
            .get(sid)
            .is_some_and(|s| s.private_review_turn))
}

fn private_parts(text: &str, receipt: i64) -> Result<Vec<String>> {
    let (body, command) = text.rsplit_once('\n').context("私人通知缺少提交命令")?;
    let header = format!("{PRIVATE_HEAD}\n");
    let last_header = format!("{PRIVATE_HEAD} {receipt}\n");
    let limit = crate::queue::TEXT_LIMIT - header.chars().count();
    anyhow::ensure!(
        last_header.chars().count() + command.chars().count() <= crate::queue::TEXT_LIMIT,
        "提交命令超过单条消息长度"
    );
    let mut parts = Vec::new();
    let mut chunk = String::new();
    let mut size = 0;
    for line in body.split_inclusive('\n') {
        if size > 0 && size + line.chars().count() > limit {
            parts.push(format!("{header}{chunk}"));
            chunk.clear();
            size = 0;
        }
        for c in line.chars() {
            if size == limit {
                parts.push(format!("{header}{chunk}"));
                chunk.clear();
                size = 0;
            }
            chunk.push(c);
            size += 1;
        }
    }
    if last_header.chars().count() + size + 1 + command.chars().count() > crate::queue::TEXT_LIMIT {
        parts.push(format!("{header}{chunk}"));
        chunk.clear();
    }
    if !chunk.is_empty() {
        chunk.push('\n');
    }
    chunk.push_str(command);
    parts.push(format!("{last_header}{chunk}"));
    Ok(parts)
}

fn enqueue_private(
    state: &AppState,
    team: &str,
    sid: &str,
    text: &str,
    write: impl FnOnce(&Connection) -> Result<()>,
) -> Result<()> {
    let runtime = running_runtime(&state.sessions, sid).context("目标会话未在运行")?;
    // 負值區別於舊版毫秒收據。只有末段帶同一編號，較早的輪次或分段不能確認新送達。
    let marker = -1 - (Uuid::new_v4().as_u128() as i64 & i64::MAX);
    let parts = private_parts(text, marker)?;
    // 指名角色的私下通知不帶職務路由。收件人的佇列與請求在同一筆交易落地。
    let receipt = crate::queue::TeamNoticeDelivery {
        team_id: team.into(),
        payload: json!({"privateReview":true,"reviewReceipt":marker}),
    };
    let origins: Vec<_> = (0..parts.len())
        .map(|_| {
            crate::message_origin::QueuedOrigin::tapcode(
                crate::message_origin::TapCodeKind::PrivateReview,
            )
        })
        .collect();
    runtime.queue.lock().unwrap().push_group_with_origins(
        &parts,
        now(),
        crate::queue::TeamKind::Notice,
        Some((parts.len() - 1, receipt)),
        Some(&origins),
        false,
        |db, _| {
            write(db)?;
            db.execute(
                "UPDATE team_members SET private_review_turns=CASE WHEN private_review_turns=0 THEN 1 ELSE private_review_turns END WHERE team_id=?1 AND session_id=?2",
                params![team, sid],
            )?;
            Ok(())
        },
    )?;
    runtime.touch();
    state.sessions.changed.notify_waiters();
    bump_revision();
    Ok(())
}

fn seat(db: &Connection, team: &str, target: &str, term: Option<&str>) -> Result<LeaderSeat> {
    let duty = leadership::effective_leader(db, team)?;
    let seat = leader_seats(db, team, &duty)?
        .into_iter()
        .find(|s| s.session_id == target)
        .context("请选择本团队的原统筹或临时统筹")?;
    anyhow::ensure!(
        term.is_none() || term == seat.term_id.as_deref(),
        "所选统筹与任期不符"
    );
    Ok(seat)
}

fn current_review_seat(db: &Connection, team: &str, sid: &str) -> Result<String> {
    Ok(db.query_row("SELECT current_id FROM team_review_session_aliases WHERE team_id=?1 AND previous_id=?2",params![team,sid],|r|r.get(0)).optional()?.unwrap_or_else(||sid.to_owned()))
}

fn pending_request(
    db: &Connection,
    team: &str,
    reviewer: &str,
    target: &str,
) -> Result<Option<(String, u64)>> {
    Ok(db.query_row("SELECT request_id,created_at FROM team_leader_review_requests WHERE team_id=?1 AND reviewer_session_id=?2 AND target_session_id=?3 AND created_at>=?4",params![team,reviewer,target,now().saturating_sub(PENDING_REVIEW_TTL_MS)],|r|Ok((r.get(0)?,r.get(1)?))).optional()?)
}

fn collaboration_tasks(
    db: &Connection,
    team: &str,
    reviewer: &str,
    seat: &LeaderSeat,
) -> Result<String> {
    // 依實際派送嘗試的負責人與時刻歸屬。舊資料沒有派送紀錄時採用任務的建立時刻。
    let mut stmt=db.prepare("WITH work AS (
        SELECT task_id,queued_at AS at FROM team_task_attempts WHERE team_id=?1 AND
            (session_id=?2 OR session_id IN (SELECT previous_id FROM team_review_session_aliases WHERE team_id=?1 AND current_id=?2))
        UNION ALL SELECT id,created_at FROM team_tasks t WHERE team_id=?1 AND assignee_session_id=?2 AND NOT EXISTS(SELECT 1 FROM team_task_attempts a WHERE a.team_id=t.team_id AND a.task_id=t.id))
        SELECT DISTINCT t.code,t.title,t.status FROM work w JOIN team_tasks t ON t.id=w.task_id AND t.team_id=?1
        WHERE CASE WHEN ?3='leader' THEN NOT EXISTS(SELECT 1 FROM team_leader_terms l WHERE l.team_id=?1 AND l.started_at<=w.at AND (l.ended_at IS NULL OR w.at<l.ended_at))
        ELSE EXISTS(SELECT 1 FROM team_leader_terms l WHERE l.team_id=?1 AND l.term_id=?4 AND l.started_at<=w.at AND (l.ended_at IS NULL OR w.at<l.ended_at)) END ORDER BY t.code")?;
    let rows = stmt.query_map(params![team, reviewer, seat.role, seat.term_id], |r| {
        Ok(format!(
            "- {} {}（{}）",
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            task_status_text(&r.get::<_, String>(2)?)
        ))
    })?;
    let lines = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(if lines.is_empty() {
        "此当值时段没有协作任务记录。".into()
    } else {
        lines.join("\n")
    })
}

pub(super) async fn request_leader(
    State(state): State<Arc<AppState>>,
    Path(team_id): Path<String>,
    body: Result<Json<LeaderRequest>, axum::extract::rejection::JsonRejection>,
) -> ApiResult<Json<Value>> {
    let Json(body) = body.map_err(|_| ApiError::bad("请选择一名评价成员和一个统筹席位"))?;
    blocking(move || start_leader_request(&state, &team_id, body))
        .await
        .map(Json)
}

fn start_leader_request(state: &AppState, team_id: &str, body: LeaderRequest) -> Result<Value> {
    let store = &state.store;
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let team = active_team(store, team_id)?;
    let (reviewer, target) = {
        let db = store.0.lock().unwrap();
        (
            current_review_seat(&db, team_id, &body.reviewer_session_id)?,
            current_review_seat(&db, team_id, &body.target_session_id)?,
        )
    };
    let mut member = private_member(store, team_id, &reviewer)?;
    anyhow::ensure!(
        !leadership::is_leadership_seat(&member.role),
        "请选择一名普通成员评价统筹"
    );
    let initial_seat = seat(
        &store.0.lock().unwrap(),
        team_id,
        &target,
        body.term_id.as_deref(),
    )?;
    let response = |seat: &LeaderSeat, sid: &str, id: &str, at: u64| json!({"reviewerSessionId":sid,"targetSessionId":seat.session_id,"targetRole":seat.role,"termId":seat.term_id,"targetName":seat.display_name,"requestId":id,"requestedAt":at});
    if let Some((id, at)) = pending_request(
        &store.0.lock().unwrap(),
        team_id,
        &member.session_id,
        &initial_seat.session_id,
    )? {
        return Ok(response(&initial_seat, &member.session_id, &id, at));
    }
    let sid = wake_private(state, &team, &mut member)?;
    let _write = hold(&locks.write);
    active_team(store, team_id)?;
    let id = Uuid::new_v4().to_string();
    let at = now();
    private_member(store, team_id, &sid)?;
    let seat = {
        let db = store.0.lock().unwrap();
        let current = current_review_seat(&db, team_id, &initial_seat.session_id)?;
        seat(&db, team_id, &current, body.term_id.as_deref())?
    };
    let tasks = collaboration_tasks(&store.0.lock().unwrap(), team_id, &sid, &seat)?;
    let shell = shell_of(&state.sessions, &sid);
    let command = command_base(&state.sessions, shell);
    let word = |text: &str| shell_word(shell, text).unwrap_or_default();
    let designation = if seat.role == "leader" {
        "原统筹"
    } else {
        "临时统筹"
    };
    let target_arg = word(&seat.session_id);
    let comment = word("评价全文");
    let text=format!("用户请你评价{designation}「{}」在当值期间的协作。请仅通过评价命令提交。\n\n协作任务：\n{tasks}\n\n{command} team review --to {target_arg} --score <0-100> --comment {comment} --request {id}",seat.display_name);
    enqueue_private(state, team_id, &sid, &text, |db| {
        db.execute("INSERT INTO team_leader_review_requests(team_id,reviewer_session_id,target_session_id,target_role,term_id,request_id,created_at) VALUES(?1,?2,?3,?4,?5,?6,?7) ON CONFLICT(team_id,reviewer_session_id,target_session_id) DO UPDATE SET request_id=excluded.request_id,created_at=excluded.created_at,term_id=excluded.term_id,target_role=excluded.target_role",params![team_id,sid,seat.session_id,seat.role,seat.term_id,id,at])?;
        Ok(())
    })?;
    Ok(response(&seat, &sid, &id, at))
}

fn review_role(role: &str) -> &str {
    if leadership::is_leadership_seat(role) {
        role
    } else {
        "member"
    }
}

fn selected_reviews(
    db: &Connection,
    team: &str,
    member: &TeamMemberRecord,
    ids: &[String],
) -> Result<Vec<Review>> {
    let role = review_role(&member.role);
    let condition =
        " WHERE r.team_id=?1 AND r.member_session_id=?2 AND COALESCE(r.target_role,'member')=?3";
    if ids.is_empty() {
        let sql = format!("{REVIEW_FIELDS}{condition} ORDER BY r.rowid DESC LIMIT 1");
        let review = db
            .query_row(&sql, params![team, member.session_id, role], review_row)
            .optional()?
            .context("此角色没有可供反思的评价")?;
        return Ok(vec![review]);
    }
    let sql = format!("{REVIEW_FIELDS}{condition} AND r.id=?4");
    let mut q = db.prepare(&sql)?;
    let mut seen = HashSet::new();
    let mut selected = Vec::new();
    for id in ids {
        if seen.insert(id) {
            selected.push(
                q.query_row(params![team, member.session_id, role, id], review_row)
                    .optional()?
                    .context("所选评价不属于此角色或已不存在")?,
            );
        }
    }
    Ok(selected)
}

pub(super) async fn interview(
    State(state): State<Arc<AppState>>,
    Path(team_id): Path<String>,
    body: Result<Json<InterviewRequest>, axum::extract::rejection::JsonRejection>,
) -> ApiResult<Json<Value>> {
    let Json(body) = body.map_err(|_| ApiError::bad("访谈请求格式有误"))?;
    blocking(move || start_interview(&state, &team_id, body))
        .await
        .map(Json)
}

fn start_interview(state: &AppState, team_id: &str, body: InterviewRequest) -> Result<Value> {
    let store = &state.store;
    let locks = team_locks(team_id);
    let _slow = hold(&locks.slow);
    let team = active_team(store, team_id)?;
    let target = current_review_seat(&store.0.lock().unwrap(), team_id, &body.target_session_id)?;
    let mut member = private_member(store, team_id, &target)?;
    interview_available(&store.0.lock().unwrap(), team_id, &member)?;
    let selected = selected_reviews(&store.0.lock().unwrap(), team_id, &member, &body.review_ids)?;
    let sid = match wake_private(state, &team, &mut member) {
        Ok(id) => id,
        Err(error) => {
            interview_available(&store.0.lock().unwrap(), team_id, &member)?;
            return Err(error);
        }
    };
    let _write = hold(&locks.write);
    active_team(store, team_id)?;
    private_member(store, team_id, &sid)?;
    let question = body
        .question
        .as_deref()
        .map(str::trim)
        .filter(|q| !q.is_empty())
        .unwrap_or("请针对评价指出的优点与不足分析原因，并提出后续具体改进做法。");
    let id = Uuid::new_v4().to_string();
    let at = now();
    let mut text = String::from("用户邀请你根据以下评价进行反思。请仅通过访谈命令提交结论。\n");
    for r in &selected {
        text.push_str(&format!(
            "\n{} · {} · {} 分\n{}\n",
            timestamp(Some(r.created_at)),
            if leadership::is_leadership_seat(&member.role) {
                "团队成员评价"
            } else {
                "统筹评价"
            },
            r.score,
            r.comment
        ));
    }
    let shell = shell_of(&state.sessions, &sid);
    text.push_str(&format!(
        "\n{question}\n\n{} team review-reflect --interview {id} --summary {}",
        command_base(&state.sessions, shell),
        shell_word(shell, "反思结论").unwrap_or_default()
    ));
    let role = review_role(&member.role);
    let ids: Vec<_> = selected.iter().map(|r| &r.id).collect();
    enqueue_private(state, team_id, &sid, &text, |db| {
        interview_available(db, team_id, &member)?;
        db.execute("INSERT INTO team_review_interviews(id,team_id,target_session_id,target_role,review_ids_json,question,status,created_at) VALUES(?1,?2,?3,?4,?5,?6,'pending',?7)",params![id,team_id,sid,role,serde_json::to_string(&ids)?,question,at])?;
        Ok(())
    })?;
    Ok(
        json!({"id":id,"targetSessionId":sid,"targetRole":role,"reviewIds":ids,"question":question,"status":"pending","createdAt":at,"replyText":null,"repliedAt":null}),
    )
}

pub(super) fn reflect(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    let id = req["interview"].as_str().context("缺少访谈编号")?;
    let text = req["summary"]
        .as_str()
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .context("请输入反思结论")?;
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    active_team(store, &team.id)?;
    let mut db = store.0.lock().unwrap();
    let tx = db.transaction()?;
    anyhow::ensure!(
        tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM team_members WHERE team_id=?1 AND session_id=?2)",
            params![team.id, me.session_id],
            |r| r.get::<_, bool>(0)
        )?,
        "访谈对象已不在团队中"
    );
    let n=tx.execute("UPDATE team_review_interviews SET status='replied',reply_text=?4,replied_at=?5 WHERE team_id=?1 AND id=?2 AND target_session_id=?3 AND status='pending'",params![team.id,id,me.session_id,text,now()])?;
    anyhow::ensure!(n == 1, "此会话没有该项待回复的访谈");
    tx.commit()?;
    bump_revision();
    Ok(json!({"ok":true}))
}

#[cfg(test)]
pub(super) fn ipc(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
) -> Result<Value> {
    ipc_with(store, team, me, req, None)
}

pub(super) fn ipc_with(
    store: &Store,
    team: &TeamRecord,
    me: &TeamMemberRecord,
    req: &Value,
    lang_cfg: Option<&crate::lang_convert::LangConvertConfig>,
) -> Result<Value> {
    let score = req["score"]
        .as_u64()
        .filter(|score| *score <= 100)
        .context("分数必须是 0–100 的整数")?;
    let comment = req["comment"]
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .context("评价不能为空")?;
    let target = req["to"].as_str().context("缺少 --to 目标成员")?;
    let request_id = req["requestId"].as_str();
    let locks = team_locks(&team.id);
    let _write = hold(&locks.write);
    load_team(store, &team.id)?
        .filter(|team| team.status != "archived")
        .context("团队不存在或已归档")?;
    let members = load_members(store, &team.id)?;
    let current_target = current_review_seat(&store.0.lock().unwrap(), &team.id, target)?;
    let member = resolve_member_by_target_with(&members, &current_target, lang_cfg)
        .map_err(|err| err.into_error(&current_target, false))?;
    let me = members
        .iter()
        .find(|m| m.session_id == me.session_id)
        .context("评价者已不在团队中")?;
    let mut conn = store.0.lock().unwrap();
    let tx = conn.transaction()?;
    if leadership::is_leadership_seat(&member.role) {
        anyhow::ensure!(
            !leadership::is_leadership_seat(&me.role),
            "不能评价统筹本人"
        );
        let (pending,role,term):(String,String,Option<String>)=tx.query_row("SELECT request_id,target_role,term_id FROM team_leader_review_requests WHERE team_id=?1 AND reviewer_session_id=?2 AND target_session_id=?3 AND created_at>=?4",params![team.id,me.session_id,member.session_id,now().saturating_sub(PENDING_REVIEW_TTL_MS)],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?.context("没有用户发起的有效统筹评价请求")?;
        anyhow::ensure!(
            request_id.is_none_or(|v| v == pending) && role == member.role,
            "评价请求与所选统筹不符"
        );
        tx.execute("INSERT INTO team_reviews(id,team_id,member_session_id,reviewer_session_id,score,comment,created_at,request_id,reviewer_name,target_role,term_id) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)",params![Uuid::new_v4().to_string(),team.id,member.session_id,me.session_id,score,comment,now(),pending,me.display_name,role,term])?;
        tx.execute("DELETE FROM team_leader_review_requests WHERE team_id=?1 AND reviewer_session_id=?2 AND target_session_id=?3",params![team.id,me.session_id,member.session_id])?;
        tx.commit()?;
        bump_revision();
        return Ok(json!({"ok":true,"memberName":member.display_name}));
    }
    leadership::require_effective_caller(&tx, &team.id, &me.session_id)
        .context("只有统筹可以评价成员")?;
    let pending: Option<String> = tx.query_row(
        "SELECT request_id FROM team_review_requests WHERE team_id = ?1 AND member_session_id = ?2",
        params![team.id, member.session_id], |row| row.get(0),
    ).optional()?;
    if request_id.is_some_and(|id| Some(id) != pending.as_deref()) {
        bail!("该成员没有这项待完成的评价请求");
    }
    let id = Uuid::new_v4().to_string();
    tx.execute(
        "INSERT INTO team_reviews (id, team_id, member_session_id, reviewer_session_id, score, comment, created_at, request_id,reviewer_name,target_role)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8,?9,'member')",
        params![id, team.id, member.session_id, me.session_id, score, comment, now(), pending,me.display_name],
    )?;
    if pending.is_some() {
        tx.execute(
            "DELETE FROM team_review_requests WHERE team_id = ?1 AND member_session_id = ?2",
            params![team.id, member.session_id],
        )?;
    }
    let mut payload = json!({
        "text": format!("统筹评价了「{}」：{score} 分", member.display_name),
        "reviewId": id,
        "memberSessionId": member.session_id,
        "memberName": member.display_name,
        "score": score,
    });
    if let Some(req_id) = &pending {
        payload["requestId"] = json!(req_id);
    }
    insert_event(&tx, &team.id, "system", Some(&me.session_id), None, payload)?;
    tx.commit()?;
    bump_revision();
    Ok(json!({"ok": true, "memberName": member.display_name}))
}

/// 評價請求通知從統籌佇列送達時，同步 `payload.members` 為該請求目前在 `team_review_requests` 中仍待評價的最新成員會話 ID，
/// 避免送達回呼在統籌先行評完或成員重連換號後，將已評完的成員或舊會話 ID 重新寫入時間線。
pub(super) fn reconcile_delivery_payload(
    conn: &rusqlite::Connection,
    team_id: &str,
    payload: &mut Value,
) -> Result<()> {
    let Some(request_id) = payload
        .get("reviewRequestId")
        .and_then(Value::as_str)
        .map(str::to_owned)
    else {
        return Ok(());
    };
    let mut stmt = conn.prepare_cached(
        "SELECT member_session_id FROM team_review_requests
         WHERE team_id = ?1 AND request_id = ?2
         ORDER BY rowid ASC",
    )?;
    let still_pending: Vec<String> = stmt
        .query_map(params![team_id, request_id], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    payload["members"] = json!(still_pending);
    Ok(())
}

/// 搬移一個席位的未決請求。較新的請求連同任期及請求 ID 一起保留，同時刻沿用目的席位的請求。
fn move_pending(
    db: &Connection,
    team: &str,
    old: &str,
    new: &str,
    table: &str,
    column: &str,
    other: Option<&str>,
) -> Result<()> {
    if old == new {
        return Ok(());
    }
    let same_pair = other
        .map(|col| format!("AND src.{col}=dst.{col}"))
        .unwrap_or_default();
    for (removed, kept, cmp) in [(old, new, "<="), (new, old, "<")] {
        db.execute(&format!("DELETE FROM {table} AS src WHERE src.team_id=?1 AND src.{column}=?2
            AND EXISTS(SELECT 1 FROM {table} AS dst WHERE dst.team_id=src.team_id AND dst.{column}=?3
            {same_pair} AND src.created_at {cmp} dst.created_at)"),params![team,removed,kept])?;
    }
    db.execute(
        &format!("UPDATE {table} SET {column}=?3 WHERE team_id=?1 AND {column}=?2"),
        params![team, old, new],
    )?;
    Ok(())
}

pub(super) fn replace_private_sessions(
    db: &Connection,
    team: &str,
    old: &str,
    new: &str,
) -> Result<()> {
    if old == new {
        return Ok(());
    }
    db.execute(
        "UPDATE team_review_session_aliases SET current_id=?3 WHERE team_id=?1 AND current_id=?2",
        params![team, old, new],
    )?;
    db.execute("INSERT INTO team_review_session_aliases(team_id,previous_id,current_id) VALUES(?1,?2,?3) ON CONFLICT(team_id,previous_id) DO UPDATE SET current_id=excluded.current_id",params![team,old,new])?;
    for (from, other) in [
        ("reviewer_session_id", "target_session_id"),
        ("target_session_id", "reviewer_session_id"),
    ] {
        move_pending(
            db,
            team,
            old,
            new,
            "team_leader_review_requests",
            from,
            Some(other),
        )?;
    }
    for (table, column) in [
        ("team_reviews", "reviewer_session_id"),
        ("team_review_interviews", "target_session_id"),
    ] {
        db.execute(
            &format!("UPDATE {table} SET {column}=?3 WHERE team_id=?1 AND {column}=?2"),
            params![team, old, new],
        )?;
    }
    Ok(())
}

pub(super) fn replace_member(
    conn: &rusqlite::Connection,
    team: &str,
    old: &str,
    new: &str,
) -> Result<()> {
    move_pending(
        conn,
        team,
        old,
        new,
        "team_review_requests",
        "member_session_id",
        None,
    )?;
    conn.execute(
        "UPDATE team_reviews SET member_session_id=?1 WHERE team_id=?2 AND member_session_id=?3",
        params![new, team, old],
    )?;
    conn.execute(
        "UPDATE team_events SET payload_json = json_set(payload_json, '$.previousAssignment.sessionId', ?1)
         WHERE team_id = ?2 AND kind = 'system' AND json_extract(payload_json, '$.previousAssignment.sessionId') = ?3",
        params![new, team, old],
    )?;
    conn.execute(
        "UPDATE team_events SET payload_json = json_set(payload_json, '$.memberSessionId', ?1)
         WHERE team_id = ?2 AND kind = 'system' AND json_extract(payload_json, '$.memberSessionId') = ?3",
        params![new, team, old],
    )?;
    conn.execute(
        "UPDATE team_events
         SET payload_json = json_set(
             payload_json,
             '$.members',
             (SELECT json_group_array(CASE WHEN value = ?3 THEN ?1 ELSE value END)
              FROM json_each(payload_json, '$.members'))
         )
         WHERE team_id = ?2 AND kind = 'system'
           AND json_extract(payload_json, '$.reviewRequestId') IS NOT NULL
           AND EXISTS (SELECT 1 FROM json_each(payload_json, '$.members') WHERE value = ?3)",
        params![new, team, old],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_review_replacement_resolves_pending_key_collisions() {
        for (old_at, new_at, winner) in [(1, 2, "dest"), (3, 2, "source"), (2, 2, "dest")] {
            let store = super::super::tests::temp_store();
            let team = super::super::tests::team("t");
            insert_team(&store, &team).unwrap();
            insert_member(
                &store,
                &super::super::tests::sample_member("t", "a", "成员", "member", false, 1),
            )
            .unwrap();
            {
                let db = store.0.lock().unwrap();
                for (sid, id, at) in [("a", "source", old_at), ("b", "dest", new_at)] {
                    db.execute(
                        "INSERT INTO team_review_requests VALUES('t',?1,?2,?3)",
                        params![sid, id, at],
                    )
                    .unwrap();
                    db.execute("INSERT INTO team_leader_review_requests VALUES('t',?1,'x','leader',NULL,?2,?3),('t','y',?1,'acting_leader','term',?2,?3)",params![sid,id,at]).unwrap();
                }
            }
            replace_member_session(&store, "t", "a", "b").unwrap();
            replace_member_session(&store, "t", "b", "a").unwrap();
            let db = store.0.lock().unwrap();
            let member: String = db
                .query_row(
                    "SELECT request_id FROM team_review_requests WHERE member_session_id='a'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(member, winner);
            let paired:i64=db.query_row("SELECT COUNT(*) FROM team_leader_review_requests WHERE request_id=?1 AND (reviewer_session_id='a' OR target_session_id='a')",[winner],|r|r.get(0)).unwrap();
            assert_eq!(paired, 2);
        }
    }

    #[test]
    fn private_review_command_stays_on_the_last_segment() {
        let command = "team review-reflect --interview i --summary '反思结论'";
        let text = format!(
            "{}\n{command}",
            "评".repeat(crate::queue::TEXT_LIMIT - PRIVATE_HEAD.chars().count() - 8)
        );
        let parts = private_parts(&text, -42).unwrap();
        assert_eq!(parts.len(), 2);
        assert!(parts[1].ends_with(command));
        assert!(parts
            .iter()
            .all(|p| p.starts_with(PRIVATE_HEAD) && p.chars().count() <= crate::queue::TEXT_LIMIT));
    }

    #[test]
    fn private_review_migration_replacement_and_expiry_preserve_seat_identity() {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
        db.execute_batch("CREATE TABLE team_reviews(id TEXT PRIMARY KEY,team_id TEXT NOT NULL,member_session_id TEXT NOT NULL,reviewer_session_id TEXT NOT NULL,score INTEGER,comment TEXT,created_at INTEGER,request_id TEXT);
          INSERT INTO team_reviews VALUES('old','t','worker','primary',70,'旧评价',1,NULL)").unwrap();
        drop(db);
        let store = Store::open(dir.path()).unwrap();
        let t = super::super::tests::team("t");
        insert_team(&store, &t).unwrap();
        for (i, (sid, role)) in [
            ("primary", "leader"),
            ("deputy", "acting_leader"),
            ("worker", "member"),
        ]
        .into_iter()
        .enumerate()
        {
            insert_member(
                &store,
                &super::super::tests::sample_member("t", sid, sid, role, false, i as i64),
            )
            .unwrap();
        }
        let at = now();
        {
            let db = store.0.lock().unwrap();
            assert_eq!(
                read_reviews(&db, "t", Some("worker")).unwrap()[0].target_role,
                "member"
            );
            db.execute_batch("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,epoch,start_request_id,created_at,started_at,ended_at) VALUES('historic','t','primary','deputy','active',2,'start',10,20,30);
              INSERT INTO team_review_interviews(id,team_id,target_session_id,target_role,review_ids_json,status,created_at) VALUES('i','t','deputy','acting_leader','[]','pending',20);
              INSERT INTO team_tasks(id,team_id,code,assignee_session_id,title,created_at,updated_at) VALUES('a','t','T1','worker','原席任务',19,19),('b','t','T2','worker','代理任务',20,20),('c','t','T3','worker','归还任务',30,30)").unwrap();
            db.execute("INSERT INTO team_leader_review_requests VALUES('t','worker','deputy','acting_leader','historic','r',?1)",[at]).unwrap();
            let primary = seat(&db, "t", "primary", None).unwrap();
            let deputy = seat(&db, "t", "deputy", None).unwrap();
            assert_eq!(
                collaboration_tasks(&db, "t", "worker", &primary).unwrap(),
                format!(
                    "- T1 原席任务（{0}）\n- T3 归还任务（{0}）",
                    task_status_text("pending")
                )
            );
            assert_eq!(
                collaboration_tasks(&db, "t", "worker", &deputy).unwrap(),
                format!("- T2 代理任务（{}）", task_status_text("pending"))
            );
        }
        replace_member_session(&store, "t", "worker", "worker2").unwrap();
        replace_member_session(&store, "t", "deputy", "deputy2").unwrap();
        store.0.lock().unwrap().execute("INSERT INTO team_task_attempts(id,team_id,task_id,session_id,queue_id,kind,digest,queued_at,write_state) VALUES('old-attempt','t','b','worker','q','assign','digest',20,'written')",[]).unwrap();
        let worker = private_member(&store, "t", "worker2").unwrap();
        let db = store.0.lock().unwrap();
        assert!(collaboration_tasks(
            &db,
            "t",
            "worker2",
            &seat(&db, "t", "deputy2", None).unwrap()
        )
        .unwrap()
        .contains("代理任务"));
        assert_eq!(
            seat(&db, "t", "deputy2", Some("historic"))
                .unwrap()
                .ended_at,
            Some(30)
        );
        assert!(seat(&db, "t", "deputy2", Some("other")).is_err());
        assert_eq!(
            pending_request(&db, "t", "worker2", "deputy2").unwrap(),
            Some(("r".into(), at))
        );
        assert_eq!(
            db.query_row(
                "SELECT target_session_id FROM team_review_interviews WHERE id='i'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            "deputy2"
        );
        db.execute(
            "UPDATE team_leader_review_requests SET created_at=?1",
            [at - PENDING_REVIEW_TTL_MS - 1],
        )
        .unwrap();
        drop(db);
        let command = json!({"to":"deputy","score":50,"comment":"仅用户可见"});
        assert!(ipc(&store, &t, &worker, &command).is_err());
        assert!(!member_summaries(&store, "t")
            .unwrap()
            .contains_key("deputy2"));
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_review_requests SET created_at=?1",
                [now()],
            )
            .unwrap();
        ipc(&store, &t, &worker, &command).unwrap();
        assert!(ipc(&store, &t, &worker, &command).is_err());
        let history = read_history(&store, "t", Some("deputy2")).unwrap().unwrap();
        assert_eq!(history["reviews"][0]["targetRole"], "acting_leader");
        assert_eq!(history["reviews"][0]["termId"], "historic");
        assert_eq!(
            read_history(&store, "t", Some("deputy")).unwrap().unwrap(),
            history
        );
        assert_eq!(history["reviews"][0]["reviewerSessionId"], "worker2");
    }

    #[test]
    fn private_review_turn_is_not_projected_as_a_task_conclusion() {
        let prompt = |s: &str| transcript::Event::User {
            uuid: None,
            at: None,
            text: s.into(),
            images: None,
            origin: None,
        };
        let reply = |s: &str| transcript::Event::Assistant {
            uuid: None,
            at: None,
            text: s.into(),
            cwd: None,
            model: None,
            fast: false,
            phase: None,
        };
        let mut private = false;
        let mut start = vec![prompt(PRIVATE_HEAD), reply("私下评分")];
        filter_private_turn(&mut start, &mut private);
        assert!(private && start.is_empty());
        let mut next = vec![reply("私下结论"), prompt("继续任务"), reply("任务结论")];
        filter_private_turn(&mut next, &mut private);
        assert!(!private);
        assert_eq!(next.len(), 2);
        assert!(matches!(&next[1],transcript::Event::Assistant{text,..} if text=="任务结论"));
    }

    #[test]
    fn existing_team_database_gains_review_tables_and_keeps_history_on_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let team = crate::teams::tests::team("t");
        let leader = crate::teams::tests::sample_member("t", "lead", "统筹", "leader", false, 0);
        let member = crate::teams::tests::sample_member("t", "old", "成员", "member", false, 1);
        {
            let store = Store::open(dir.path()).unwrap();
            insert_team(&store, &team).unwrap();
            insert_member(&store, &leader).unwrap();
            insert_member(&store, &member).unwrap();
            insert_task(
                &store,
                &crate::teams::tests::task("t", "task", "old", "done"),
            )
            .unwrap();
            store
                .0
                .lock()
                .unwrap()
                .execute_batch("DROP TABLE team_review_requests; DROP TABLE team_reviews;")
                .unwrap();
        }
        {
            let store = Store::open(dir.path()).unwrap();
            assert_eq!(load_tasks(&store, "t").unwrap().len(), 1);
            assert!(member_summaries(&store, "t").unwrap().is_empty());
            store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO team_review_requests VALUES ('t', 'old', 'req', 1)",
                    [],
                )
                .unwrap();
            replace_member_session(&store, "t", "old", "next").unwrap();
            ipc(
                &store,
                &team,
                &leader,
                &json!({"to":"next", "score":100, "comment":"通过", "requestId":"req"}),
            )
            .unwrap();
            replace_member_session(&store, "t", "next", "restored").unwrap();
        }
        let store = Store::open(dir.path()).unwrap();
        let summaries = member_summaries(&store, "t").unwrap();
        let summary = &summaries["restored"];
        assert_eq!(summary.review_count, 1);
        assert_eq!(summary.average_score, Some(100.0));
        assert_eq!(summary.latest_review.as_ref().unwrap().comment, "通过");
        assert_eq!(
            load_tasks(&store, "t").unwrap()[0]
                .assignee_session_id
                .as_deref(),
            Some("restored")
        );
    }

    #[test]
    fn a_large_review_request_preserves_all_task_lines_in_the_queue_budget() {
        let title = "成员「后端主力」：";
        let lines = (0..60).map(|i| {
            notice_markdown::list_item(
                "- ",
                &format!("T{i:02} {}\n\n```sh\n  echo {i}\n```", "界".repeat(300)),
            )
        });
        let parts = notice_parts(
            std::iter::once(title.to_string()).chain(lines).collect(),
            "提交命令",
            "req",
        );
        assert!(parts.len() > 1);
        assert!(parts
            .iter()
            .all(|part| part.contains(title) && part.chars().count() <= crate::queue::TEXT_LIMIT));
        assert_eq!(
            parts
                .iter()
                .flat_map(|part| part.lines())
                .filter(|line| line.starts_with("- T"))
                .count(),
            60
        );
        assert!(parts.last().unwrap().ends_with("提交命令"));
        assert!(parts[1..]
            .iter()
            .all(|part| part
                .starts_with("【团队通知】用户请求评价成员（请求 ID：req）。\n（续）\n\n")));
        assert!(parts
            .iter()
            .all(|part| part.matches("  ```").count() % 2 == 0));
        assert!(parts[..parts.len() - 1]
            .iter()
            .all(|part| !part.contains("提交命令")));
    }

    #[test]
    fn pending_review_summary_reconciles_delivery_expires_stale_and_updates_events_on_replace() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = crate::teams::tests::team("t");
        let leader = crate::teams::tests::sample_member("t", "lead", "统筹", "leader", false, 0);
        let fe = crate::teams::tests::sample_member("t", "fe-old", "前端主力", "member", false, 1);
        let be = crate::teams::tests::sample_member("t", "be-old", "后端B角", "member", false, 2);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &fe).unwrap();
        insert_member(&store, &be).unwrap();

        let requested_at = now();
        {
            let conn = store.0.lock().unwrap();
            for sid in ["fe-old", "be-old"] {
                conn.execute(
                    "INSERT INTO team_review_requests (team_id, member_session_id, request_id, created_at)
                     VALUES ('t', ?1, 'req-1', ?2)",
                    params![sid, requested_at],
                )
                .unwrap();
            }
        }
        append_event(
            &store,
            "t",
            "system",
            Some("lead"),
            None,
            json!({
                "text": "已请求统筹评价成员",
                "reviewRequestId": "req-1",
                "members": ["fe-old", "be-old"],
            }),
        )
        .unwrap();

        // 1. 摘要反映兩位成員均在等待評價。
        let summaries = member_summaries(&store, "t").unwrap();
        assert!(summaries["fe-old"].pending_review);
        assert_eq!(summaries["fe-old"].pending_review_at, Some(requested_at));
        assert!(summaries["be-old"].pending_review);

        // 2. 統籌先行評完前端主力：前端主力立即解除等待，且佇列延遲送達回呼僅保留尚未評價的 be-old。
        ipc(
            &store,
            &team,
            &leader,
            &json!({"to": "前端主力", "score": 88, "comment": "界面扎实"}),
        )
        .unwrap();
        let summaries = member_summaries(&store, "t").unwrap();
        assert!(!summaries["fe-old"].pending_review);
        assert_eq!(summaries["fe-old"].pending_review_at, None);
        assert!(summaries["be-old"].pending_review);

        let mut delivery_payload = json!({
            "text": "已通知统筹评价成员",
            "notice": true,
            "reviewRequestId": "req-1",
            "members": ["fe-old", "be-old"],
        });
        reconcile_delivery_payload(&store.0.lock().unwrap(), "t", &mut delivery_payload).unwrap();
        assert_eq!(delivery_payload["members"], json!(["be-old"]));

        // 3. 兩位成員先後更換會話 ID：歷史請求事件的 $.members 與評價完成事件的 $.memberSessionId 同步更新。
        replace_member_session(&store, "t", "fe-old", "fe-new").unwrap();
        replace_member_session(&store, "t", "be-old", "be-new").unwrap();
        let events = load_events(&store, "t", 0).unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].payload["members"], json!(["fe-new", "be-new"]));
        assert_eq!(events[1].payload["memberSessionId"], json!("fe-new"));
        assert_eq!(events[1].payload["memberName"], json!("前端主力"));
        assert_eq!(events[1].payload["requestId"], json!("req-1"));

        // 4. 超過 PENDING_REVIEW_TTL_MS（2 小時）的陳舊未決請求自動失效，並於下次挑選成員時清除。
        let stale_at = now() - PENDING_REVIEW_TTL_MS - 60_000;
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_review_requests SET created_at = ?1 WHERE team_id = 't' AND member_session_id = 'be-new'",
                params![stale_at],
            )
            .unwrap();
        let summaries = member_summaries(&store, "t").unwrap();
        assert!(!summaries.contains_key("be-new"));
        let members = load_members(&store, "t").unwrap();
        let (open, skipped) = select_members(&store, "t", &members, None).unwrap();
        assert!(skipped.is_empty());
        assert_eq!(open.len(), 2);
    }

    fn seed_review_task(
        store: &Store,
        team_id: &str,
        member_sid: &str,
        index: usize,
        title: &str,
        delivered_at: u64,
        finished_at: u64,
        conclusion: &str,
        retries: usize,
    ) {
        let mut task = crate::teams::tests::task(
            team_id,
            &format!("tk-{member_sid}-{index:03}"),
            member_sid,
            "done",
        );
        task.code = format!("T{index:03}");
        task.title = title.to_owned();
        task.created_at = delivered_at;
        task.delivered_at = Some(delivered_at);
        task.finished_at = Some(finished_at);
        task.updated_at = finished_at;
        insert_task(store, &task).unwrap();
        for _ in 0..retries {
            append_event(
                store,
                team_id,
                "system",
                None,
                Some(&task.id),
                json!({"taskAction": "retry", "text": format!("已重试任务 {}", task.code)}),
            )
            .unwrap();
        }
        append_event(
            store,
            team_id,
            "task_done",
            Some(member_sid),
            Some(&task.id),
            json!({"summary": conclusion}),
        )
        .unwrap();
    }

    #[test]
    fn single_member_90_tasks_trims_to_recent_20_within_three_parts() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = crate::teams::tests::team("t-90");
        let leader = crate::teams::tests::sample_member("t-90", "lead", "统筹", "leader", false, 0);
        let worker =
            crate::teams::tests::sample_member("t-90", "m1", "后端主力", "member", false, 1);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        insert_member(&store, &worker).unwrap();

        // 2026-12-15T10:00:00Z 起每分鐘一個任務（共 90 項），結論長於 80 字；僅 T090 有 1 次重試。
        let base_ms: u64 = 1_797_328_800_000;
        let long_conclusion = format!("已完成核心模块修复并补充边界单元测试：{}", "验".repeat(120));
        for i in 1..=90 {
            let delivered = base_ms + (i as u64) * 60_000;
            let finished = delivered + 15 * 60_000;
            seed_review_task(
                &store,
                "t-90",
                "m1",
                i,
                &format!("后端接口与测试第 {i} 项"),
                delivered,
                finished,
                &long_conclusion,
                usize::from(i == 90),
            );
        }

        let members = load_members(&store, "t-90").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let (parts, entries) =
            build_review_notice(&store, "t-90", &open, "req-90", "\"$TAP_CODE_SERVER\"").unwrap();

        assert!(parts.len() <= REVIEW_MAX_PARTS, "parts={}", parts.len());
        assert!(parts
            .iter()
            .all(|p| p.chars().count() <= crate::queue::TEXT_LIMIT));
        assert_eq!(entries.len(), 20);
        // 依最近更新排序，應列出 T090..=T071，最早的 T001..=T070 省略並附單行提示。
        assert_eq!(entries[0]["taskCode"], "T090");
        assert_eq!(entries[19]["taskCode"], "T071");
        let joined = parts.join("\n");
        let task_lines: Vec<&str> = joined
            .lines()
            .filter(|line| line.starts_with("- T"))
            .collect();
        assert_eq!(task_lines.len(), 20);
        assert!(joined.contains("- 另有 70 项较早的任务未列出，可用 `team status` 查看。"));
        assert!(!joined.contains("T070 "));
        // 標題列：時間精簡到分鐘並標明 UTC（同日結束省日期，跨日附完整 UTC），0 次重試／轉派不寫。
        assert!(!joined.contains("重试 0 次"));
        assert!(!joined.contains("转派 0 次"));
        assert!(joined.contains("重试 1 次"));
        assert!(joined.contains(" UTC；结束 "));
        assert!(!joined.contains(":00Z"));
        let (same_d, same_f) = format_time_pair(Some(base_ms), Some(base_ms + 15 * 60_000));
        assert_eq!(same_d, "2026-12-15 10:00 UTC");
        assert_eq!(same_f, "10:15");
        let (cross_d, cross_f) = format_time_pair(Some(base_ms), Some(base_ms + 24 * 3600_000));
        assert_eq!(cross_d, "2026-12-15 10:00 UTC");
        assert_eq!(cross_f, "2026-12-16 10:00 UTC");
        // 結論摘錄控制在 80 字以內。
        for entry in &entries {
            let detail = entry["detail"].as_str().unwrap();
            assert!(
                detail.chars().count() <= REVIEW_CONCLUSION_EXCERPT_CHARS,
                "detail len={}",
                detail.chars().count()
            );
        }
        // 命令只在最後一段。
        assert!(parts.last().unwrap().contains("team review --to"));
        assert!(parts[..parts.len() - 1]
            .iter()
            .all(|p| !p.contains("team review --to")));
    }

    #[test]
    fn eight_members_322_tasks_stays_within_three_parts_and_keeps_entries_aligned() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = crate::teams::tests::team("t-322");
        let leader =
            crate::teams::tests::sample_member("t-322", "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();

        let counts = [40usize, 40, 40, 40, 40, 40, 41, 41];
        assert_eq!(counts.iter().sum::<usize>(), 322);
        let base_ms: u64 = 1_797_328_800_000;
        let long_conclusion = format!(
            "已补齐路由鉴权、状态同步与边界回归测试：{}",
            "结".repeat(120)
        );
        let mut seq = 0usize;
        for (idx, &count) in counts.iter().enumerate() {
            let sid = format!("m{}", idx + 1);
            let member = crate::teams::tests::sample_member(
                "t-322",
                &sid,
                &format!("成员{}号", idx + 1),
                "member",
                false,
                (idx + 1) as i64,
            );
            insert_member(&store, &member).unwrap();
            for j in 0..count {
                seq += 1;
                let delivered = base_ms + (seq as u64) * 60_000;
                let finished = delivered + 10 * 60_000;
                seed_review_task(
                    &store,
                    "t-322",
                    &sid,
                    seq,
                    &format!("修复模块 {} 边界状态与接口测试 #{j}", idx + 1),
                    delivered,
                    finished,
                    &long_conclusion,
                    0,
                );
            }
        }

        let members = load_members(&store, "t-322").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let (parts, entries) =
            build_review_notice(&store, "t-322", &open, "req-322", "\"$TAP_CODE_SERVER\"").unwrap();

        let part_lens: Vec<usize> = parts.iter().map(|p| p.chars().count()).collect();
        assert!(
            parts.len() <= REVIEW_MAX_PARTS,
            "expected <= 3 parts, got {} ({part_lens:?})",
            parts.len()
        );
        assert!(parts
            .iter()
            .all(|p| p.chars().count() <= crate::queue::TEXT_LIMIT));
        // 標頭與續段格式與前端 team_notice_markdown.dart 一致。
        assert!(
            parts[0].starts_with("【团队通知】用户请求评价成员（请求 ID：req-322）。\n\n成员「")
        );
        assert!(parts[1..].iter().all(
            |p| p.starts_with("【团队通知】用户请求评价成员（请求 ID：req-322）。\n（续）\n\n")
        ));
        // 命令只在最後一段。
        assert!(parts.last().unwrap().contains("team review --to"));
        assert!(parts[..parts.len() - 1]
            .iter()
            .all(|p| !p.contains("team review --to")));

        // 每位成員列出不超過 20 項、均有「另有 N 项较早的任务未列出」，且 entries 與正文完全一致。
        let mut by_member: HashMap<String, usize> = HashMap::new();
        for entry in &entries {
            let sid = entry["sessionId"].as_str().unwrap().to_owned();
            *by_member.entry(sid).or_default() += 1;
        }
        assert_eq!(by_member.len(), 8);
        for (idx, &total) in counts.iter().enumerate() {
            let sid = format!("m{}", idx + 1);
            let shown = by_member[&sid];
            assert!(shown <= REVIEW_MAX_TASKS_PER_MEMBER);
            let omitted = total - shown;
            let expected_note =
                format!("- 另有 {omitted} 项较早的任务未列出，可用 `team status` 查看。");
            assert!(
                parts.iter().any(|p| p.contains(&expected_note)),
                "missing note for {sid}: {expected_note}"
            );
        }
        let listed_codes: Vec<&str> = parts
            .iter()
            .flat_map(|p| p.lines())
            .filter_map(|line| line.strip_prefix("- ")?.split_whitespace().next())
            .filter(|tok| tok.starts_with('T'))
            .collect();
        let entry_codes: Vec<&str> = entries
            .iter()
            .map(|e| e["taskCode"].as_str().unwrap())
            .collect();
        assert_eq!(listed_codes, entry_codes);
    }

    fn save_test_leader_session(store: &Store, team: &TeamRecord, id: &str) {
        store
            .save_session(&crate::storage::SessionInfo {
                context_window: None,
                id: id.into(),
                project_id: team.project_id.clone(),
                title: "统筹".into(),
                agent: "shell".into(),
                executable: "sh".into(),
                args: Vec::new(),
                created_at: 1000,
                status: "running".into(),
                exit_code: None,
                terminal_title: None,
                agent_session_id: None,
                replaces: None,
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
                team_id: Some(team.id.clone()),
                team_name: Some(team.name.clone()),
                member_name: Some("统筹".into()),
                owner_backend_id: None,
                owner_project_id: None,
                pool_share_id: None,
                pool_replica_id: None,
            })
            .unwrap();
    }

    fn seed_322_member_tasks(store: &Store, team_id: &str, prefix: &str) {
        let counts = [40usize, 40, 40, 40, 40, 40, 41, 41];
        let base_ms: u64 = 1_797_328_800_000;
        let long_conclusion = format!(
            "已补齐路由鉴权、状态同步与边界回归测试：{}",
            "结".repeat(120)
        );
        let mut seq = 0usize;
        for (idx, &count) in counts.iter().enumerate() {
            let sid = format!("{prefix}{}", idx + 1);
            let m = crate::teams::tests::sample_member(
                team_id,
                &sid,
                &format!("成员{}号", idx + 1),
                "member",
                false,
                (idx + 1) as i64,
            );
            insert_member(store, &m).unwrap();
            for j in 0..count {
                seq += 1;
                let delivered = base_ms + (seq as u64) * 60_000;
                seed_review_task(
                    store,
                    team_id,
                    &sid,
                    seq,
                    &format!("修复模块 {} 边界状态与接口测试 #{j}", idx + 1),
                    delivered,
                    delivered + 10 * 60_000,
                    &long_conclusion,
                    0,
                );
            }
        }
    }

    #[test]
    fn briefing_that_does_not_fit_first_part_still_keeps_total_within_three_parts() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = crate::teams::tests::team("t-brief");
        let leader =
            crate::teams::tests::sample_member("t-brief", "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        seed_322_member_tasks(&store, "t-brief", "b");

        let members = load_members(&store, "t-brief").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let groups = collect_review_tasks(&store, "t-brief", &open).unwrap();
        let instruction = review_instruction("\"$TAP_CODE_SERVER\"", Shell::Posix, "req-brief");
        // 約 3300 字的統籌團隊說明，無法併入近滿的本體第一段而須前置單獨佔 1 段；
        // 降階應計入前言段數，讓總段數仍控制在 3 段內（前言 1 段 + 本體 ≤ 2 段），前言本身不刪減。
        let briefing_text = format!(
            "【团队说明】你是团队的统筹，职责说明如下：\n{}\n\n{}",
            "明".repeat(3250),
            notice::USER_LINE
        );
        let briefing = super::Briefing::single(
            briefing_text.clone(),
            crate::message_origin::PrefaceKind::Briefing,
        );
        let (parts, origins, entries) = assemble_review_parts(
            &groups,
            &instruction,
            "req-brief",
            Some(&briefing),
            REVIEW_MAX_PARTS,
        );
        assert!(
            parts.len() <= REVIEW_MAX_PARTS,
            "total parts with 3300-char briefing should be <= 3, got {}",
            parts.len()
        );
        assert_eq!(parts.len(), origins.len());
        assert!(parts
            .iter()
            .all(|p| p.chars().count() <= crate::queue::TEXT_LIMIT));
        // 前言原文完整保留未被刪減。
        assert!(parts[0].contains(&"明".repeat(3250)));
        assert!(parts.last().unwrap().contains("team review --to"));
        assert!(!entries.is_empty());
    }

    #[test]
    fn leader_queue_with_eight_items_trims_to_two_parts_and_enqueues() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let team = crate::teams::tests::team("t-q8");
        let leader = crate::teams::tests::sample_member("t-q8", "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        save_test_leader_session(&store, &team, "lead");
        seed_322_member_tasks(&store, "t-q8", "q");

        let duty = leadership::load(&store, "t-q8").unwrap();
        let route = duty.route("t-q8").unwrap();
        let mut queue = crate::queue::Queue::persistent(Arc::clone(&store), "lead");
        for i in 0..8 {
            queue.push(&format!("既有待发送消息 {i}"), 100 + i).unwrap();
        }
        assert_eq!(queue.items().len(), 8);

        let members = load_members(&store, "t-q8").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let requested: Vec<String> = open.iter().map(|m| m.session_id.clone()).collect();
        let groups = collect_review_tasks(&store, "t-q8", &open).unwrap();
        let instruction = review_instruction("\"$TAP_CODE_SERVER\"", Shell::Posix, "req-q8");

        // 佇列已有 8 則時餘量為 LIMIT - 8 = 2，應降階到 ≤ 2 段並成功排入（8 + 2 = 10）。
        let added = enqueue_review_for_leader(
            &mut queue,
            "t-q8",
            &requested,
            &groups,
            &instruction,
            "req-q8",
            None,
            200,
            crate::queue::QueueOrigin::Team {
                kind: crate::queue::TeamKind::Notice,
            },
            &route,
            |conn, _| {
                conn.execute(
                    "INSERT INTO team_review_requests (team_id, member_session_id, request_id, created_at)
                     VALUES ('t-q8', 'q1', 'req-q8', 200)",
                    [],
                )?;
                Ok(())
            },
        )
        .unwrap();
        assert!(added <= 2, "expected <= 2 parts, got {added}");
        assert_eq!(queue.items().len(), 8 + added);
        assert!(queue
            .items()
            .last()
            .unwrap()
            .text
            .contains("team review --to"));
    }

    #[test]
    fn leader_queue_with_ten_items_returns_pending_count_error() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let team = crate::teams::tests::team("t-q10");
        let leader =
            crate::teams::tests::sample_member("t-q10", "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();
        save_test_leader_session(&store, &team, "lead");
        seed_322_member_tasks(&store, "t-q10", "f");

        let duty = leadership::load(&store, "t-q10").unwrap();
        let route = duty.route("t-q10").unwrap();
        let mut queue = crate::queue::Queue::persistent(Arc::clone(&store), "lead");
        for i in 0..crate::queue::LIMIT {
            queue
                .push(&format!("既有待发送消息 {i}"), 100 + i as u64)
                .unwrap();
        }
        assert_eq!(queue.items().len(), crate::queue::LIMIT);

        let members = load_members(&store, "t-q10").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let requested: Vec<String> = open.iter().map(|m| m.session_id.clone()).collect();
        let groups = collect_review_tasks(&store, "t-q10", &open).unwrap();
        let instruction = review_instruction("\"$TAP_CODE_SERVER\"", Shell::Posix, "req-q10");

        let err = enqueue_review_for_leader(
            &mut queue,
            "t-q10",
            &requested,
            &groups,
            &instruction,
            "req-q10",
            None,
            200,
            crate::queue::QueueOrigin::Team {
                kind: crate::queue::TeamKind::Notice,
            },
            &route,
            |conn, _| {
                conn.execute(
                    "INSERT INTO team_review_requests (team_id, member_session_id, request_id, created_at)
                     VALUES ('t-q10', 'f1', 'req-q10', 200)",
                    [],
                )?;
                Ok(())
            },
        )
        .unwrap_err()
        .to_string();
        assert_eq!(
            err,
            format!(
                "统筹尚有 {} 条消息待发送，请稍后再请求评价",
                crate::queue::LIMIT
            )
        );
        assert!(!err.contains("最多排队"));
        assert_eq!(queue.items().len(), crate::queue::LIMIT);
        assert!(member_summaries(&store, "t-q10").unwrap().is_empty());
    }

    #[test]
    fn omitted_note_never_starts_a_part_alone_and_zero_limit_avoids_bullet() {
        // 1. 構造最後一項任務塞得進第一段、但再加「另有 5 项」會超過 TEXT_LIMIT 的邊界：
        //    兩者應一起換到下一段，絕不出現續段中某成員標題底下只有「- 另有 N 项」而沒有任務。
        let title = "成员「后端主力」（会话 ID：m1）：".to_string();
        let mut lines = vec![title.clone()];
        // 每條約 390 字，19 條 ≈ 7450 字；第 20 條塞得進 8000，但加上「另有 5 项」就會超界。
        let filler = "测".repeat(360);
        for i in 1..=20 {
            lines.push(format!(
                "- T{i:02} 标题：已完成；送达 2026-12-15 10:00 UTC；结束 10:10；最新结论：{filler}"
            ));
        }
        lines.push("- 另有 5 项较早的任务未列出，可用 `team status` 查看。".into());
        let parts = notice_parts(lines, "提交命令", "req-omit");
        assert_eq!(parts.len(), 2);
        let cont = &parts[1];
        assert!(
            cont.contains("- T20 ") && cont.contains("- 另有 5 项较早的任务未列出"),
            "最後一項任務應與省略行一起換段，實際續段：{cont}"
        );

        // 2. 降階到 0 項時：成員標題與省略行永遠同段不拆開，且不帶行首 `- `（避免前端誤計為 1 項任務）。
        let groups: Vec<MemberReviewTasks> = (1..=4)
            .map(|idx| MemberReviewTasks {
                session_id: format!("m{idx}"),
                display_name: format!("成员{idx}"),
                tasks: (0..7)
                    .map(|j| ReviewTaskRow {
                        task_id: format!("tk-{idx}-{j}"),
                        task_code: format!("T{idx}{j}"),
                        task_title: "测试".into(),
                        sort_at: 1000,
                        created_at: 1000,
                        line: "- T01 测试：已完成；送达 2026-12-15 10:00 UTC；结束 10:05；最新结论：完成".into(),
                        detail: Some("完成".into()),
                    })
                    .collect(),
            })
            .collect();
        let (zero_lines, zero_entries) = render_review_lines(&groups, 0);
        assert!(zero_entries.is_empty());
        let zero_parts = notice_parts(zero_lines, "提交命令", "req-zero");
        assert_eq!(zero_parts.len(), 1);
        for part in &zero_parts {
            // 每個「另有 7 项」前面都緊跟著該成員標題，不單獨成段，且不帶行首 `- `。
            assert!(!part.contains("\n- 另有 7 项"));
            assert!(part.contains("成员「成员1」（会话 ID：m1）：\n\n另有 7 项较早的任务未列出"));
        }

        // 3. 即使 0 項列表超長需要跨段（極端超長成員名），成員標題與省略行也一起換段，不單獨成段。
        let mut many_zero_lines = Vec::new();
        for idx in 1..=160 {
            many_zero_lines.push(format!(
                "成员「成员{idx:03}{}」（会话 ID：m{idx:03}）：",
                "名".repeat(20)
            ));
            many_zero_lines.push("另有 7 项较早的任务未列出，可用 `team status` 查看。".into());
        }
        let many_zero_parts = notice_parts(many_zero_lines, "提交命令", "req-zero-many");
        assert!(many_zero_parts.len() > 1);
        for part in &many_zero_parts {
            assert!(part.chars().count() <= crate::queue::TEXT_LIMIT);
            // 每一段內的成員標題數與省略行數必須相等（成員標題與省略行成對綁定，絕不單獨落到另一段）。
            assert_eq!(
                part.matches("成员「").count(),
                part.matches("另有 7 项较早的任务未列出").count(),
                "part={part}"
            );
        }
    }

    #[test]
    fn handover_path_enqueues_322_task_review_within_three_parts() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let team = crate::teams::tests::team("t-ho");
        let leader = crate::teams::tests::sample_member("t-ho", "lead", "统筹", "leader", false, 0);
        insert_team(&store, &team).unwrap();
        insert_member(&store, &leader).unwrap();

        let counts = [40usize, 40, 40, 40, 40, 40, 41, 41];
        let base_ms: u64 = 1_797_328_800_000;
        let long_conclusion = "已完成交接前收尾并验证通过。".repeat(6);
        let mut seq = 0usize;
        for (idx, &count) in counts.iter().enumerate() {
            let sid = format!("h{}", idx + 1);
            let m = crate::teams::tests::sample_member(
                "t-ho",
                &sid,
                &format!("交接成员{}", idx + 1),
                "member",
                false,
                (idx + 1) as i64,
            );
            insert_member(&store, &m).unwrap();
            for j in 0..count {
                seq += 1;
                let delivered = base_ms + (seq as u64) * 60_000;
                seed_review_task(
                    &store,
                    "t-ho",
                    &sid,
                    seq,
                    &format!("交接期任务 {} 编号 {j}", idx + 1),
                    delivered,
                    delivered + 300_000,
                    &long_conclusion,
                    0,
                );
            }
        }

        // 建立凍結中的統籌交接，模擬交接期間經 leadership::handover::enqueue_with_origins 排入評價請求。
        {
            let conn = store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO team_leader_transfers VALUES ('op-1','t-ho','term-1','outbound','lead',1,1,0,'req-op','fp-1','frozen',1)",
                [],
            )
            .unwrap();
        }
        let members = load_members(&store, "t-ho").unwrap();
        let open: Vec<&TeamMemberRecord> = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .collect();
        let (parts, entries) =
            build_review_notice(&store, "t-ho", &open, "req-ho", "\"$TAP_CODE_SERVER\"").unwrap();
        assert!(parts.len() <= REVIEW_MAX_PARTS);

        let origins: Vec<_> = (0..parts.len())
            .map(|_| {
                crate::message_origin::QueuedOrigin::tapcode(
                    crate::message_origin::TapCodeKind::Notice,
                )
            })
            .collect();
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction().unwrap();
        let transfer = leadership::handover::frozen(&tx, "t-ho").unwrap().unwrap();
        let staged = leadership::handover::enqueue_with_origins(
            &tx,
            &transfer,
            &parts,
            300,
            crate::queue::QueueOrigin::Team {
                kind: crate::queue::TeamKind::Notice,
            },
            Some((
                parts.len() - 1,
                crate::queue::TeamNoticeDelivery {
                    team_id: "t-ho".into(),
                    payload: json!({"entries": entries}),
                },
            )),
            Some(&origins),
            |_, _| Ok(()),
        )
        .map_err(|err| map_review_queue_error(err, None))
        .unwrap();
        tx.commit().unwrap();

        assert!(staged.len() <= REVIEW_MAX_PARTS);
        assert_eq!(staged.len(), parts.len());
        assert!(staged.last().unwrap().text.contains("team review --to"));
        assert!(staged[..staged.len() - 1]
            .iter()
            .all(|item| !item.text.contains("team review --to")));
    }
}
