//! 寫回清單用 SQLite 摘要；衝突版本與尚未對帳的事務由私有 journal 補充。
use super::{
    frame,
    journal::{Artifacts, Journal, Phase},
    retention,
    shadow::{self, SharePaths},
    shares::{self, TransactionSummary},
    tree_io, PoolError,
};
use crate::AppState;
use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{fs, process::Stdio};

#[derive(Deserialize, Default)]
pub(super) struct Page {
    before: Option<String>,
    limit: Option<usize>,
}
#[derive(Deserialize, Default)]
pub(super) struct Status {
    pub(super) stream: Option<String>,
    pub(super) commit: Option<String>,
}

fn read_share(state: &AppState, id: &str) -> Result<shares::ShareRecord, PoolError> {
    if !frame::valid_id(id) {
        return Err(PoolError::not_shared());
    }
    shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)
}

fn cursor(value: &str) -> Result<(u64, &str), PoolError> {
    let (at, id) = value.split_once(':').unwrap_or((value, ""));
    let invalid = || PoolError::bad("invalid_request", "写回记录游标有误");
    let at = at
        .parse::<u64>()
        .ok()
        .filter(|&at| at <= i64::MAX as u64)
        .ok_or_else(invalid)?;
    if !id.is_empty() && !frame::valid_id(id) {
        return Err(invalid());
    }
    Ok((at, id))
}

pub(super) fn list(state: &AppState, id: &str, page: Page) -> Result<Value, PoolError> {
    read_share(state, id)?;
    let (at, before) = page
        .before
        .as_deref()
        .map(cursor)
        .transpose()?
        .unwrap_or((i64::MAX as u64, ""));
    let limit = page.limit.unwrap_or(20).clamp(1, 100);
    let conn = state.store.0.lock().unwrap();
    let mut sql = conn.prepare(&format!("SELECT id,share_id,state,resolution,old,new,backend_id,device_id,session,stream,'[]',message,created_at,updated_at,branch
        FROM pool_transactions WHERE share_id=?1 AND (created_at,id)<(?2,?3)
        AND NOT {} ORDER BY created_at DESC,id DESC LIMIT ?4", shares::REFUSED)).map_err(PoolError::internal)?;
    let mut rows = sql
        .query_map(params![id, at, before, limit + 1], shares::transaction_row)
        .map_err(PoolError::internal)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(PoolError::internal)?;
    let more = rows.len() > limit;
    rows.truncate(limit);
    let next = rows
        .last()
        .filter(|_| more)
        .map(|row| format!("{}:{}", row.created_at, row.id));
    Ok(json!({"transactions":rows,"nextBefore":next}))
}

pub(super) fn detail(
    state: &AppState,
    id: &str,
    tx: &str,
    writable: bool,
) -> Result<Value, PoolError> {
    let share = read_share(state, id)?;
    if !frame::valid_id(tx) {
        return Err(super::resolve::not_found());
    }
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    let entry: TransactionSummary = state.store.0.lock().unwrap().query_row(
        "SELECT id,share_id,state,resolution,old,new,backend_id,device_id,session,stream,items,message,created_at,updated_at,branch FROM pool_transactions WHERE share_id=?1 AND id=?2",
        params![id,tx], shares::transaction_row).optional().map_err(PoolError::internal)?.ok_or_else(super::resolve::not_found)?;
    let mut value = serde_json::to_value(&entry).map_err(PoolError::internal)?;
    let artifact = Artifacts::new(&paths, tx);
    value["writable"] = json!(writable);
    value["seen"] = Value::Null;
    value["skipped"] = json!([]);
    value["artifacts"] = json!(false);
    value["abandonSeen"] = Value::Null;
    if retention::checked_dir(&paths, &artifact.root)?.is_some() && artifact.journal().is_file() {
        let j = Journal::validated(&artifact, id, tx)?;
        if let Some(branch) = j.source_branch() {
            value["branch"] = json!(branch);
        }
        value["skipped"] = json!(j.skipped);
        value["theirs"] = json!(j.theirs);
        value["artifacts"] = json!(["backup", "incoming", "replaced", "quarantine", "attempts"]
            .iter()
            .any(
                |dir| fs::symlink_metadata(artifact.root.join(dir)).is_ok_and(|meta| meta.is_dir())
            ));
        if j.resolution.is_some() || j.phase == Phase::Abandoned {
            value["artifactsExpireAt"] = json!(j.updated_at.saturating_add(retention::KEEP_MS));
        }
        if j.phase == Phase::Abandoned {
            // 收尾沒做完時資料庫可能還是舊的狀態，以日誌為準。
            value["state"] = json!(j.phase.name());
            value["message"] = json!(j.message);
            value["artifactsPath"] = json!(artifact.root);
            value["leftovers"] = json!(super::resolve::leftovers(state, &share, &artifact, &j));
            value["abandonSeen"] = json!(super::abandon::offer(
                &paths,
                &artifact,
                &j,
                &share.source,
                None
            )?);
        }
        if j.phase == Phase::RecoveryRequired {
            // 看不出來源在這個事務的分支上時只說明原因，不給目前內容，也不給處理用的識別。
            let (source, elsewhere) = super::recover::source_now(state, &share, &paths, &j);
            value["source"] = json!(source);
            value["waiting"] = json!(j.waiting());
            value["unfinished"] = json!(super::resolve::unfinished_action(&artifact, &j)?);
            value["artifactsPath"] = json!(artifact.root);
            value["leftovers"] = json!(super::resolve::leftovers(state, &share, &artifact, &j));
            value["abandonSeen"] = json!(super::abandon::offer(
                &paths,
                &artifact,
                &j,
                &source,
                elsewhere.as_ref()
            )?);
            if let Some(error) = elsewhere {
                value["reason"] = json!(error.message);
                value["items"] = json!(super::resolve::progress(&j, &artifact)?);
            } else {
                match super::resolve::inspect(state, &share, &paths, &j, &artifact) {
                    Ok((seen, items)) => {
                        value["seen"] = json!(seen);
                        value["items"] = json!(items);
                    }
                    Err(error) if error.code == "missing" => {
                        value["reason"] = json!(error.message);
                    }
                    Err(error) => return Err(error),
                }
            }
        }
    }
    Ok(value)
}

pub(super) fn ancestor(paths: &SharePaths, ancestor: &str, tip: &str) -> bool {
    tree_io::valid_oid(ancestor)
        && tree_io::valid_oid(tip)
        && shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home)
            .args(["merge-base", "--is-ancestor", ancestor, tip])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
}

pub(super) fn status(state: &AppState, id: &str, query: Status) -> Result<Value, PoolError> {
    let share = read_share(state, id)?;
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    let found;
    match (query.stream, query.commit) {
        (Some(stream), None) if frame::valid_id(&stream) => {
            found = state.store.0.lock().unwrap().query_row(
                "SELECT id,share_id,state,resolution,old,new,backend_id,device_id,session,stream,'[]',message,created_at,updated_at,branch FROM pool_transactions WHERE share_id=?1 AND stream=?2",
                params![id,stream],shares::transaction_row).optional().map_err(PoolError::internal)?;
            if found.is_none() {
                let artifacts = Artifacts::new(&paths, &stream);
                let pending = retention::checked_dir(&paths, &artifacts.root)?.is_some()
                    && artifacts.journal().is_file();
                if pending {
                    let j = Journal::validated(&artifacts, id, &stream)?;
                    let mut result = status_response(
                        &share,
                        Some(&j.id),
                        j.phase.name(),
                        j.resolution.map(|a| a.name()),
                        j.message.as_deref(),
                    );
                    describe(
                        state,
                        &paths,
                        &share,
                        &j.id,
                        j.branch.as_deref(),
                        &mut result,
                    )?;
                    return Ok(result);
                }
                if paths.streams_dir.join(stream).is_dir() {
                    return Ok(status_response(&share, None, "applying", None, None));
                }
            }
        }
        (None, Some(commit)) if tree_io::valid_oid(&commit) => {
            let candidates = {
                let conn = state.store.0.lock().unwrap();
                let mut sql = conn.prepare("SELECT id,share_id,state,resolution,old,new,backend_id,device_id,session,stream,'[]',message,created_at,updated_at,branch
                    FROM pool_transactions WHERE share_id=?1 AND state<>'aborted' ORDER BY created_at,id").map_err(PoolError::internal)?;
                let rows = sql
                    .query_map([id], shares::transaction_row)
                    .map_err(PoolError::internal)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(PoolError::internal)?
            };
            found = candidates.into_iter().find(|row| {
                row.new
                    .as_deref()
                    .is_some_and(|tip| tip == commit || ancestor(&paths, &commit, tip))
                    && !row
                        .old
                        .as_ref()
                        .is_some_and(|old| ancestor(&paths, &commit, old))
            });
        }
        _ => {
            return Err(PoolError::bad(
                "invalid_request",
                "请指定一个有效的传输标识或提交标识",
            ))
        }
    }
    Ok(match found {
        Some(row) => {
            let mut result = status_response(
                &share,
                Some(&row.id),
                &row.state,
                row.resolution.as_deref(),
                row.message.as_deref(),
            );
            result["commit"] = json!(row.new);
            if let Ok(len) = state.store.0.lock().unwrap().query_row(
                "SELECT json_array_length(items) FROM pool_transactions WHERE id=?1",
                [&row.id],
                |r| r.get::<_, u64>(0),
            ) {
                // 沒有收下的推送還沒算出改了幾項。
                if len > 0 || row.state != "aborted" {
                    result["items"] = json!(len);
                }
            }
            describe(
                state,
                &paths,
                &share,
                &row.id,
                row.branch.as_deref(),
                &mut result,
            )?;
            result
        }
        None => status_response(&share, None, "not_received", None, None),
    })
}

/// 補上事務屬於哪個分支、那個分支目前的 tip，以及「等來源切換回去」的原因。`head`、`appliedCommit` 描述的是共享
/// 目前的分支，兩者可能不同。
fn describe(
    state: &AppState,
    paths: &SharePaths,
    share: &shares::ShareRecord,
    tx: &str,
    branch: Option<&str>,
    result: &mut Value,
) -> Result<(), PoolError> {
    let journal = Journal::validated(&Artifacts::new(paths, tx), &share.id, tx).ok();
    // 沒有記錄分支的舊事務，選過處理方式之後以綁定的分支為準。
    if let Some(branch) = journal.as_ref().and_then(Journal::source_branch).or(branch) {
        result["branch"] = json!(branch);
        result["tip"] = json!(state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT tip FROM pool_share_branches WHERE share_id=?1 AND epoch=?2 AND branch=?3",
                params![share.id, share.epoch, branch],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(PoolError::internal)?);
    }
    if result["state"] == "conflict" && journal.is_some_and(|j| j.waiting()) {
        result["reason"] = json!(frame::codes::WAITING_BRANCH);
        result["message"] = json!(received_but_paused(&super::local_name(state)));
    }
    if result["resolution"] == Phase::Abandoned.name() {
        result["message"] = json!(format!(
            "「{}」已放弃这次写回，提交仍保留在共享历史中",
            super::local_name(state)
        ));
    }
    Ok(())
}

/// 引用已更新、來源卻不在該分支：不能說成「未收下」，也不引導重推。
pub(super) fn received_but_paused(local: &str) -> String {
    format!("推送已接收，写回已暂停。请在「{local}」处理。")
}

fn status_response(
    share: &shares::ShareRecord,
    tx: Option<&str>,
    state: &str,
    resolution: Option<&str>,
    message: Option<&str>,
) -> Value {
    // 對 B 來說放棄也是處理完了；舊版的 B 不認得這種結果，仍會顯示「已处理」與說明。
    let resolution = if state == Phase::Abandoned.name() {
        Some(state)
    } else {
        resolution
    };
    let state = match state {
        "prepared" | "accepted" | "applying" => "applying",
        "synced" => "synced",
        "resolved" | "abandoned" => "resolved",
        "recovery_required" => "conflict",
        _ => "not_received",
    };
    json!({"state":state,"tx":tx,"resolution":resolution,"head":share.head,"appliedCommit":share.applied_commit,"message":message})
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::writeback::tests::Test;
    use super::*;
    #[test]
    fn stored_source_and_transaction_have_independent_branches() {
        let t = Test::new();
        let store = &t.state.store;
        let id = &t.share.id;
        let db = store.0.lock().unwrap();
        db.execute(
            "UPDATE pool_shares SET branch='main',versioned=0,format=1 WHERE id=?1",
            [id],
        )
        .unwrap();
        db.execute("INSERT INTO pool_transactions(id,share_id,state,branch,created_at,updated_at) VALUES('older',?1,'synced','topic/x',7,7)",[id]).unwrap();
        drop(db);
        let share = shares::load_share(store, id).unwrap().unwrap();
        assert_eq!(share.source.versioned, Some(false));
        assert_eq!(share.source.branch.as_deref(), Some("main"));
        assert_eq!(share.format, 1);
        assert_eq!(
            list(&t.state, id, Page::default()).unwrap()["transactions"][0]["branch"],
            "topic/x"
        );
    }

    #[test]
    fn cursor_breaks_ties_without_repeating_or_dropping_transactions() {
        let t = Test::new();
        let ids = (0..3)
            .map(|_| uuid::Uuid::new_v4().to_string())
            .collect::<Vec<_>>();
        for id in &ids {
            t.state.store.0.lock().unwrap().execute("INSERT INTO pool_transactions(id,share_id,state,created_at,updated_at) VALUES(?1,?2,'synced',7,7)",params![id,t.share.id]).unwrap();
        }
        let mut seen = Vec::new();
        let mut before = None;
        loop {
            let result = list(
                &t.state,
                &t.share.id,
                Page {
                    before,
                    limit: Some(1),
                },
            )
            .unwrap();
            seen.push(
                result["transactions"][0]["id"]
                    .as_str()
                    .unwrap()
                    .to_string(),
            );
            before = result["nextBefore"].as_str().map(str::to_string);
            if before.is_none() {
                break;
            }
            assert!(seen.len() < 3);
        }
        seen.sort();
        let mut ids = ids;
        ids.sort();
        assert_eq!(seen, ids);
    }
}
