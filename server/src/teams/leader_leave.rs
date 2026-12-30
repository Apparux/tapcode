//! 串接空閒屏障、交接包及兩個統籌席位。只有持久收據能發布下一個當值者。
use super::{
    handoff::*,
    leadership::{
        self,
        handover::{self, Control, Request, Resolution, Transfer},
    },
    *,
};
use crate::queue::{Delivery, Queued, TeamNoticeDelivery};
use axum::{http::StatusCode as HttpStatus, response::Response};

pub(super) const ACCEPT_MS: u64 = 120_000;
// 每一段之間都有一輪 CLI 工作，期限從最近一次送達重新計算。
const DELIVERY_IDLE_MS: u64 = 240_000;

#[derive(Debug, PartialEq, Eq)]
enum Deadline {
    Delivery,
    Accept,
}

impl std::fmt::Display for Deadline {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Delivery => "交接包在期限内没有新的送达进展",
            Self::Accept => "候任统筹未在期限内确认交接包",
        })
    }
}
impl std::error::Error for Deadline {}

fn check_deadline(
    at: u64,
    progress: u64,
    last_delivered: Option<u64>,
) -> std::result::Result<(), Deadline> {
    if let Some(last) = last_delivered {
        if at.saturating_sub(last) >= ACCEPT_MS {
            return Err(Deadline::Accept);
        }
    } else if at.saturating_sub(progress) >= DELIVERY_IDLE_MS {
        return Err(Deadline::Delivery);
    }
    Ok(())
}

pub(super) fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/teams/{id}/leader-leave", post(start))
        .route("/teams/{id}/leader-leave/drafts/generate", post(generate))
        .route(
            "/teams/{id}/leader-leave/drafts/current",
            get(draft).put(put_draft),
        )
        .route(
            "/teams/{id}/leader-leave/{term}",
            get(detail).patch(change_until),
        )
        .route("/teams/{id}/leader-leave/{term}/return", post(return_now))
}

impl IntoResponse for HandoffError {
    fn into_response(self) -> Response {
        (self.status, Json(self.to_json())).into_response()
    }
}
type Reply<T = Value> = std::result::Result<T, HandoffError>;

fn error(status: HttpStatus, code: &'static str, text: &'static str) -> HandoffError {
    HandoffError::new(status, code, text)
}
fn stale() -> HandoffError {
    error(
        HttpStatus::CONFLICT,
        "stale_revision",
        "交接内容已变化，请刷新后重试",
    )
}
fn missing() -> HandoffError {
    error(
        HttpStatus::NOT_FOUND,
        "leave_not_found",
        "未找到统筹休假记录",
    )
}
fn conflict() -> HandoffError {
    error(
        HttpStatus::CONFLICT,
        "request_conflict",
        "同一请求的内容已变化，请重新操作",
    )
}
fn invalid_launch() -> HandoffError {
    error(
        HttpStatus::BAD_REQUEST,
        "unsupported_launch",
        "所选 CLI 不支持这组启动选项",
    )
}
fn validate_until(until: Option<u64>) -> Reply<()> {
    if until.is_some_and(|at| at <= now() || at > i64::MAX as u64) {
        return Err(error(
            HttpStatus::BAD_REQUEST,
            "invalid_until",
            "回归时间必须晚于当前时间",
        ));
    }
    Ok(())
}
async fn work<T: Send + 'static>(f: impl FnOnce() -> Reply<T> + Send + 'static) -> Reply<T> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|err| HandoffError::from(anyhow::Error::from(err)))?
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct InputControl {
    page: Option<String>,
    owner_key: Option<String>,
}
impl InputControl {
    fn auth<'a>(&'a self, credential: &'a Credential) -> LeaderInputAuth<'a> {
        LeaderInputAuth {
            credential_id: &credential.id,
            page: self.page.as_deref(),
            owner_key: self.owner_key.as_deref(),
            freshly_woken: false,
        }
    }
    fn draft_auth(self, credential: Credential) -> DraftInputAuth {
        DraftInputAuth {
            credential_id: credential.id,
            page: self.page,
            owner_key: self.owner_key,
        }
    }
}
#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Selection {
    agent: String,
    profile_id: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    approval_mode: Option<String>,
    speed: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    context_window: Option<u64>,
    #[serde(default)]
    args: Vec<String>,
}
impl Selection {
    fn validate(&self, sessions: &Manager) -> Reply<()> {
        let agent = sessions
            .agent(&self.agent)
            .ok()
            .filter(|agent| agent.available)
            .ok_or_else(invalid_launch)?;
        let cli = agent.kind.cli().ok_or_else(invalid_launch)?;
        crate::sessions::check_window(self.context_window).map_err(|_| invalid_launch())?;
        if cli
            .check_leader_handoff_profile(self.effort.as_deref(), self.approval_mode.as_deref())
            .is_err()
            || !fresh_args(&self.args, cli.leader_handoff_start_flags())
            || (self.speed.is_some()
                && !self
                    .args
                    .iter()
                    .any(|arg| arg == "--fast-mode" || arg.starts_with("service_tier=")))
            || sessions.native.harnesses.of(&self.agent).is_none()
            || self
                .profile_id
                .as_ref()
                .is_some_and(|id| !agent.profiles.iter().any(|p| &p.id == id))
            || self
                .speed
                .as_deref()
                .is_some_and(|speed| !matches!(speed, "fast" | "standard"))
            || [
                self.model.as_deref(),
                self.effort.as_deref(),
                self.approval_mode.as_deref(),
            ]
            .into_iter()
            .flatten()
            .any(|s| s.trim().is_empty())
            || ((self.model.is_some()
                || self.effort.is_some()
                || self.approval_mode.is_some()
                || self.speed.is_some())
                && self.args.is_empty())
        {
            return Err(invalid_launch());
        }
        Ok(())
    }
}

// 僅接受啟動畫面可產生的旗標形狀，避免原生 resume、fork 或非互動子命令進入候任席。
fn fresh_args(args: &[String], allowed: &[&str]) -> bool {
    if args.len() > 64
        || args
            .iter()
            .any(|arg| arg.len() > 4096 || arg.contains('\0'))
    {
        return false;
    }
    let mut args = args.iter().map(String::as_str);
    while let Some(flag) = args.next() {
        if !allowed.contains(&flag) {
            return false;
        }
        match flag {
            "--mode=" | "--approve-for-me" => (),
            "--model" | "-m" | "--effort" | "--permission-mode" | "--mode" | "--fast-mode"
            | "--sandbox" | "-s" | "--ask-for-approval" | "-a" => {
                if !args
                    .next()
                    .is_some_and(|value| !value.is_empty() && !value.starts_with('-'))
                {
                    return false;
                }
            }
            "--autocompact" => {
                if !args.next().is_some_and(|value| {
                    value
                        .parse::<u64>()
                        .is_ok_and(|w| (32000..=10000000).contains(&w))
                }) {
                    return false;
                }
            }
            "-c" | "--config" => {
                if !args.next().is_some_and(|value| {
                    value
                        .strip_prefix("model_reasoning_effort=\"")
                        .and_then(|value| value.strip_suffix('"'))
                        .is_some_and(|value| {
                            !value.is_empty()
                                && value.len() <= 16
                                && value.bytes().all(|byte| byte.is_ascii_lowercase())
                        })
                        || matches!(value, "service_tier=\"fast\"" | "service_tier=\"default\"")
                        || value
                            .strip_prefix("model_context_window=")
                            .and_then(|v| v.parse::<u64>().ok())
                            .is_some_and(|w| (32000..=10000000).contains(&w))
                }) {
                    return false;
                }
            }
            _ => return false,
        }
    }
    true
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Start {
    request_id: String,
    expected_epoch: u64,
    #[serde(deserialize_with = "required_until")]
    until: Option<u64>,
    #[serde(flatten)]
    selection: Selection,
    draft_id: Option<String>,
    draft_revision: Option<u64>,
    #[serde(flatten, skip_serializing)]
    control: InputControl,
}
fn required_until<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<u64>, D::Error> {
    Option::deserialize(d)
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Return {
    request_id: String,
    expected_epoch: u64,
    expected_revision: u64,
    draft_id: Option<String>,
    draft_revision: Option<u64>,
    #[serde(flatten, skip_serializing)]
    control: InputControl,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Until {
    request_id: String,
    expected_revision: u64,
    #[serde(deserialize_with = "required_until")]
    until: Option<u64>,
    #[serde(flatten, skip_serializing)]
    control: InputControl,
}

fn fingerprint(kind: &str, term: Option<&str>, body: &impl Serialize) -> Reply<String> {
    use sha2::{Digest, Sha256};
    let bytes = serde_json::to_vec(&(kind, term, body)).map_err(anyhow::Error::from)?;
    Ok(format!("{:x}", Sha256::digest(bytes)))
}
fn receipt(db: &Connection, team: &str, id: &str, fp: &str) -> Reply<Option<Value>> {
    if id.trim().is_empty() || id.len() > 200 {
        return Err(error(
            HttpStatus::BAD_REQUEST,
            "invalid_input",
            "请求编号格式有误",
        ));
    }
    let former: Option<(String,String)> = db.query_row("SELECT fingerprint,response_json FROM team_leader_leave_receipts WHERE team_id=?1 AND request_id=?2", params![team,id], |r| Ok((r.get(0)?,r.get(1)?))).optional()?;
    if let Some((old, json)) = former {
        if old != fp {
            return Err(conflict());
        }
        return Ok(Some(
            serde_json::from_str(&json).map_err(anyhow::Error::from)?,
        ));
    }
    if db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_handoff_draft_requests WHERE team_id=?1 AND request_id=?2)",params![team,id],|r|r.get::<_,bool>(0))? { return Err(conflict()); }
    Ok(None)
}
fn save_receipt(db: &Connection, team: &str, id: &str, fp: &str, value: &Value) -> Result<()> {
    db.execute(
        "INSERT INTO team_leader_leave_receipts VALUES (?1,?2,?3,?4)",
        params![team, id, fp, value.to_string()],
    )?;
    Ok(())
}
fn accepted(transfer: &Transfer) -> Value {
    json!({"termId":transfer.term_id,"phase":transfer.direction.phase(),"revision":transfer.revision,"leadershipEpoch":transfer.epoch})
}
fn begin(
    state: &AppState,
    req: Request<'_>,
    control: Control<'_>,
    selection: Option<&Selection>,
    draft_ref: (Option<&str>, Option<u64>),
    scheduled: bool,
) -> Reply<Value> {
    let team = req.team_id;
    let id = req.request_id;
    let fp = req.fingerprint;
    if let Some(value) = receipt(&state.store.0.lock().unwrap(), team, id, fp)? {
        return Ok(value);
    }
    validate_until(req.until)?;
    if let Some(selection) = selection {
        selection.validate(&state.sessions)?;
        let view = leadership::load(&state.store, team)?;
        if let Some(source) = view
            .effective_leader_session_id
            .as_deref()
            .filter(|_| view.leader_vacation.is_none() && view.leadership_epoch == req.epoch)
        {
            if !state
                .sessions
                .work_dir(source)
                .ok()
                .flatten()
                .is_some_and(|dir| dir.is_dir())
            {
                return Err(error(
                    HttpStatus::CONFLICT,
                    "launch_failed",
                    "原统筹工作目录不可用",
                ));
            }
            if !state.sessions.handoff_launch_has_space() {
                return Err(error(
                    HttpStatus::CONFLICT,
                    "launch_failed",
                    "当前会话连接已达上限，请结束或断开部分会话",
                ));
            }
        }
    }
    let transfer = handover::freeze_validated(
        &state.sessions,
        &state.store,
        req,
        control,
        |db, transfer| {
            let note = note_to_freeze(db, transfer, draft_ref.0, draft_ref.1, scheduled)?;
            let target = selection.map(|_| Uuid::new_v4().to_string());
            let launch = selection.map(serde_json::to_string).transpose()?;
            db.execute("INSERT INTO team_leader_leave_work(operation_id,team_id,launch_json,target_session_id,started_at) VALUES (?1,?2,?3,?4,?5)", params![transfer.id,team,launch,target,now()])?;
            if transfer.direction == HandoffDirection::Outbound {
                db.execute("UPDATE team_leader_terms SET deputy_session_id=?2,manual_note=?3 WHERE term_id=?1",params![transfer.term_id,target,note])?;
            } else {
                db.execute(
                    "UPDATE team_leader_terms SET return_note=?2 WHERE term_id=?1",
                    params![transfer.term_id, note],
                )?;
                insert_event(
                    db,
                    team,
                    "leader_return_requested",
                    Some(&transfer.source),
                    None,
                    json!({"termId":transfer.term_id,"direction":"inbound","epoch":transfer.epoch,"revision":transfer.revision}),
                )?;
            }
            db.execute(
                "DELETE FROM team_leader_leave_results WHERE team_id=?1 AND term_id=?2",
                params![team, transfer.term_id],
            )?;
            save_receipt(db, team, id, fp, &accepted(transfer))
        },
    )?;
    Ok(accepted(&transfer))
}

async fn start(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(team): Path<String>,
    Json(body): Json<Start>,
) -> Reply<(HttpStatus, Json<Value>)> {
    let value = work(move || {
        let fp = fingerprint("start", None, &body)?;
        begin(
            &state,
            Request {
                team_id: &team,
                request_id: &body.request_id,
                fingerprint: &fp,
                epoch: body.expected_epoch,
                direction: HandoffDirection::Outbound,
                term_id: None,
                revision: None,
                until: body.until,
            },
            Control::Device(body.control.auth(&credential)),
            Some(&body.selection),
            (body.draft_id.as_deref(), body.draft_revision),
            false,
        )
    })
    .await?;
    Ok((HttpStatus::ACCEPTED, Json(value)))
}
async fn return_now(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((team, term)): Path<(String, String)>,
    Json(body): Json<Return>,
) -> Reply<(HttpStatus, Json<Value>)> {
    let value = work(move || {
        let fp = fingerprint("return", Some(&term), &body)?;
        begin(
            &state,
            Request {
                team_id: &team,
                request_id: &body.request_id,
                fingerprint: &fp,
                epoch: body.expected_epoch,
                direction: HandoffDirection::Inbound,
                term_id: Some(&term),
                revision: Some(body.expected_revision),
                until: None,
            },
            Control::Device(body.control.auth(&credential)),
            None,
            (body.draft_id.as_deref(), body.draft_revision),
            false,
        )
    })
    .await?;
    Ok((HttpStatus::ACCEPTED, Json(value)))
}

#[derive(Deserialize)]
struct Cursor {
    cursor: Option<String>,
}
async fn detail(
    State(state): State<Arc<AppState>>,
    Path((team, term)): Path<(String, String)>,
    Query(query): Query<Cursor>,
) -> Reply<Json<Value>> {
    work(move || term_detail(&state.store, &team, &term, query.cursor.as_deref()))
        .await
        .map(Json)
}
fn term_detail(store: &Store, team: &str, term: &str, cursor: Option<&str>) -> Reply<Value> {
    let db = store.0.lock().unwrap();
    let Some((
        phase,
        revision,
        until,
        request,
        handoff_revision,
        ended,
        since,
        primary,
        deputy,
        epoch,
        holder,
        closing_error,
    )) = db
        .query_row(
            "SELECT phase,revision,until_ms,start_request_id,handoff_revision,ended_at,started_at,
                primary_session_id,deputy_session_id,epoch,effective_holder_id,error_code
         FROM team_leader_terms WHERE team_id=?1 AND term_id=?2",
            params![team, term],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, u64>(1)?,
                    r.get::<_, Option<u64>>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, u64>(4)?,
                    r.get::<_, Option<u64>>(5)?,
                    r.get::<_, Option<u64>>(6)?,
                    r.get::<_, String>(7)?,
                    r.get::<_, Option<String>>(8)?,
                    r.get::<_, u64>(9)?,
                    r.get::<_, Option<String>>(10)?,
                    r.get::<_, Option<String>>(11)?,
                ))
            },
        )
        .optional()?
    else {
        return Err(missing());
    };
    let phase = if ended.is_none() {
        phase.as_str()
    } else {
        match closing_error.as_deref() {
            Some("archived") => "archived",
            Some(_) => "failed",
            None => "returned",
        }
    };
    let view = leadership::effective_leader(&db, team)?;
    let (leadership_epoch, effective) = if ended.is_some() {
        (epoch, holder)
    } else {
        (view.leadership_epoch, view.effective_leader_session_id)
    };
    let result: Option<String> = db
        .query_row(
            "SELECT data FROM team_leader_leave_results WHERE team_id=?1 AND term_id=?2",
            params![team, term],
            |r| r.get(0),
        )
        .optional()?;
    let handoff = match show_handoff_page_conn(&db, team, None, term, cursor) {
        Ok(page) if page.revision == handoff_revision => {
            serde_json::to_value(page).map_err(anyhow::Error::from)?
        }
        Ok(_) => Value::Null,
        Err(e) if e.code == "leave_not_found" => Value::Null,
        Err(e) => return Err(e),
    };
    Ok(
        json!({"termId":term,"phase":phase,"revision":revision,"until":until,"startRequestId":request,"handoffRevision":handoff_revision,"endedAt":ended,"since":since,"primaryLeaderSessionId":primary,"deputySessionId":deputy,"leadershipEpoch":leadership_epoch,"effectiveLeaderSessionId":effective,"handoff":handoff,"lastResult":result.and_then(|data|serde_json::from_str::<Value>(&data).ok())}),
    )
}

async fn change_until(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path((team, term)): Path<(String, String)>,
    Json(body): Json<Until>,
) -> Reply<Json<Value>> {
    work(move || {
        let fp = fingerprint("until",Some(&term),&body)?;
        if let Some(value) = receipt(&state.store.0.lock().unwrap(),&team,&body.request_id,&fp)? { return Ok(value); }
        validate_until(body.until)?;
        let locks = team_locks(&team);
        let _write = hold(&locks.write);
        let view = leadership::load(&state.store,&team)?;
        let runtime = view.effective_leader_session_id.as_deref().and_then(|sid| running_runtime(&state.sessions,sid)).ok_or_else(stale)?;
        runtime.with_handover_control(Some(body.control.auth(&credential)),|| -> Reply<Value> {
            let mut db = state.store.0.lock().unwrap();
            let tx = db.transaction()?;
            if let Some(value) = receipt(&tx,&team,&body.request_id,&fp)? { return Ok(value); }
            let route = view.route(&team).ok_or_else(stale)?;
            route.require(&tx)?;
            if tx.execute("UPDATE team_leader_terms SET until_ms=?4,revision=revision+1 WHERE team_id=?1 AND term_id=?2 AND revision=?3 AND phase='active' AND ended_at IS NULL",params![team,term,body.expected_revision,body.until])? != 1 { return Err(stale()); }
            tx.execute("UPDATE team_members SET vacation_until=?3 WHERE team_id=?1 AND session_id=(SELECT primary_session_id FROM team_leader_terms WHERE term_id=?2)",params![team,term,body.until])?;
            let value = json!({"leaderVacation":leadership::effective_leader(&tx,&team)?.leader_vacation});
            save_receipt(&tx,&team,&body.request_id,&fp,&value)?;
            tx.commit()?;
            bump_revision();
            Ok(value)
        }).map_err(|err| HandoffError::from(anyhow::Error::from(err)))?
    }).await.map(Json)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Draft {
    direction: HandoffDirection,
    term_id: Option<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DraftWrite {
    request_id: String,
    #[serde(flatten)]
    draft: Draft,
    expected_epoch: u64,
    expected_draft_revision: Option<u64>,
    text: Option<String>,
    #[serde(flatten)]
    control: InputControl,
}
async fn draft(
    State(state): State<Arc<AppState>>,
    Path(team): Path<String>,
    Query(q): Query<Draft>,
) -> Reply<Json<Value>> {
    work(move || Ok(json!({"draft":get_current_draft(&state.store,&team,q.direction,q.term_id.as_deref(),now())?}))).await.map(Json)
}
async fn generate(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(team): Path<String>,
    Json(body): Json<DraftWrite>,
) -> Reply<(HttpStatus, Json<GenerateDraftResult>)> {
    let result = work(move || {
        generate_draft(
            &state,
            &team,
            GenerateDraftRequest {
                request_id: body.request_id,
                direction: body.draft.direction,
                term_id: body.draft.term_id,
                expected_epoch: body.expected_epoch,
                expected_draft_revision: body.expected_draft_revision,
                auth: body.control.draft_auth(credential),
            },
        )
    })
    .await?;
    Ok((HttpStatus::ACCEPTED, Json(result)))
}
async fn put_draft(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    Path(team): Path<String>,
    Json(body): Json<DraftWrite>,
) -> Reply<Json<Value>> {
    work(move || {
        let invalid = || error(HttpStatus::BAD_REQUEST,"invalid_input","请提供交接说明及版本");
        Ok(json!({"draft":put_current_draft(&state,&team,PutDraftRequest {request_id:body.request_id,direction:body.draft.direction,term_id:body.draft.term_id,expected_epoch:body.expected_epoch,expected_draft_revision:body.expected_draft_revision.ok_or_else(invalid)?,text:body.text.ok_or_else(invalid)?,auth:body.control.draft_auth(credential)})?}))
    }).await.map(Json)
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Segment {
    operation: String,
    term_id: String,
    direction: HandoffDirection,
    revision: u64,
    index: usize,
    total: usize,
}
fn segment(notice: &TeamNoticeDelivery) -> Result<Option<Segment>> {
    notice
        .payload
        .get("leaderHandoff")
        .map(|value| serde_json::from_value(value.clone()).map_err(Into::into))
        .transpose()
}

/// 終端寫完到佇列移除之間若重啟，已落盤的收據比佇列上殘留的 Sending 更新。
pub(crate) fn discard_reattached_segment(
    store: &Store,
    notice: &TeamNoticeDelivery,
) -> Result<bool> {
    let Some(part) = segment(notice)? else {
        return Ok(false);
    };
    let db = store.0.lock().unwrap();
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_leave_work WHERE operation_id=?1 AND delivered_segments>?2) OR EXISTS(SELECT 1 FROM team_leader_handoffs WHERE term_id=?3 AND direction=?4 AND revision=?5 AND last_segment_delivered_at IS NOT NULL) OR EXISTS(SELECT 1 FROM team_leader_transfers WHERE id=?1 AND term_id=?3 AND state IN ('rolledBack','rollbackPending','withdrawn'))",params![part.operation,part.index,part.term_id,part.direction.as_str(),part.revision],|r|r.get(0))?)
}

/// 寫入意圖先於終端輸入落盤；重啟遇到未結案的意圖時回滾，避免重貼。
pub(crate) fn begin_delivery(
    store: &Store,
    session: &str,
    queue_id: &str,
    notice: &TeamNoticeDelivery,
) -> Result<bool> {
    let Some(part) = segment(notice)? else {
        if notice.payload["leaderHandoffDraft"] != true {
            return Ok(true);
        }
        let db = store.0.lock().unwrap();
        return Ok(leadership::effective_leader(&db,&notice.team_id)?.is_effective(session) && db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_handoff_drafts d JOIN teams t ON t.id=d.team_id WHERE d.team_id=?1 AND d.draft_id=?2 AND d.prompt_queue_id=?3 AND d.author_session_id=?4 AND d.state='writing' AND d.delivered_at IS NULL AND d.expires_at>?5 AND t.status='active')",params![notice.team_id,notice.payload["draftId"].as_str(),queue_id,session,now()],|r|r.get(0))?);
    };
    let db = store.0.lock().unwrap();
    if part.index >= part.total {
        return Ok(false);
    }
    Ok(db.execute("UPDATE team_leader_leave_work SET writing_queue_id=?3 WHERE operation_id=?1 AND target_session_id=?2 AND writing_queue_id IS NULL AND delivered_segments=?4 AND segments=?5 AND (delivered_segments+1 != segments OR last_queue_id=?3) AND EXISTS(SELECT 1 FROM team_leader_transfers x JOIN teams t ON t.id=x.team_id WHERE x.id=?1 AND x.term_id=?6 AND x.direction=?7 AND x.handoff_revision=?8 AND x.state='frozen' AND t.status='active')",params![part.operation,session,queue_id,part.index,part.total,part.term_id,part.direction.as_str(),part.revision])? == 1)
}

/// 只有依序寫入的末段能建立接受期限。草稿提示也在實際寫入後才更新。
pub(crate) fn delivered(
    store: &Store,
    queue_id: &str,
    notice: &TeamNoticeDelivery,
    at: u64,
) -> Result<bool> {
    if let Some(part) = segment(notice)? {
        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        anyhow::ensure!(tx.execute("UPDATE team_leader_leave_work SET delivered_segments=delivered_segments+1,writing_queue_id=NULL,last_progress_at=?4 WHERE operation_id=?1 AND writing_queue_id=?2 AND delivered_segments=?3",params![part.operation,queue_id,part.index,at])?==1,"找不到交接写入意图");
        if part.index + 1 == part.total {
            anyhow::ensure!(
                mark_last_segment_delivered_in(
                    &tx,
                    &part.term_id,
                    part.direction,
                    part.revision,
                    queue_id,
                    at
                )?,
                "找不到交接包快照"
            );
        }
        tx.commit()?;
        if part.index + 1 == part.total {
            bump_revision();
        } else {
            wake_poller();
        }
        return Ok(true);
    }
    if notice.payload["leaderHandoffDraft"] == true {
        if let Some(id) = notice.payload["draftId"].as_str() {
            mark_draft_prompt_delivered(store, &notice.team_id, id, at)?;
            bump_revision();
        }
        return Ok(true);
    }
    Ok(false)
}

struct Pending {
    launch: Option<String>,
    target: Option<String>,
    progress: Option<u64>,
    queued: Option<u64>,
    segments: usize,
    delivered: usize,
    writing: Option<String>,
    target_owned: bool,
}
fn pending(db: &Connection, id: &str) -> Result<Option<Pending>> {
    Ok(db.query_row("SELECT launch_json,target_session_id,COALESCE(last_progress_at,queued_at),queued_at,segments,delivered_segments,writing_queue_id,target_owned FROM team_leader_leave_work WHERE operation_id=?1",[id],|r|Ok(Pending {launch:r.get(0)?,target:r.get(1)?,progress:r.get(2)?,queued:r.get(3)?,segments:r.get(4)?,delivered:r.get(5)?,writing:r.get(6)?,target_owned:r.get(7)?})).optional()?)
}
fn require_frozen(db: &Connection, x: &Transfer) -> Result<()> {
    anyhow::ensure!(db.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_transfers x JOIN teams t ON t.id=x.team_id JOIN team_leader_terms l ON l.term_id=x.term_id WHERE x.id=?1 AND x.state='frozen' AND l.ended_at IS NULL AND l.handoff_revision=x.handoff_revision AND t.status='active')",[&x.id],|r|r.get::<_,bool>(0))?,"交接已撤回");
    Ok(())
}

fn candidate(state: &AppState, x: &Transfer, w: &Pending) -> Result<String> {
    let locks = team_locks(&x.team_id);
    let team = load_team(&state.store, &x.team_id)?.context("团队已删除")?;
    require_frozen(&state.store.0.lock().unwrap(), x)?;
    if x.direction == HandoffDirection::Outbound {
        let id = w.target.as_ref().context("没有候任会话编号")?;
        if running_runtime(&state.sessions, id).is_none() {
            anyhow::ensure!(state.store.session(id).is_err(), "候任统筹会话已经退出");
            let choice: Selection =
                serde_json::from_str(w.launch.as_deref().context("没有候任启动设置")?)?;
            let cwd = state
                .sessions
                .work_dir(&x.source)?
                .context("原统筹没有工作目录")?
                .canonicalize()?;
            let request = Launch {
                project_id: team.project_id,
                agent: choice.agent,
                args: choice.args,
                title: Some(member_session_name(&team.name, "临时统筹")),
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: None,
                worktree: None,
                fork_of: None,
                parent: None,
                compare: None,
                profile: choice.profile_id,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                ..Default::default()
            };
            let candidate_team = SessionTeam {
                team_id: team.id.clone(),
                team_name: team.name.clone(),
                member_name: "临时统筹".to_string(),
            };
            state.sessions.create_handoff_candidate_with_window(
                request,
                cwd,
                team_env(&x.team_id, "acting_leader"),
                id.clone(),
                Some(candidate_team),
                choice.context_window,
            )?;
        }
        if let Err(err) = register_deputy(state, x, id) {
            try_sync_session_teams(&state.sessions, &state.store);
            return Err(err);
        }
        return Ok(id.clone());
    }
    let primary = leadership::load(&state.store, &x.team_id)?
        .primary_leader_session_id
        .context("找不到原统筹会话")?;
    let (target, owned) = if let Some(target) = &w.target {
        (target.clone(), w.target_owned)
    } else {
        let running = running_runtime(&state.sessions, &primary).is_some();
        let target = if running {
            primary.clone()
        } else {
            Uuid::new_v4().to_string()
        };
        let _write = hold(&locks.write);
        let db = state.store.0.lock().unwrap();
        require_frozen(&db, x)?;
        db.execute("UPDATE team_leader_leave_work SET target_session_id=?2,target_owned=?3 WHERE operation_id=?1", params![x.id,target,!running])?;
        (target, !running)
    };
    if running_runtime(&state.sessions, &target).is_none() {
        anyhow::ensure!(
            owned && state.store.session(&target).is_err(),
            "原统筹会话已经退出"
        );
        let resumed = state.sessions.resume_handoff_seat(
            &primary,
            team_env(&x.team_id, "leader"),
            target.clone(),
        )?;
        anyhow::ensure!(resumed.id == target, "恢复的会话不是本次候任");
    }
    let _write = hold(&locks.write);
    require_frozen(&state.store.0.lock().unwrap(), x)?;
    if primary != target && owned {
        let old = state.store.session(&primary)?;
        let resumed = state.store.session(&target)?;
        anyhow::ensure!(
            resumed.replaces.as_deref() == Some(primary.as_str())
                && old.agent_session_id.is_some()
                && resumed.agent_session_id == old.agent_session_id,
            "恢复的会话不是原统筹的原生对话"
        );
        let current = leadership::load(&state.store, &x.team_id)?;
        if current.primary_leader_session_id.as_deref() == Some(primary.as_str()) {
            replace_member_session(&state.store, &x.team_id, &primary, &target)?;
        }
    }
    let db = state.store.0.lock().unwrap();
    require_frozen(&db, x)?;
    anyhow::ensure!(
        db.query_row(
            "SELECT primary_session_id=?2 FROM team_leader_terms WHERE term_id=?1",
            params![x.term_id, target],
            |r| r.get::<_, bool>(0)
        )?,
        "恢复的会话不是原统筹"
    );
    Ok(target)
}

fn register_deputy(state: &AppState, x: &Transfer, id: &str) -> Result<()> {
    let locks = team_locks(&x.team_id);
    let _write = hold(&locks.write);
    let db = state.store.0.lock().unwrap();
    require_frozen(&db, x)?;
    db.execute("INSERT OR IGNORE INTO team_members(team_id,session_id,display_name,role,use_worktree,sort_order,agent,args_json,profile,joined_at,role_prompt) SELECT ?1,?2,'临时统筹','acting_leader',0,0,json_extract(s.data,'$.agent'),COALESCE(json_extract(w.launch_json,'$.args'),'[]'),json_extract(s.data,'$.profile'),?4,m.role_prompt FROM team_members m JOIN sessions s ON s.id=?2 JOIN team_leader_leave_work w ON w.operation_id=?5 WHERE m.team_id=?1 AND m.session_id=?3 AND m.role='leader'",params![x.team_id,id,x.source,now(),x.id])?;
    anyhow::ensure!(db.query_row("SELECT EXISTS(SELECT 1 FROM team_members WHERE team_id=?1 AND session_id=?2 AND role='acting_leader')",params![x.team_id,id],|r|r.get::<_,bool>(0))?,"未能登记候任统筹");
    Ok(())
}
fn package(state: &AppState, x: &Transfer, target: &str) -> Result<HandoffPackage> {
    let load = || {
        load_handoff_package(
            &state.store.0.lock().unwrap(),
            &x.team_id,
            &x.term_id,
            Some(x.direction),
            Some(x.handoff_revision),
        )
    };
    if let Some(pkg) = load()? {
        anyhow::ensure!(pkg.target_session_id == target, "交接包的目标会话已变化");
        return Ok(pkg);
    }
    state.sessions.bind_handoff_source(&x.source)?;
    let summary = read_session_compact_summary_sync(&state.sessions, &state.store, &x.source);
    let (note, items) = {
        let db = state.store.0.lock().unwrap();
        require_frozen(&db, x)?;
        let note:String = db.query_row("SELECT CASE WHEN ?2='outbound' THEN manual_note ELSE return_note END FROM team_leader_terms WHERE term_id=?1",params![x.term_id,x.direction.as_str()],|r|r.get(0))?;
        (note, handover::staged(&db, x)?)
    };
    let accepted_pending_deliveries = items
        .into_iter()
        .map(|item| AcceptedDeliveryItem {
            source: "queue".into(),
            id: item.id,
            session_id: Some(x.source.clone()),
            state: "pending".into(),
            summary: redact_sensitive_text(&item.text)
                .chars()
                .take(200)
                .collect(),
        })
        .collect();
    // 交接包送給接任的會話：命令照它的殼層寫。
    let shell = shell_of(&state.sessions, target);
    let introduction = if x.direction == HandoffDirection::Outbound {
        let team = load_team(&state.store, &x.team_id)?.context("团队已删除")?;
        let members = load_members(&state.store, &x.team_id)?;
        let added = state.sessions.added_agents();
        let others = members
            .iter()
            .filter(|m| !leadership::is_leadership_seat(&m.role))
            .map(|m| {
                (
                    m.display_name.clone(),
                    crate::agents::defs::name_of(&m.agent, &added),
                    m.use_worktree && team.auto_worktree,
                    role_summary(m.role_prompt.as_deref()),
                )
            })
            .collect::<Vec<_>>();
        let mut brief = leader_briefing(
            &team.name,
            &others,
            &command_base(&state.sessions, shell),
            shell,
            team.notify_leader,
        );
        if brief.chars().count() > 3000 {
            let mut compact = others;
            for (_, _, _, role) in &mut compact {
                role.clear();
            }
            brief = leader_briefing(
                &team.name,
                &compact,
                shell.server_from_env(),
                shell,
                team.notify_leader,
            );
        }
        let role = members
            .iter()
            .find(|m| m.session_id == x.source)
            .and_then(|m| m.role_prompt.as_deref())
            .unwrap_or_default();
        format!(
            "{}\n{role}\n\n{}",
            super::headers::ROLE,
            brief.trim_end_matches(notice::USER_LINE).trim_end()
        )
    } else {
        String::new()
    };
    let approvals = collect_live_pending_approvals(state, &x.team_id)?;
    let package = create_handoff_snapshot_with_briefing(
        &state.store,
        CreateHandoffRequest {
            team_id: x.team_id.clone(),
            term_id: x.term_id.clone(),
            direction: x.direction,
            revision: x.handoff_revision,
            as_of_seq: i64::try_from(x.checkpoint_seq)?,
            source_session_id: x.source.clone(),
            target_session_id: target.into(),
            note,
            accepted_pending_deliveries,
        },
        summary,
        approvals,
        &introduction,
        shell,
        now(),
    )?;
    bump_revision();
    Ok(package)
}

fn enqueue_package(state: &AppState, x: &Transfer, pkg: &HandoffPackage) -> Result<()> {
    let locks = team_locks(&x.team_id);
    let _write = hold(&locks.write);
    let rt =
        running_runtime(&state.sessions, &pkg.target_session_id).context("候任统筹会话未在运行")?;
    let texts = &pkg.segments;
    let total = texts.len();
    anyhow::ensure!(
        (1..=MAX_SEGMENTS).contains(&total)
            && texts.iter().all(|s| s.chars().count() <= MAX_SEGMENT_CHARS),
        "交接包分段超出限制"
    );
    let mut queue = rt.queue.lock().unwrap();
    queue.push_handoff_group(&texts,now(),|index| TeamNoticeDelivery { team_id:x.team_id.clone(), payload:json!({"leaderHandoff":Segment {operation:x.id.clone(),term_id:x.term_id.clone(),direction:x.direction,revision:x.handoff_revision,index,total}}) },|db,added| {
        require_frozen(db,x)?;
        anyhow::ensure!(db.execute("UPDATE team_leader_leave_work SET queued_at=?2,last_queue_id=?3,segments=?4,last_progress_at=?2 WHERE operation_id=?1 AND queued_at IS NULL AND target_session_id=?5",params![x.id,now(),added.last().context("交接包没有内容")?.id,total,pkg.target_session_id])?==1,"该交接包已入列");
        Ok(())
    })?;
    drop(queue);
    rt.touch();
    state.sessions.changed.notify_waiters();
    bump_revision();
    Ok(())
}

fn active_transfer(
    state: &AppState,
    x: &Transfer,
    w: &Pending,
    clock: impl Fn() -> u64,
) -> Result<()> {
    if x.state == "rollbackPending" {
        return complete_rollback(state, x);
    }
    if w.queued.is_none() {
        anyhow::ensure!(
            running_runtime(&state.sessions, &x.source).is_some(),
            "提供交接的统筹会话已经退出"
        );
        let target = candidate(state, x, w).context("候任统筹无法启动")?;
        return enqueue_package(state, x, &package(state, x, &target)?);
    }
    let target = w.target.as_deref().context("交接包缺少候任会话")?;
    let pkg = load_handoff_package(
        &state.store.0.lock().unwrap(),
        &x.team_id,
        &x.term_id,
        Some(x.direction),
        Some(x.handoff_revision),
    )?
    .context("找不到已入列的交接包")?;
    let rt = running_runtime(&state.sessions, target).context("候任统筹会话已经退出")?;
    if pkg.accepted_at.is_some() {
        handover::finish(
            &state.sessions,
            &state.store,
            &x.id,
            Resolution::Commit { target },
            None,
            |db, x| {
                verify_accepted_in_tx(
                    db,
                    &x.team_id,
                    &x.term_id,
                    x.direction,
                    x.handoff_revision,
                    target,
                )?;
                db.execute(
                    "UPDATE team_leader_leave_work SET cleanup_session_id=?2 WHERE operation_id=?1",
                    params![x.id, x.source],
                )?;
                let kind = if x.direction == HandoffDirection::Outbound {
                    write_briefed(db, &x.team_id, target, Some(now()))?;
                    "leader_leave_started"
                } else {
                    "leader_returned"
                };
                insert_event(
                    db,
                    &x.team_id,
                    kind,
                    Some(target),
                    None,
                    json!({"termId":x.term_id,"direction":x.direction.as_str(),"epoch":x.epoch+1,"revision":x.revision+1}),
                )?;
                Ok(())
            },
        )?;
        return Ok(());
    }
    anyhow::ensure!(
        running_runtime(&state.sessions, &x.source).is_some(),
        "提供交接的统筹会话已经退出"
    );
    if pkg.last_segment_delivered_at.is_some() {
        check_deadline(clock(), 0, pkg.last_segment_delivered_at)?;
    } else {
        let queue = rt.queue.lock().unwrap();
        let db = state.store.0.lock().unwrap();
        let w = pending(&db, &x.id)?.context("交接写入状态不存在")?;
        // 只核對沒有收據的分段。佇列的最末段可能還未從 Sending 移除。
        if w.delivered == w.segments {
            return Ok(());
        }
        let remaining = queue
            .items()
            .iter()
            .filter(|item| belongs(item, &x.id) && is_remaining(item, w.delivered))
            .collect::<Vec<_>>();
        // 入列與寫入意圖分開持久化。若沒有存活的寫入者，不能猜測上次寫入結果。
        if let Some(writing) = &w.writing {
            anyhow::ensure!(
                remaining
                    .iter()
                    .any(|item| &item.id == writing && item.state == Delivery::Sending),
                "交接消息的写入结果未确认"
            );
        }
        anyhow::ensure!(
            remaining.iter().all(|item| item.state != Delivery::Failed)
                && remaining.len() == w.segments.saturating_sub(w.delivered),
            "交接消息未能完整送达"
        );
        check_deadline(clock(), w.progress.context("交接包缺少入列时间")?, None)?;
    }
    Ok(())
}
fn belongs(item: &Queued, op: &str) -> bool {
    item.team_notice
        .as_ref()
        .is_some_and(|n| n.payload["leaderHandoff"]["operation"] == op)
}
fn is_remaining(item: &Queued, delivered: usize) -> bool {
    item.team_notice
        .as_ref()
        .and_then(|n| n.payload["leaderHandoff"]["index"].as_u64())
        .is_some_and(|i| i >= delivered as u64)
}

fn save_result(db: &Connection, team: &str, term: &str, e: &HandoffError) -> Result<()> {
    let at = now();
    let mut result = e.to_json();
    result["at"] = json!(at);
    if result.get("blockers").is_none() {
        result["blockers"] = json!([]);
    }
    db.execute("INSERT INTO team_leader_leave_results VALUES (?1,?2,?3,?4) ON CONFLICT(team_id,term_id) DO UPDATE SET at=excluded.at,data=excluded.data",params![team,term,at,result.to_string()])?;
    Ok(())
}

fn complete_rollback(state: &AppState, x: &Transfer) -> Result<()> {
    // 若來源已退出，保留 rollbackPending：同席恢復後才可釋出，勿發給其他會話。
    let source = leadership::load(&state.store, &x.team_id)?.effective_leader_session_id;
    if let Some(target) = source
        .as_deref()
        .filter(|sid| running_runtime(&state.sessions, sid).is_some())
    {
        handover::finish(
            &state.sessions,
            &state.store,
            &x.id,
            Resolution::Rollback {
                error_code: "handoff_failed",
            },
            Some(target),
            |_, _| Ok(()),
        )?;
    }
    Ok(())
}

fn rollback(state: &AppState, x: &Transfer, cause: &anyhow::Error, can_commit: bool) -> Result<()> {
    crate::log_warn!("统筹交接未完成（{}）：{cause:#}", x.id);
    let deadline = cause.downcast_ref::<Deadline>();
    let e = match deadline {
        Some(Deadline::Delivery) => error(
            HttpStatus::CONFLICT,
            "handoff_timeout",
            "交接包在期限内没有新的送达进展",
        ),
        Some(Deadline::Accept) => error(
            HttpStatus::CONFLICT,
            "handoff_timeout",
            "候任统筹未在期限内确认交接包",
        ),
        None if cause.is::<crate::sessions::NativeConflict>() => {
            // 只把可操作的對話衝突顯示在頁面；其他啟動錯誤仍只進日誌。
            let conflict = cause
                .downcast_ref::<crate::sessions::NativeConflict>()
                .unwrap();
            HandoffError::new(HttpStatus::CONFLICT, "handoff_failed", conflict.to_string())
        }
        None => error(
            HttpStatus::CONFLICT,
            "handoff_failed",
            "未能完成交接，仍由交接前的统筹当值",
        ),
    };
    handover::finish_with_rollback(
        &state.sessions,
        &state.store,
        &x.id,
        Resolution::Rollback { error_code: e.code },
        None,
        |_, _| Ok(()),
        |db, transfer| {
            let pkg = package_receipt(db, transfer)?;
            let accepted = pkg.as_ref().and_then(|p| p.accepted_at).is_some();
            if can_commit && accepted {
                return Err(TransferAdvanced.into());
            }
            if deadline.is_some() && !accepted {
                let last = pkg.and_then(|p| p.last_segment_delivered_at);
                let w = pending(db, &transfer.id)?.context("交接写入状态不存在")?;
                if check_deadline(now(), w.progress.unwrap_or_else(now), last).is_ok() {
                    return Err(TransferAdvanced.into());
                }
            }
            save_result(db, &transfer.team_id, &transfer.term_id, &e)
        },
    )?;
    Ok(())
}

#[derive(Debug)]
struct TransferAdvanced;
impl std::fmt::Display for TransferAdvanced {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("交接已有新的送达或确认收据")
    }
}
impl std::error::Error for TransferAdvanced {}

fn package_receipt(db: &Connection, x: &Transfer) -> Result<Option<HandoffPackage>> {
    Ok(load_handoff_package(
        db,
        &x.team_id,
        &x.term_id,
        Some(x.direction),
        Some(x.handoff_revision),
    )?)
}

struct Cleanup {
    op: String,
    team: String,
    phase: String,
    dir: String,
    session: Option<String>,
    owned: bool,
}

fn cleanup_rows(store: &Store) -> Result<Vec<Cleanup>> {
    let db = store.0.lock().unwrap();
    let mut stmt=db.prepare("SELECT x.id,x.team_id,x.state,x.direction,CASE WHEN x.state='committed' THEN w.cleanup_session_id ELSE w.target_session_id END,(x.direction='outbound' OR w.target_owned=1) FROM team_leader_leave_work w JOIN team_leader_transfers x ON w.operation_id=x.id WHERE (x.state='committed' AND w.cleanup_session_id IS NOT NULL) OR x.state IN ('withdrawn','rolledBack') OR (x.state='rollbackPending' AND w.target_session_id IS NOT NULL)")?;
    let mut rows = Vec::new();
    for row in stmt.query_map([], |r| {
        Ok(Cleanup {
            op: r.get(0)?,
            team: r.get(1)?,
            phase: r.get(2)?,
            dir: r.get(3)?,
            session: r.get(4)?,
            owned: r.get(5)?,
        })
    })? {
        match row {
            Ok(row) => rows.push(row),
            Err(error) => crate::log_warn!("无法读取统筹交接的收尾记录：{error:#}"),
        }
    }
    Ok(rows)
}

fn cleanup_one(state: &AppState, row: &Cleanup) -> Result<()> {
    let Cleanup {
        op,
        team,
        phase,
        dir,
        session,
        owned,
    } = row;
    let locks = team_locks(team);
    let Ok(_slow) = locks.slow.try_lock() else {
        return Ok(());
    };
    let _write = hold(&locks.write);
    let seat = leadership::load(&state.store, team)?;
    if let Some(id) = session {
        // 只撤回本次交接的殘留，已落盤的收據與交接包歷史保留。
        if phase != "committed" {
            if let Some(rt) = state.sessions.live_runtime(id) {
                if !rt
                    .queue
                    .lock()
                    .unwrap()
                    .withdraw_handoff(|item| belongs(item, op))?
                {
                    return Ok(());
                }
                rt.touch();
                state.sessions.changed.notify_waiters();
            }
        }
        if (*owned || phase == "committed") && !seat.is_effective(id) {
            if seat.is_frozen() {
                return Ok(());
            }
            if let Some(rt) = running_runtime(&state.sessions, id) {
                let stopped = rt.try_team_handoff(|| {
                    if phase == "committed" && !can_vacation_sleep(&rt, now()) {
                        return Ok(false);
                    }
                    state.sessions.terminate(id).map(|()| true)
                });
                if !stopped.transpose()?.unwrap_or(false) {
                    return Ok(());
                }
            }
            if *owned
                && phase != "committed"
                && dir == "inbound"
                && !state.sessions.detach_unadopted_handoff_replacement(id)?
            {
                // 程序仍在退出；下輪繼續收尾，勿讓恢復流程趁機開第二個程序。
                return Ok(());
            }
            if state.store.session(id).is_ok() {
                if phase != "committed" {
                    try_sync_session_teams(&state.sessions, &state.store);
                }
                set_member_sleeping(&state.store, team, id, Some(now()))?;
                if (phase == "committed" && dir == "inbound")
                    || (phase != "committed" && dir == "outbound")
                {
                    state.sessions.hide(id, true)?;
                }
                bump_revision();
            }
        }
    }
    let db = state.store.0.lock().unwrap();
    // 若同時已補完回滾，下次讀 rolledBack 即可刪除，不重做程序收尾。
    if phase == "rollbackPending" {
        db.execute(
            "UPDATE team_leader_leave_work SET target_session_id=NULL WHERE operation_id=?1",
            [op],
        )?;
    } else {
        db.execute(
            "DELETE FROM team_leader_leave_work WHERE operation_id=?1",
            [op],
        )?;
    }
    Ok(())
}

fn scheduled_returns(state: &AppState) -> Result<()> {
    let due = {
        let db = state.store.0.lock().unwrap();
        let mut stmt = db.prepare("SELECT x.team_id,x.term_id,x.epoch,x.revision,x.until_ms FROM team_leader_terms x JOIN teams t ON t.id=x.team_id WHERE x.phase='active' AND x.ended_at IS NULL AND x.until_ms<=?1 AND t.status='active' AND NOT EXISTS(SELECT 1 FROM team_leader_return_due d WHERE d.term_id=x.term_id AND d.until_ms=x.until_ms)")?;
        let rows = stmt
            .query_map([now()], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, u64>(2)?,
                    r.get::<_, u64>(3)?,
                    r.get::<_, u64>(4)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    for (team, term, epoch, revision, until) in due {
        let req = format!("scheduled:{term}:{until}");
        let result = begin(
            state,
            Request {
                team_id: &team,
                request_id: &req,
                fingerprint: &req,
                epoch,
                direction: HandoffDirection::Inbound,
                term_id: Some(&term),
                revision: Some(revision),
                until: None,
            },
            Control::ScheduledReturn,
            None,
            (None, None),
            true,
        );
        if let Err(error) = &result {
            if error.code != "leader_busy" {
                if !matches!(
                    error.code,
                    "handoff_retry"
                        | "stale_revision"
                        | "leave_in_progress"
                        | "leave_not_found"
                        | "return_not_due"
                        | "archived"
                ) {
                    crate::log_warn!("未能核对到期销假（{term}）：{error}");
                }
                continue;
            }
        }
        let mut db = state.store.0.lock().unwrap();
        let tx = db.transaction()?;
        if let Err(e) = result {
            if !tx.query_row("SELECT EXISTS(SELECT 1 FROM team_leader_terms x JOIN teams t ON t.id=x.team_id WHERE x.term_id=?1 AND x.ended_at IS NULL AND x.phase='active' AND x.revision=?2 AND x.until_ms=?3 AND t.status='active')",params![term,revision,until],|r| r.get::<_,bool>(0))? { continue; }
            save_result(&tx, &team, &term, &e)?;
            insert_event(
                &tx,
                &team,
                "leader_leave_failed",
                None,
                None,
                json!({"termId":term,"direction":"inbound","epoch":epoch,"revision":revision,"code":e.code}),
            )?;
        }
        tx.execute(
            "INSERT OR IGNORE INTO team_leader_return_due VALUES (?1,?2,?3)",
            params![team, term, until],
        )?;
        tx.commit()?;
        bump_revision();
    }
    Ok(())
}

static JOBS: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(Default::default);

fn spawn_job(
    id: String,
    state: &Arc<AppState>,
    work: impl FnOnce(&AppState) -> Result<()> + Send + 'static,
) {
    if !hold(&JOBS).insert(id.clone()) {
        return;
    }
    struct Job(String);
    impl Drop for Job {
        fn drop(&mut self) {
            hold(&JOBS).remove(&self.0);
        }
    }
    let job = Job(id);
    let state = Arc::clone(state);
    tokio::task::spawn_blocking(move || {
        let result = work(&state);
        if let Err(error) = result {
            crate::log_warn!("无法处理统筹交接（{}）：{error:#}", job.0);
        }
    });
}

fn advance(state: &AppState, x: &Transfer) -> Result<()> {
    let w = pending(&state.store.0.lock().unwrap(), &x.id)?;
    let Some(w) = w else { return Ok(()) };
    // 歸檔可能在輪詢排程與工作開始之間先完成；不要啟動已撤回的候任。
    if x.state == "frozen"
        && handover::by_id(&state.store.0.lock().unwrap(), &x.id)?
            .is_none_or(|latest| latest.state != "frozen")
    {
        return Ok(());
    }

    if let Err(error) = active_transfer(state, x, &w, now) {
        if x.state != "frozen" {
            return Err(error);
        }
        // 不在持 Store 時碰 Runtime。確認與逾期競態則交給回滾交易重驗。
        let can_commit = w
            .target
            .as_deref()
            .is_some_and(|id| running_runtime(&state.sessions, id).is_some());
        let aborted = rollback(state, x, &error, can_commit);
        if aborted.as_ref().is_err_and(|e| e.is::<TransferAdvanced>()) {
            return Ok(());
        }
        aborted?;
    }
    Ok(())
}

pub(super) fn tick(state: &Arc<AppState>) -> bool {
    // 同一操作的啟動／建包／清理互斥；輪詢不等 CLI 啟動、摘要或其他團隊的鎖。
    match cleanup_rows(&state.store) {
        Ok(rows) => {
            for row in rows {
                spawn_job(row.op.clone(), state, move |state| cleanup_one(state, &row));
            }
        }
        Err(error) => crate::log_warn!("无法读取统筹交接的收尾记录：{error:#}"),
    }
    match handover::recover(&state.store) {
        Ok(transfers) => {
            for x in transfers {
                spawn_job(x.id.clone(), state, move |state| advance(state, &x));
            }
        }
        Err(error) => crate::log_warn!("无法读取尚未完成的统筹交接：{error:#}"),
    }
    let due = state.store.0.lock().unwrap().query_row(
        "SELECT EXISTS(SELECT 1 FROM team_leader_terms x JOIN teams t ON t.id=x.team_id
         WHERE x.phase='active' AND x.ended_at IS NULL AND x.until_ms<=?1 AND t.status='active'
           AND NOT EXISTS(SELECT 1 FROM team_leader_return_due d WHERE d.term_id=x.term_id AND d.until_ms=x.until_ms))",
        [now()], |row|row.get::<_,bool>(0),
    );
    match due {
        Ok(true) => spawn_job(
            format!("due:{:p}", Arc::as_ptr(&state.store)),
            state,
            scheduled_returns,
        ),
        Ok(false) => (),
        Err(error) => crate::log_warn!("无法读取到期的统筹销假：{error:#}"),
    }
    state
        .store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM team_leader_leave_work)",
            [],
            |r| r.get(0),
        )
        .unwrap_or(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_persisted_segment_restarts_the_idle_deadline_until_the_last_receipt() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        store.0.lock().unwrap().execute("INSERT INTO team_leader_leave_work(operation_id,team_id,started_at,queued_at,segments,writing_queue_id) VALUES ('op','team',1,10,3,'first')",[]).unwrap();
        let at = |t| {
            let w = pending(&store.0.lock().unwrap(), "op").unwrap().unwrap();
            check_deadline(t, w.progress.unwrap(), None)
        };
        let notice = |index| TeamNoticeDelivery {
            team_id: "team".into(),
            payload: json!({"leaderHandoff":Segment{operation:"op".into(),term_id:"term".into(),direction:HandoffDirection::Outbound,revision:1,index,total:3}}),
        };
        let segment_delay = 180_000;
        assert_eq!(at(segment_delay), Ok(()));
        delivered(&store, "first", &notice(0), segment_delay).unwrap();
        assert_eq!(at(2 * segment_delay), Ok(()));
        store.0.lock().unwrap().execute("UPDATE team_leader_leave_work SET writing_queue_id='second' WHERE operation_id='op'",[]).unwrap();
        delivered(&store, "second", &notice(1), 2 * segment_delay).unwrap();
        assert_eq!(at(3 * segment_delay), Ok(()));
        assert_eq!(at(2 * segment_delay + DELIVERY_IDLE_MS - 1), Ok(()));
        assert_eq!(
            at(2 * segment_delay + DELIVERY_IDLE_MS),
            Err(Deadline::Delivery)
        );
        let last = 3 * segment_delay;
        assert_eq!(check_deadline(last + ACCEPT_MS - 1, 10, Some(last)), Ok(()));
        assert_eq!(
            check_deadline(last + ACCEPT_MS, 10, Some(last)),
            Err(Deadline::Accept)
        );
    }

    #[test]
    fn only_the_last_segment_contains_the_role_briefing_and_accept_command() {
        let role = format!("【角色】{}", "角".repeat(4000));
        let brief = "团队简报：分派与验收。".repeat(180);
        let introduction = format!("{role}\n\n{brief}");
        let note = "交接说明".repeat(1000);
        let summary = HandoffCompactSummary {
            source_session_id: "source".into(),
            source_label: "原统筹".into(),
            status: crate::harness::CompactSummaryStatus::Available,
            text: Some("概要".repeat(2000)),
            at: None,
            uncovered_turns: None,
            count_exact: false,
            truncated: false,
        };
        let segments = render_handoff_segments(
            "team",
            "团队",
            "term",
            HandoffDirection::Outbound,
            1,
            0,
            &HandoffInventory::default(),
            &note,
            &summary,
            &introduction,
            Shell::Posix,
        );
        assert!((2..=MAX_SEGMENTS).contains(&segments.len()));
        for part in &segments[..segments.len() - 1] {
            assert!(part.contains("本段内容不完整，请勿执行命令，回复“已收到”后等待下一段。"));
            assert!(!part.contains("团队简报："));
            assert!(!part.contains("【角色】"));
            assert!(!part.contains("team handoff accept"));
        }
        let last = segments.last().unwrap();
        assert!(last.contains(&role) && last.contains(&brief));
        assert!(last.contains("team handoff accept"));
        assert!(segments
            .iter()
            .all(|part| part.chars().count() <= MAX_SEGMENT_CHARS));
    }

    #[test]
    fn a_retired_operation_does_not_replay_partial_segments_after_reattach() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let op = Segment {
            operation: "op".into(),
            term_id: "term".into(),
            direction: HandoffDirection::Inbound,
            revision: 2,
            index: 1,
            total: 3,
        };
        let notice = TeamNoticeDelivery {
            team_id: "team".into(),
            payload: json!({"leaderHandoff":op}),
        };
        store.0.lock().unwrap().execute("INSERT INTO team_leader_transfers VALUES ('op','team','term','inbound','source',1,2,0,'req','fp','frozen',2)",[]).unwrap();
        assert!(!discard_reattached_segment(&store, &notice).unwrap());
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_transfers SET state='rolledBack' WHERE id='op'",
                [],
            )
            .unwrap();
        assert!(discard_reattached_segment(&store, &notice).unwrap());
    }
}
