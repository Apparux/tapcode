//! 成員額度只讀 quota 已整合的帳號讀數；時間線保存每個時間窗的轉換，後端重啟後也不重複提醒。

use super::*;
use crate::quota::{Exhaustion, Quota};

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberQuota {
    pub exhausted: bool,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
}

impl MemberQuota {
    pub(super) fn of(windows: &[Exhaustion], agent: &str) -> Option<Self> {
        // 多個時間窗同時用完時，最晚重設的仍會阻擋使用；未知時間的不能宣稱較早恢復。
        windows
            .iter()
            .filter(|window| window.agent == agent)
            .max_by_key(|window| window.resets_at.unwrap_or(u64::MAX))
            .map(|window| Self {
                exhausted: true,
                label: window.label.clone(),
                resets_at: window.resets_at,
            })
    }
}

/// 文字命令與時間線用伺服器時區；摘要給頁面的 resetsAt 保留毫秒，由頁面依使用者時區呈現。
pub(super) fn reset_text(at: Option<u64>) -> String {
    match at {
        Some(at) => {
            let seconds = (at / 1000) as i64;
            let minutes = (seconds + crate::usage::local_offset(seconds)).rem_euclid(86_400) / 60;
            format!("，约 {:02}:{:02} 重置", minutes / 60, minutes % 60)
        }
        None => "，重置时间未知".to_string(),
    }
}

#[derive(Clone)]
struct Tracked {
    window: Exhaustion,
    reset: bool,
}

type MemberKey = (String, i64);
static TRACKED: LazyLock<Mutex<HashMap<MemberKey, HashMap<String, Tracked>>>> =
    LazyLock::new(Default::default);

fn history(store: &Store, team: &str, order: i64) -> Result<HashMap<String, Tracked>> {
    let conn = store.0.lock().unwrap();
    let mut stmt = conn.prepare("SELECT payload_json FROM team_events WHERE team_id = ?1 AND kind = 'system'
        AND json_extract(payload_json, '$.quota') = 1 AND json_extract(payload_json, '$.memberOrder') = ?2 ORDER BY seq")?;
    let mut tracked = HashMap::new();
    let rows = stmt.query_map(params![team, order], |row| row.get::<_, String>(0))?;
    for raw in rows {
        let value: Value = serde_json::from_str(&raw?)?;
        if let Ok(window) = serde_json::from_value::<Exhaustion>(value["window"].clone()) {
            tracked.insert(
                format!("{}/{}", window.agent, window.kind),
                Tracked {
                    window,
                    reset: value["quotaReset"] == true,
                },
            );
        }
    }
    Ok(tracked)
}

fn record_transition(
    store: &Store,
    team: &TeamRecord,
    member: &TeamMemberRecord,
    window: &Exhaustion,
    reset: bool,
) -> Result<()> {
    let tasks = load_tasks(store, &team.id)?;
    let task = turn_task(store, &tasks, &member.session_id);
    let task_text = task
        .map(|task| format!("；任务 {} 尚未完成", task.code))
        .unwrap_or_default();
    let text = if reset {
        format!(
            "成员「{}」的{}额度已重置，可以继续{task_text}",
            member.display_name, window.label
        )
    } else {
        format!(
            "成员「{}」的{}额度已用完{}{task_text}",
            member.display_name,
            window.label,
            reset_text(window.resets_at)
        )
    };
    append_event(
        store,
        &team.id,
        "system",
        Some(&member.session_id),
        task.map(|task| task.id.as_str()),
        json!({
            "text":text, "quota":true, "quotaReset":reset, "window":window, "memberOrder":member.sort_order,
            "taskCode":task.map(|task| &task.code), "resetsAt":window.resets_at,
        }),
    )?;
    queue_notice(
        store,
        team,
        member,
        Notice::new(
            if reset {
                NoticeKind::QuotaReset
            } else {
                NoticeKind::QuotaExhausted
            },
            member,
            task,
        )
        .quota(window.clone()),
    );
    bump_revision();
    Ok(())
}

/// 由每秒的背景輪詢呼叫；不改任務狀態、不啟動 CLI，通知的送出仍交給 notice_step。
pub(super) fn poll(sessions: &Manager, store: &Store, quota: &Quota, at: u64) -> Result<()> {
    // 額度模組啟動時先恢復最新讀數，不能把尚未載入的空值當成舊時間窗已重設。
    if !quota.loaded() {
        return Ok(());
    }
    let teams = load_teams(store, false)?;
    let exhausted = quota.exhausted(at);
    let mut watched = HashSet::new();
    for team in &teams {
        let locks = team_locks(&team.id);
        let _write = hold(&locks.write);
        let Some(team) = load_team(store, &team.id)?.filter(|team| team.status != "archived")
        else {
            continue;
        };
        for mut member in load_members(store, &team.id)? {
            let key = (team.id.clone(), member.sort_order);
            watched.insert(key.clone());
            if let Some(info) = current_info(sessions, store, &member.session_id) {
                member.agent = info.agent;
            }
            let mut all = TRACKED.lock().unwrap();
            if !all.contains_key(&key) {
                all.insert(key.clone(), history(store, &team.id, member.sort_order)?);
            }
            let tracked = all.get_mut(&key).unwrap();
            for known in tracked
                .values_mut()
                .filter(|known| !known.reset && known.window.agent == member.agent)
            {
                if quota.has_reset(&known.window, at) {
                    record_transition(store, &team, &member, &known.window, true)?;
                    known.reset = true;
                }
            }
            for window in exhausted
                .iter()
                .filter(|window| window.agent == member.agent)
            {
                let kind = format!("{}/{}", window.agent, window.kind);
                if let Some(known) = tracked
                    .get_mut(&kind)
                    .filter(|known| known.window.same_window(window))
                {
                    if !known.reset
                        && (known.window.resets_at != window.resets_at
                            || known.window.label != window.label)
                    {
                        known.window = window.clone();
                        bump_revision();
                    }
                    continue;
                }
                record_transition(store, &team, &member, window, false)?;
                tracked.insert(
                    kind,
                    Tracked {
                        window: window.clone(),
                        reset: false,
                    },
                );
            }
        }
    }
    TRACKED
        .lock()
        .unwrap()
        .retain(|key, _| watched.contains(key));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::tests::{sample_member, task, team};
    use super::*;
    use crate::{native::Native, quota::Reading};

    #[test]
    fn quota_transitions_are_account_wide_durable_and_do_not_change_tasks_or_notify_the_leader_itself(
    ) {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        let sessions = Manager::new(
            directory.path().join("replay"),
            store.clone(),
            Arc::new(Native::new(
                directory.path().join("claude"),
                directory.path().join("codex"),
            )),
        );
        let id = Uuid::new_v4().to_string();
        let team = team(&id);
        insert_team(&store, &team).unwrap();
        for (index, (session, role)) in [
            ("lead", "leader"),
            ("worker", "member"),
            ("standby", "member"),
        ]
        .into_iter()
        .enumerate()
        {
            let mut member = sample_member(&id, session, session, role, false, index as i64);
            member.agent = "agy".into();
            insert_member(&store, &member).unwrap();
        }
        let mut task = task(&id, "task", "worker", "running");
        task.code = "T21".into();
        insert_task(&store, &task).unwrap();
        let quota = Quota::default();
        quota.set_reading_for_test(Reading {
            agent: "agy".into(),
            kind: "gemini-5h".into(),
            used: 100.0,
            resets_at: Some(5000),
            at: 1000,
            window_minutes: Some(300),
        });
        for _ in 0..2 {
            poll(&sessions, &store, &quota, 2000).unwrap();
        }
        let quota_events = || {
            load_events(&store, &id, 0)
                .unwrap()
                .into_iter()
                .filter(|event| event.payload["quota"] == true)
                .collect::<Vec<_>>()
        };
        assert_eq!(quota_events().len(), 3);
        let notices = notice::pending_notices(&id);
        assert_eq!(notices.len(), 2);
        assert!(notices.iter().all(|notice| notice.member != "lead"));
        let text = notice::notice_text(&notices, "backend");
        assert!(
            text.contains("Gemini 5 小时")
                && text.contains("T21")
                && text.contains("team assign")
                && text.contains("重置")
        );
        // 尚未載入最新額度時，即使歷史重設時間已過，也不能先寫入恢復通知。
        poll(&sessions, &store, &Quota::default(), 5_000_000).unwrap();
        assert_eq!(quota_events().len(), 3);
        quota.set_reading_for_test(Reading {
            agent: "agy".into(),
            kind: "gemini-5h".into(),
            used: 100.0,
            resets_at: Some(4990),
            at: 2001,
            window_minutes: Some(300),
        });
        poll(&sessions, &store, &quota, 2002).unwrap();
        assert_eq!(quota_events().len(), 3);
        assert_eq!(
            TRACKED.lock().unwrap()[&(id.clone(), 1)]["agy/gemini-5h"]
                .window
                .resets_at,
            Some(4_990_000)
        );
        // 模擬重啟清掉快取，照時間線重新讀取仍不重複。
        TRACKED.lock().unwrap().retain(|key, _| key.0 != id);
        poll(&sessions, &store, &quota, 2000).unwrap();
        assert_eq!(quota_events().len(), 3);
        for _ in 0..2 {
            poll(&sessions, &store, &quota, 5_000_000).unwrap();
        }
        assert_eq!(quota_events().len(), 6);
        assert_eq!(
            quota_events()
                .iter()
                .filter(|event| event.payload["quotaReset"] == true)
                .count(),
            3
        );
        let notices = notice::pending_notices(&id);
        assert_eq!(notices.len(), 4);
        assert_eq!(
            notices
                .iter()
                .filter(|notice| notice.kind == NoticeKind::QuotaReset)
                .count(),
            2
        );
        assert!(notice::notice_text(&notices, "backend").contains("继续 T21"));
        notice::forget_task_notices(&id, &task.id);
        let after_cancel = notice::pending_notices(&id);
        assert_eq!(after_cancel.len(), notices.len());
        assert!(!notice::notice_text(&after_cancel, "backend").contains("T21"));
        assert_eq!(load_tasks(&store, &id).unwrap(), vec![task]);
        TRACKED.lock().unwrap().retain(|key, _| key.0 != id);
        poll(&sessions, &store, &quota, 5_000_001).unwrap();
        assert_eq!(quota_events().len(), 6);
        notice::clear_notice_memory(&id);
        TRACKED.lock().unwrap().retain(|key, _| key.0 != id);
    }

    #[test]
    fn member_quota_keeps_unknown_reset_absent_and_selects_the_last_blocking_window() {
        let mut windows = vec![Exhaustion {
            agent: "agent".into(),
            kind: "first".into(),
            label: "短期".into(),
            resets_at: Some(1000),
            observed_at: 0,
        }];
        assert!(MemberQuota::of(&windows, "other").is_none());
        windows.push(Exhaustion {
            kind: "second".into(),
            label: "每周".into(),
            resets_at: Some(2000),
            ..windows[0].clone()
        });
        assert_eq!(MemberQuota::of(&windows, "agent").unwrap().label, "每周");
        windows.push(Exhaustion {
            kind: "unknown".into(),
            resets_at: None,
            ..windows[0].clone()
        });
        let value = serde_json::to_value(MemberQuota::of(&windows, "agent").unwrap()).unwrap();
        assert_eq!(value["exhausted"], true);
        assert!(value.get("resetsAt").is_none());
        assert!(reset_text(None).contains("未知"));
    }
}
