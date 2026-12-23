//! 席位保存在成員資料；權限只來自該團隊當前的任期。
use super::*;
use rusqlite::Connection;

pub mod handover;

pub(crate) fn is_leadership_seat(role: &str) -> bool {
    matches!(role, "leader" | "acting_leader")
}

pub(super) fn validate_member_role(role: Option<&str>) -> Result<()> {
    anyhow::ensure!(
        !role.map(str::trim).is_some_and(is_leadership_seat),
        "不能将成员设为统筹或临时统筹"
    );
    Ok(())
}

pub(super) fn primary_leader(db: &Connection, team: &str) -> Result<Option<String>> {
    let mut stmt = db.prepare_cached(
        "SELECT session_id FROM team_members WHERE team_id=?1 AND role='leader' LIMIT 2",
    )?;
    let mut rows = stmt.query([team])?;
    let first = rows.next()?.map(|row| row.get(0)).transpose()?;
    Ok(if rows.next()?.is_some() { None } else { first })
}

/// 貼上前重驗。一般會話接替不改 epoch，但也不能讓舊會話使用新會話的權限。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Route {
    pub(crate) team_id: String,
    pub(crate) session_id: String,
    pub(super) term: Option<String>,
    pub(super) epoch: u64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) personal: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) handover: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) handover_id: Option<String>,
}

#[derive(Debug)]
pub(crate) enum RouteUnavailable {
    Archived,
    Deleted,
    OnLeave,
    OffDuty,
}

impl std::fmt::Display for RouteUnavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Archived => "团队已归档",
            Self::Deleted => "团队已删除",
            Self::OnLeave => "统筹休假中",
            Self::OffDuty => "该统筹不在当值",
        })
    }
}

impl std::error::Error for RouteUnavailable {}

impl Route {
    pub(super) fn covers_queued(&self, stamp: Option<&Self>) -> bool {
        match stamp {
            Some(stamp) => {
                if stamp.personal {
                    return false;
                }
                stamp.team_id == self.team_id
                    && stamp.term == self.term
                    && stamp.epoch == self.epoch
            }
            None => self.epoch == 0,
        }
    }

    pub(crate) fn accepts_delivery(&self, db: &Connection, session: &str) -> Result<bool> {
        let view = effective_leader(db, &self.team_id)?;
        Ok(view.is_effective(session)
            && view.leadership_epoch == self.epoch
            && view.leader_vacation.as_ref().map(|term| &term.id) == self.term.as_ref())
    }

    fn check_team(&self, db: &Connection) -> Result<bool> {
        let status: Option<String> = db
            .query_row(
                "SELECT status FROM teams WHERE id=?1",
                [&self.team_id],
                |row| row.get(0),
            )
            .optional()?;
        if self.term.is_some() {
            match status.as_deref() {
                None => return Err(RouteUnavailable::Deleted.into()),
                Some("archived") => return Err(RouteUnavailable::Archived.into()),
                _ => {}
            }
        }
        Ok(status.is_some())
    }

    pub(crate) fn require_target(&self, db: &Connection, session: &str) -> Result<()> {
        anyhow::ensure!(
            self.check_team(db)?
                && self.session_id == session
                && self.accepts_delivery(db, session)?,
            "统筹已变更，请重试"
        );
        Ok(())
    }

    pub(crate) fn require_delivery(&self, db: &Connection, session: &str) -> Result<()> {
        // 指名的個人訊息只留原佇列；凍結由會話輸入入口檢查。
        if self.personal {
            return Ok(());
        }
        // 沒有任期的舊行為：團隊刪除不撤回已排入會話的訊息。
        anyhow::ensure!(
            !self.check_team(db)? || self.accepts_delivery(db, session)?,
            "统筹已变更"
        );
        Ok(())
    }

    pub(super) fn require(&self, db: &Connection) -> Result<()> {
        self.require_target(db, &self.session_id)
    }

    pub(super) fn after_wake(&self, db: &Connection, session: &str) -> Result<Self> {
        self.check_team(db)?;
        let next = require_effective_caller(db, &self.team_id, session)?;
        anyhow::ensure!(
            self.term == next.term && self.epoch == next.epoch,
            "统筹已变更，请重试"
        );
        Ok(Self {
            personal: self.personal,
            ..next
        })
    }
}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    pub reviewable_leaders: Vec<super::reviews::LeaderSeat>,
    pub last_leader_term_id: Option<String>,
    pub leadership_epoch: u64,
    pub primary_leader_session_id: Option<String>,
    pub effective_leader_session_id: Option<String>,
    pub acting_leader: Option<Acting>,
    pub leader_vacation: Option<Vacation>,
    // 草稿的建立與讀取由交接草稿模組處理。
    pub leader_handoff_draft: Option<Value>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Acting {
    session_id: String,
    display_name: String,
    agent: String,
    term_id: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Vacation {
    pub(super) id: String,
    pub(super) phase: String,
    pub(super) revision: u64,
    since: Option<u64>,
    pub(super) until: Option<u64>,
    pub(super) deputy_session_id: Option<String>,
    pub(super) handoff_revision: u64,
    start_request_id: String,
    handoff_stage: &'static str,
}

impl View {
    pub(super) fn route(&self, team: &str) -> Option<Route> {
        Some(Route {
            team_id: team.into(),
            session_id: self.effective_leader_session_id.clone()?,
            term: self.leader_vacation.as_ref().map(|leave| leave.id.clone()),
            epoch: self.leadership_epoch,
            personal: false,
            handover: false,
            handover_id: None,
        })
    }

    pub(super) fn is_effective(&self, session: &str) -> bool {
        self.effective_leader_session_id.as_deref() == Some(session)
    }

    pub(super) fn is_current_deputy(&self, session: &str) -> bool {
        self.leader_vacation
            .as_ref()
            .and_then(|term| term.deputy_session_id.as_deref())
            == Some(session)
    }

    pub(super) fn primary_on_leave(&self) -> bool {
        self.leader_vacation
            .as_ref()
            .is_some_and(|leave| matches!(leave.phase.as_str(), "active" | "returning"))
    }

    pub(super) fn is_frozen(&self) -> bool {
        self.leader_vacation
            .as_ref()
            .is_some_and(|leave| matches!(leave.phase.as_str(), "handingOver" | "returning"))
    }
}

pub(super) fn effective_leader(db: &Connection, team: &str) -> Result<View> {
    let primary = primary_leader(db, team)?;
    let open = db
        .query_row(
            "SELECT term_id,phase,revision,started_at,until_ms,deputy_session_id,handoff_revision,
                epoch,primary_session_id,effective_holder_id,start_request_id,
                CASE WHEN EXISTS(SELECT 1 FROM team_leader_handoffs h WHERE h.term_id=t.term_id AND h.revision=t.handoff_revision AND h.last_segment_delivered_at IS NOT NULL) THEN 3
                     WHEN EXISTS(SELECT 1 FROM team_leader_transfers x JOIN team_leader_leave_work w ON w.operation_id=x.id WHERE x.term_id=t.term_id AND x.handoff_revision=t.handoff_revision AND w.queued_at IS NOT NULL) THEN 2
                     WHEN EXISTS(SELECT 1 FROM team_leader_handoffs h WHERE h.term_id=t.term_id AND h.revision=t.handoff_revision) THEN 1 ELSE 0 END
         FROM team_leader_terms t WHERE team_id=?1 AND ended_at IS NULL",
            [team],
            |r| {
                Ok((
                    Vacation {
                        id: r.get(0)?,
                        phase: r.get(1)?,
                        revision: r.get(2)?,
                        since: r.get(3)?,
                        until: r.get(4)?,
                        deputy_session_id: r.get(5)?,
                        handoff_revision: r.get(6)?,
                        start_request_id: r.get(10)?,
                        handoff_stage: match r.get::<_,u8>(11)? { 3=>"delivered",2=>"queued",1=>"ready",_=>"preparing" },
                    },
                    r.get::<_, u64>(7)?,
                    r.get::<_, String>(8)?,
                    r.get::<_, Option<String>>(9)?,
                ))
            },
        )
        .optional()?;
    let epoch = db.query_row(
        "SELECT COALESCE(MAX(epoch),0) FROM team_leader_terms WHERE team_id=?1",
        [team],
        |r| r.get::<_, u64>(0),
    )?;
    let mut view = View {
        last_leader_term_id: db.query_row("SELECT term_id FROM team_leader_terms WHERE team_id=?1 ORDER BY created_at DESC,rowid DESC LIMIT 1",[team],|r| r.get(0)).optional()?,
        leadership_epoch: epoch,
        primary_leader_session_id: primary.clone(),
        ..View::default()
    };
    let Some((vacation, term_epoch, term_primary, holder)) = open else {
        view.effective_leader_session_id = primary;
        view.leader_handoff_draft = super::handoff::current_draft_summary(db, team, &view)?
            .map(serde_json::to_value)
            .transpose()?;
        return Ok(view);
    };
    // 損壞的任期不授權；呼叫端可以顯示沒有當值統籌，且不把訊息改投原席。
    if term_epoch != epoch || primary.as_deref() != Some(term_primary.as_str()) {
        return Ok(view);
    }
    if !matches!(
        vacation.phase.as_str(),
        "handingOver" | "active" | "returning"
    ) {
        return Ok(view);
    }
    if let Some(deputy) = vacation
        .deputy_session_id
        .as_deref()
        .filter(|_| vacation.phase != "handingOver")
    {
        view.acting_leader = db.query_row(
            "SELECT display_name,agent FROM team_members WHERE team_id=?1 AND session_id=?2 AND role='acting_leader'",
            params![team,deputy], |r| Ok(Acting {
                session_id: deputy.into(), display_name:r.get(0)?, agent:r.get(1)?, term_id:vacation.id.clone(),
            }),
        ).optional()?;
    }
    if vacation.phase == "active" {
        if let Some(acting) = &view.acting_leader {
            if holder.as_deref() == Some(acting.session_id.as_str()) {
                view.effective_leader_session_id = holder;
            }
        }
    }
    view.leader_vacation = Some(vacation);
    view.leader_handoff_draft = super::handoff::current_draft_summary(db, team, &view)?
        .map(serde_json::to_value)
        .transpose()?;
    Ok(view)
}

pub(super) fn load(store: &Store, team: &str) -> Result<View> {
    effective_leader(&store.0.lock().unwrap(), team)
}

pub(crate) fn may_deliver_without_route(
    db: &Connection,
    session: &str,
    notice: &crate::queue::TeamNoticeDelivery,
) -> Result<bool> {
    let grouped = notice.payload["notice"] == true;
    let direct = notice.payload["directVerification"] == true;
    if !grouped && !direct {
        return Ok(true);
    }
    if effective_leader(db, &notice.team_id)?.leadership_epoch == 0 {
        return Ok(true);
    }
    if grouped {
        return Ok(false);
    }
    // 舊版直接驗證結果也會送普通要求者；只有統籌席的舊結果缺少職務路由。
    Ok(!db.query_row(
        "SELECT EXISTS(SELECT 1 FROM team_members WHERE team_id=?1 AND session_id=?2 AND role IN ('leader','acting_leader'))",
        params![notice.team_id, session], |r| r.get::<_,bool>(0),
    )?)
}

pub(super) fn require_effective_caller(
    db: &Connection,
    team: &str,
    session: &str,
) -> Result<Route> {
    let route = effective_leader(db, team)?
        .route(team)
        .filter(|route| route.session_id == session)
        .context("当前会话不是当值统筹")?;
    Ok(route)
}

pub(super) fn replace_session(db: &Connection, team: &str, old: &str, new: &str) -> Result<()> {
    super::reviews::replace_private_sessions(db, team, old, new)?;
    // 只接回同一席位，已關閉任期與其實際署名保留。
    db.execute("UPDATE team_leader_terms SET
        primary_session_id=CASE WHEN primary_session_id=?2 THEN ?3 ELSE primary_session_id END,
        deputy_session_id=CASE WHEN deputy_session_id=?2 THEN ?3 ELSE deputy_session_id END,
        effective_holder_id=CASE WHEN effective_holder_id=?2 THEN ?3 ELSE effective_holder_id END
        WHERE team_id=?1 AND ended_at IS NULL AND ?2 IN (primary_session_id,deputy_session_id,effective_holder_id)",
        params![team,old,new])?;
    db.execute("UPDATE team_leader_transfer_items SET destination_session_id=?3 WHERE team_id=?1 AND destination_session_id=?2 AND state IN ('ready','returnReady')",params![team,old,new])?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teams::tests::{sample_member, team, temp_store};

    #[test]
    fn a_primary_must_be_unique_even_when_it_is_not_first() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        insert_member(
            &store,
            &sample_member("t", "member", "成员", "member", false, 0),
        )
        .unwrap();
        assert!(load(&store, "t").unwrap().route("t").is_none());
        insert_member(
            &store,
            &sample_member("t", "primary", "原统筹", "leader", false, 1),
        )
        .unwrap();
        let view = load(&store, "t").unwrap();
        assert_eq!(view.leadership_epoch, 0);
        assert_eq!(view.primary_leader_session_id.as_deref(), Some("primary"));
        assert!(view.is_effective("primary"));
        assert!(
            view.acting_leader.is_none()
                && view.leader_vacation.is_none()
                && view.leader_handoff_draft.is_none()
        );
        insert_member(
            &store,
            &sample_member("t", "duplicate", "重复席位", "leader", false, 2),
        )
        .unwrap();
        assert!(load(&store, "t").unwrap().route("t").is_none());
        for role in ["leader", "acting_leader", " acting_leader "] {
            assert!(validate_member_role(Some(role)).is_err());
        }
        assert!(validate_member_role(Some("developer")).is_ok());
    }

    #[test]
    fn a_route_is_scoped_to_its_team_holder_term_and_epoch() {
        let store = temp_store();
        for id in ["first", "second"] {
            insert_team(&store, &team(id)).unwrap();
            insert_member(
                &store,
                &sample_member(id, "primary", "原统筹", "leader", false, 0),
            )
            .unwrap();
            insert_member(
                &store,
                &sample_member(id, "deputy", "临时统筹", "acting_leader", false, 2),
            )
            .unwrap();
        }
        let db = store.0.lock().unwrap();
        let original = require_effective_caller(&db, "first", "primary").unwrap();
        db.execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at,started_at)
            VALUES('term','first','primary','deputy','active','deputy',1,'start',1,2)", []).unwrap();
        assert!(original.require(&db).is_err());
        assert!(require_effective_caller(&db, "second", "deputy").is_err());
        assert!(require_effective_caller(&db, "second", "primary").is_ok());
        let first = require_effective_caller(&db, "first", "deputy").unwrap();
        assert!(first.require(&db).is_ok());
        db.execute(
            "UPDATE team_leader_terms SET epoch=2 WHERE term_id='term'",
            [],
        )
        .unwrap();
        assert!(!first.accepts_delivery(&db, "deputy").unwrap());
        db.execute("UPDATE team_leader_terms SET phase='returning',effective_holder_id=NULL WHERE term_id='term'", []).unwrap();
        let frozen = effective_leader(&db, "first").unwrap();
        assert!(frozen.route("first").is_none() && frozen.acting_leader.is_some());
        assert!(frozen.is_frozen());
        db.execute("UPDATE team_leader_terms SET phase='active',effective_holder_id='primary' WHERE term_id='term'", []).unwrap();
        let corrupt = effective_leader(&db, "first").unwrap();
        assert!(corrupt.route("first").is_none() && !corrupt.is_frozen());
        db.execute(
            "UPDATE team_leader_terms SET ended_at=3,epoch=3 WHERE term_id='term'",
            [],
        )
        .unwrap();
        let returned = effective_leader(&db, "first").unwrap();
        assert_eq!(returned.leadership_epoch, 3);
        assert!(returned.is_effective("primary") && returned.leader_vacation.is_none());
        assert!(original.require(&db).is_err());
    }

    #[test]
    fn a_delayed_notice_callback_cannot_commit_after_its_epoch() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        insert_member(
            &store,
            &sample_member("t", "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        let route = require_effective_caller(&store.0.lock().unwrap(), "t", "primary").unwrap();
        store.0.lock().unwrap().execute("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,phase,epoch,start_request_id,created_at,ended_at)
            VALUES('closed','t','primary','active',3,'start',1,2)", []).unwrap();
        let notice = crate::queue::TeamNoticeDelivery {
            team_id: "t".into(),
            payload: json!({"notice":true}),
        };
        assert!(
            notice_delivered_routed(&store, "primary", "old", 3, &notice, Some(&route)).is_err()
        );
        assert!(notice_delivered_routed(&store, "primary", "unstamped", 3, &notice, None).is_err());
        assert!(load_events(&store, "t", 0).unwrap().is_empty());
    }

    #[test]
    fn same_seat_replacement_updates_only_open_terms_and_keeps_accepted_delivery() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        for (id, role) in [("primary", "leader"), ("deputy", "acting_leader")] {
            insert_member(&store, &sample_member("t", id, id, role, false, 0)).unwrap();
        }
        store.0.lock().unwrap().execute_batch("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,deputy_session_id,phase,effective_holder_id,epoch,start_request_id,created_at,ended_at)
            VALUES('closed','t','primary','deputy','active','deputy',1,'before',1,2),('open','t','primary','deputy','active','deputy',2,'now',3,NULL);").unwrap();
        let stamp = require_effective_caller(&store.0.lock().unwrap(), "t", "deputy").unwrap();
        replace_member_session(&store, "t", "primary", "primary-next").unwrap();
        replace_member_session(&store, "t", "deputy", "deputy-next").unwrap();
        let db = store.0.lock().unwrap();
        let term = |id: &str| -> (String, String, String) {
            db.query_row("SELECT primary_session_id,deputy_session_id,effective_holder_id FROM team_leader_terms WHERE term_id=?1",[id],|r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap()
        };
        assert_eq!(
            term("closed"),
            ("primary".into(), "deputy".into(), "deputy".into())
        );
        assert_eq!(
            term("open"),
            (
                "primary-next".into(),
                "deputy-next".into(),
                "deputy-next".into()
            )
        );
        assert!(stamp.accepts_delivery(&db, "deputy-next").unwrap());
        assert!(!stamp.accepts_delivery(&db, "deputy").unwrap());
        assert!(stamp.require(&db).is_err());
    }

    #[test]
    fn deleted_legacy_team_drops_delivery_receipts_and_archived_term_keeps_its_own_error() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        insert_member(
            &store,
            &sample_member("t", "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        let legacy = require_effective_caller(&store.0.lock().unwrap(), "t", "primary").unwrap();
        {
            let db = store.0.lock().unwrap();
            db.execute_batch("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,phase,epoch,start_request_id,created_at,ended_at)
                VALUES('closed','t','primary','active',1,'start',1,2); UPDATE teams SET status='archived' WHERE id='t';").unwrap();
            let stamp = require_effective_caller(&db, "t", "primary").unwrap();
            assert!(
                stamp.accepts_delivery(&db, "primary").unwrap(),
                "归档与职权必须分开判断"
            );
            db.execute_batch(
                "DELETE FROM teams WHERE id='t'; DELETE FROM team_leader_terms WHERE team_id='t';",
            )
            .unwrap();
        }
        let notice = crate::queue::TeamNoticeDelivery {
            team_id: "t".into(),
            payload: json!({"notice":true}),
        };
        notice_delivered_routed(&store, "primary", "old", 3, &notice, Some(&legacy)).unwrap();
        assert!(load_events(&store, "t", 0).unwrap().is_empty());
    }

    #[test]
    fn a_term_route_reports_archived_and_deleted_separately() {
        let store = temp_store();
        insert_team(&store, &team("t")).unwrap();
        insert_member(
            &store,
            &sample_member("t", "primary", "原统筹", "leader", false, 0),
        )
        .unwrap();
        let db = store.0.lock().unwrap();
        db.execute_batch("INSERT INTO team_leader_terms(term_id,team_id,primary_session_id,phase,epoch,start_request_id,created_at)
            VALUES('open','t','primary','active',1,'start',1); UPDATE teams SET status='archived' WHERE id='t';").unwrap();
        let route = Route {
            team_id: "t".into(),
            session_id: "primary".into(),
            term: Some("open".into()),
            epoch: 1,
            personal: false,
            handover: false,
            handover_id: None,
        };
        assert_eq!(route.require(&db).unwrap_err().to_string(), "团队已归档");
        db.execute("DELETE FROM teams WHERE id='t'", []).unwrap();
        assert_eq!(route.require(&db).unwrap_err().to_string(), "团队已删除");
    }
}
