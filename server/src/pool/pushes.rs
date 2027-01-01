//! B 端推送收據：READY 先登記，EXIT 只採用 A 確認的結果，斷線只做唯讀核對。
use super::{
    frame::{self, Exit},
    proxy,
    replicas::Replica,
    PoolError,
};
use crate::{
    storage::{now, Store},
    AppState,
};
use rusqlite::params;
use serde::{Deserialize, Serialize};
#[cfg(not(windows))]
use std::path::Path;
#[cfg(windows)]
use std::sync::Arc;

const OPEN: &str = "applying";
const UNKNOWN: &str = "unknown";
const READ_COLUMNS: &str =
    "stream,replica_id,session,tx,state,message,created_at,updated_at,commit_oid,items,resolution,branch";

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Push {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub stream: String,
    pub replica_id: String,
    pub session: Option<String>,
    pub tx: Option<String>,
    pub state: String,
    pub message: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
    pub commit: Option<String>,
    pub items: Option<u64>,
    pub resolution: Option<String>,
}

#[derive(Deserialize)]
pub(super) struct RemoteResult {
    state: String,
    tx: Option<String>,
    message: Option<String>,
    commit: Option<String>,
    items: Option<u64>,
    resolution: Option<String>,
    /// 對方版本較舊時沒有。
    #[serde(default)]
    branch: Option<String>,
}

impl RemoteResult {
    /// 對方回的分支名稱只拿來顯示與比對，過長或含控制字元的不存。
    fn branch(&self) -> Option<&str> {
        self.branch
            .as_deref()
            .filter(|name| name.len() <= 1024 && !name.chars().any(char::is_control))
    }

    pub(super) fn redact(&mut self, secret: &str) {
        self.message = self
            .message
            .take()
            .filter(|m| !m.contains(secret))
            .map(|m| m.chars().take(300).collect());
    }
}

fn decode(row: &rusqlite::Row<'_>) -> rusqlite::Result<Push> {
    Ok(Push {
        branch: row.get(11)?,
        stream: row.get(0)?,
        replica_id: row.get(1)?,
        session: row.get(2)?,
        tx: row.get(3)?,
        state: row.get(4)?,
        message: row.get(5)?,
        created_at: row.get(6)?,
        updated_at: row.get(7)?,
        commit: row.get(8)?,
        items: row.get(9)?,
        resolution: row.get(10)?,
    })
}

pub(super) fn list(store: &Store, id: &str) -> Result<Vec<Push>, PoolError> {
    let conn = store.0.lock().unwrap();
    let mut sql=conn.prepare(&format!("SELECT {READ_COLUMNS} FROM pool_pushes WHERE replica_id=?1 ORDER BY created_at DESC,stream DESC LIMIT 100")).map_err(PoolError::internal)?;
    let rows = sql.query_map([id], decode).map_err(PoolError::internal)?;
    rows.collect::<rusqlite::Result<Vec<_>>>()
        .map_err(PoolError::internal)
}

pub(super) fn interrupted_at_startup(store: &Store) -> Result<(), PoolError> {
    // Core 尚未開本機端點，套用中的流只可能屬於上一個程序。
    store.0.lock().unwrap().execute("UPDATE pool_pushes SET state='unknown',message='结果待确认',updated_at=?1 WHERE state='applying'", [now()]).map_err(PoolError::internal)?;
    Ok(())
}

pub(super) fn latest(store: &Store, id: &str) -> Result<Option<Push>, PoolError> {
    use rusqlite::OptionalExtension;
    store.0.lock().unwrap().query_row(&format!("SELECT {READ_COLUMNS} FROM pool_pushes WHERE replica_id=?1 ORDER BY created_at DESC,stream DESC LIMIT 1"),[id],decode).optional().map_err(PoolError::internal)
}

pub(super) fn find(store: &Store, id: &str, stream: &str) -> Result<Option<Push>, PoolError> {
    use rusqlite::OptionalExtension;
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            &format!("SELECT {READ_COLUMNS} FROM pool_pushes WHERE replica_id=?1 AND stream=?2"),
            params![id, stream],
            decode,
        )
        .optional()
        .map_err(PoolError::internal)
}

/// 後端自己替使用者推送（`POST /pool/replicas/{id}/push`）時，本機端點記下的那條流與錯誤。
#[derive(Clone, Debug, Default)]
pub(super) struct Outcome {
    pub stream: Option<String>,
    /// READY 之前的錯誤：`(code, message)`，例如來源忙碌、暫停或連不上。
    pub error: Option<(String, String)>,
}

#[cfg(windows)]
struct WatchEntry {
    job: Arc<crate::system::job::Job>,
    outcome: Outcome,
}

/// Unix 以 git 的 PID 登記並沿父程序往上找；Windows 將 git 放入不具名 Job，照 `IsProcessInJob` 辨識 helper。
#[cfg(not(windows))]
static WATCHED: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<u32, Outcome>>> =
    std::sync::LazyLock::new(Default::default);

#[cfg(windows)]
static WATCHED: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<u32, WatchEntry>>> =
    std::sync::LazyLock::new(Default::default);

pub(super) struct Watch(u32);

impl Watch {
    #[cfg(not(windows))]
    pub(super) fn new_child(child: &tokio::process::Child) -> Option<Self> {
        let pid = child.id()?;
        WATCHED.lock().unwrap().insert(pid, Outcome::default());
        Some(Self(pid))
    }

    #[cfg(windows)]
    pub(super) fn new_child(child: &tokio::process::Child) -> Option<Self> {
        let pid = child.id()?;
        let job = Arc::new(crate::system::job::Job::anonymous().ok()?);
        if let Some(raw) = child.raw_handle() {
            let _ = job.assign_raw(raw);
        }
        WATCHED.lock().unwrap().insert(
            pid,
            WatchEntry {
                job,
                outcome: Outcome::default(),
            },
        );
        Some(Self(pid))
    }

    pub(super) fn outcome(&self) -> Outcome {
        #[cfg(not(windows))]
        {
            WATCHED
                .lock()
                .unwrap()
                .get(&self.0)
                .cloned()
                .unwrap_or_default()
        }
        #[cfg(windows)]
        {
            WATCHED
                .lock()
                .unwrap()
                .get(&self.0)
                .map(|entry| entry.outcome.clone())
                .unwrap_or_default()
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        WATCHED.lock().unwrap().remove(&self.0);
    }
}

#[cfg(not(windows))]
fn watched(pid: Option<u32>, note: impl FnOnce(&mut Outcome)) {
    // 沒有後端自己的推送時不讀任何程序資訊。
    if WATCHED.lock().unwrap().is_empty() {
        return;
    }
    let mut current = pid;
    for _ in 0..24 {
        let Some(pid) = current.filter(|&pid| pid > 1) else {
            return;
        };
        if let Some(outcome) = WATCHED.lock().unwrap().get_mut(&pid) {
            note(outcome);
            return;
        }
        current = crate::system::process(pid)
            .map(|process| process.ppid)
            .filter(|&parent| parent != pid);
    }
}

#[cfg(windows)]
fn watched(pid: Option<u32>, note: impl FnOnce(&mut Outcome)) {
    let Some(peer_pid) = pid.filter(|&p| p > 0) else {
        return;
    };
    let mut map = WATCHED.lock().unwrap();
    if map.is_empty() {
        return;
    }
    for (&git_pid, entry) in map.iter_mut() {
        if git_pid == peer_pid || entry.job.contains_pid(peer_pid) {
            note(&mut entry.outcome);
            return;
        }
    }
}

/// 本機端點收到 READY：這條流屬於哪一次後端自己的推送。
pub(super) fn claim(pid: Option<u32>, stream: &str) {
    watched(pid, |outcome| outcome.stream = Some(stream.into()));
}

/// 本機端點在 READY 之前回給 helper 的錯誤。
pub(super) fn claim_error(pid: Option<u32>, code: &str, message: &str) {
    watched(pid, |outcome| {
        if outcome.stream.is_none() {
            outcome.error = Some((code.into(), message.chars().take(300).collect()));
        }
    });
}

pub(super) fn session(
    store: &Store,
    row: &Replica,
    pid: Option<u32>,
    hint: Option<&str>,
) -> Option<String> {
    let projects = store.projects().ok()?;
    let belongs = |id: &str| {
        frame::valid_id(id)
            && store.session(id).is_ok_and(|s| {
                let path = s.directory.as_deref().or_else(|| {
                    projects
                        .iter()
                        .find(|p| p.id == s.project_id)
                        .map(|p| p.path.as_str())
                });
                path.is_some_and(|p| {
                    #[cfg(windows)]
                    {
                        crate::winpath::starts_with(p, &row.path)
                    }
                    #[cfg(not(windows))]
                    {
                        Path::new(p).starts_with(&row.path)
                    }
                })
            })
    };
    #[cfg(windows)]
    {
        if let Some(id) = pid
            .and_then(crate::system::job::session_of)
            .filter(|id| belongs(id))
        {
            return Some(id);
        }
    }
    #[cfg(not(windows))]
    {
        let mut current = pid;
        for _ in 0..24 {
            let Some(pid) = current.filter(|&pid| pid > 1) else {
                break;
            };
            if let Some(id) =
                crate::system::env_var(pid, crate::resources::SESSION_ENV).filter(|id| belongs(id))
            {
                return Some(id);
            }
            current = crate::system::process(pid)
                .map(|process| process.ppid)
                .filter(|&parent| parent != pid);
        }
    }
    hint.filter(|id| belongs(id)).map(str::to_owned)
}

pub(super) fn start(
    state: &AppState,
    row: &Replica,
    stream: &str,
    session: Option<&str>,
) -> Result<(), PoolError> {
    if !frame::valid_id(stream) {
        return Ok(());
    }
    let at = now();
    if state.store.0.lock().unwrap().execute("INSERT OR IGNORE INTO pool_pushes(stream,replica_id,session,state,created_at,updated_at)
        SELECT ?1,id,?3,?4,?5,?5 FROM pool_replicas WHERE id=?2",params![stream,row.id,session,OPEN,at]).map_err(PoolError::internal)?>0 {
        state.pool_flows.replica(&row.id,Some(stream),OPEN);
    }
    Ok(())
}

fn update(
    state: &AppState,
    row: &Replica,
    stream: &str,
    result: &RemoteResult,
) -> Result<(), PoolError> {
    let tx = result.tx.as_deref().filter(|id| frame::valid_id(id));
    let commit = result.commit.as_deref().filter(|id| frame::valid_oid(id));
    let resolution = result
        .resolution
        .as_deref()
        .filter(|s| matches!(*s, "retry" | "apply_b" | "keep_a" | "restore" | "abandoned"));
    let at = now();
    // EXIT、斷線查詢及背景對帳可能交錯；在同一筆更新判斷，不讓較早的回覆倒退已知結果。
    let changed=state.store.0.lock().unwrap().execute("UPDATE pool_pushes SET state=?3,tx=COALESCE(?4,tx),message=?5,commit_oid=COALESCE(?6,commit_oid),items=COALESCE(?7,items),resolution=COALESCE(?8,resolution),branch=COALESCE(?10,branch),updated_at=?9
        WHERE replica_id=?1 AND stream=?2
          AND (state IN ('applying','unknown') OR state='conflict' AND ?3 IN ('synced','resolved')
               OR state='not_received' AND ?3 IN ('synced','resolved','conflict'))
          AND (state IS NOT ?3 OR (?4 IS NOT NULL AND tx IS NOT ?4) OR message IS NOT ?5 OR (?6 IS NOT NULL AND commit_oid IS NOT ?6) OR (?7 IS NOT NULL AND items IS NOT ?7) OR (?8 IS NOT NULL AND resolution IS NOT ?8) OR (?10 IS NOT NULL AND branch IS NOT ?10))",
        params![row.id,stream,result.state,tx,result.message,commit,result.items,resolution,at,result.branch()]).map_err(PoolError::internal)?;
    if changed > 0 {
        state
            .pool_flows
            .replica(&row.id, Some(stream), &result.state);
    }
    Ok(())
}

fn bare(state: &str, tx: Option<String>, message: Option<String>) -> RemoteResult {
    RemoteResult {
        state: state.into(),
        tx,
        message,
        commit: None,
        items: None,
        resolution: None,
        branch: None,
    }
}

pub(super) fn discard_empty(state: &AppState, row: &Replica, stream: &str) {
    if state
        .store
        .0
        .lock()
        .unwrap()
        .execute(
            "DELETE FROM pool_pushes WHERE replica_id=?1 AND stream=?2 AND state='applying'",
            params![row.id, stream],
        )
        .unwrap_or(0)
        > 0
    {
        state.pool_flows.replica(&row.id, Some(stream), "removed");
    }
}

pub(super) fn exited(
    state: &AppState,
    row: &Replica,
    stream: &str,
    exit: Exit,
    notice: Option<String>,
) -> Result<(), PoolError> {
    // receive-pack 可在拒絕引用時仍以 0 退出。只有 A 寫回事務明確回 synced 才算成功。
    let kind = match (exit.code, exit.state.as_deref()) {
        (0, Some("synced")) => "synced",
        (_, Some("conflict")) => "conflict",
        (_, Some("unknown")) => UNKNOWN,
        _ => "not_received",
    };
    let message = notice.or_else(|| Some(text(row, kind)));
    update(state, row, stream, &bare(kind, exit.tx, message))
}

pub(super) fn rejected(state: &AppState, row: &Replica, stream: &str, reason: String) {
    let _ = update(
        state,
        row,
        stream,
        &bare(
            "not_received",
            None,
            Some(reason.chars().take(300).collect()),
        ),
    );
}

fn text(row: &Replica, state: &str) -> String {
    let name = &row.server_name;
    match state {
        "synced" => format!("已写回「{name}」的目录"),
        "conflict" => format!("「{name}」有待处理的写回冲突"),
        "resolved" => format!("「{name}」已处理写回冲突"),
        "not_received" => format!("「{name}」未收下这次推送"),
        "applying" => format!("「{name}」已收下，正在写回"),
        _ => "结果待确认".into(),
    }
}

async fn query(state: &AppState, row: &Replica, stream: &str) -> Result<RemoteResult, PoolError> {
    proxy::push_status(state, &row.server_id, &row.folder_id, stream).await
}

pub(super) async fn lost(state: &AppState, row: &Replica, stream: &str) -> String {
    let result = match query(state, row, stream).await {
        Ok(mut result)
            if matches!(
                result.state.as_str(),
                "synced" | "conflict" | "resolved" | "not_received"
            ) =>
        {
            if result.message.is_none() {
                result.message = Some(text(row, &result.state));
            }
            result
        }
        _ => bare(UNKNOWN, None, Some(text(row, UNKNOWN))),
    };
    let _ = update(state, row, stream, &result);
    format!("tap-pool: 查询结果：{}\n", text(row, &result.state))
}

pub(super) async fn enrich(state: &AppState, row: &Replica, stream: &str) {
    if let Ok(mut result) = query(state, row, stream).await {
        // 查詢早於對帳時不覆蓋已收到的最終 EXIT；保留 Git 剛送回的寫回提示。
        let changed=state.store.0.lock().unwrap().execute("UPDATE pool_pushes SET commit_oid=COALESCE(?3,commit_oid),items=COALESCE(?4,items),branch=COALESCE(?5,branch)
             WHERE stream=?1 AND replica_id=?2 AND ((?3 IS NOT NULL AND commit_oid IS NOT ?3) OR (?4 IS NOT NULL AND items IS NOT ?4) OR (?5 IS NOT NULL AND branch IS NOT ?5))",
            params![stream,row.id,result.commit.take().filter(|id|frame::valid_oid(id)),result.items,result.branch()]).unwrap_or(0);
        if changed > 0 {
            state
                .pool_flows
                .replica(&row.id, Some(stream), &result.state);
        }
    }
}

/// 要重新查詢的推送，以及它是不是已記成衝突。結果未定的優先；已記成衝突的之後可能在 A 處理完，另外只查最近的
/// 幾筆，不讓永遠不處理的舊紀錄佔滿名額。
fn unsettled(store: &Store, id: &str) -> Result<Vec<(String, bool)>, PoolError> {
    let conn = store.0.lock().unwrap();
    let mut sql = conn
        .prepare(
            "SELECT stream,0 FROM (SELECT stream FROM pool_pushes
                WHERE replica_id=?1 AND state IN ('unknown','applying') ORDER BY created_at LIMIT 12)
             UNION ALL SELECT stream,1 FROM (SELECT stream FROM pool_pushes
                WHERE replica_id=?1 AND state='conflict' ORDER BY created_at DESC,stream DESC LIMIT 4)",
        )
        .map_err(PoolError::internal)?;
    let rows = sql
        .query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(PoolError::internal)?;
    rows.collect::<rusqlite::Result<_>>()
        .map_err(PoolError::internal)
}

pub(super) async fn recheck(state: &AppState, row: &Replica) -> Result<(), PoolError> {
    let waiting = unsettled(&state.store, &row.id)?;
    // 重新查詢整組亦受上限，不重傳任何 Git DATA。
    use futures_util::StreamExt;
    let _ = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        futures_util::stream::iter(waiting).for_each_concurrent(
            4,
            |(stream, conflict): (_, bool)| async move {
                if let Ok(mut result) = query(state, row, &stream).await {
                    if match result.state.as_str() {
                        "synced" | "resolved" => true,
                        "conflict" | "not_received" => !conflict,
                        _ => false,
                    } {
                        if result.message.is_none() {
                            result.message = Some(text(row, &result.state));
                        }
                        let _ = update(state, row, &stream, &result);
                    }
                }
            },
        ),
    )
    .await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn late_push_results_cannot_reopen_a_terminal_receipt() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let id = "00000000-0000-0000-0000-000000000001";
        let stream = "00000000-0000-0000-0000-000000000002";
        state.store.0.lock().unwrap().execute("INSERT INTO pool_replicas (id,server_id,folder_id,name,path,state,epoch,created_at,source_name) VALUES (?1,'server','folder','demo','unused','ready',1,1,'owner')",[id]).unwrap();
        let row = super::super::replicas::get(&state.store, id).unwrap();
        start(&state, &row, stream, None).unwrap();
        for status in [
            "conflict",
            "unknown",
            "resolved",
            "conflict",
            "not_received",
        ] {
            update(&state, &row, stream, &bare(status, None, None)).unwrap();
        }
        assert_eq!(
            find(&state.store, id, stream).unwrap().unwrap().state,
            "resolved"
        );
    }

    #[test]
    fn restarting_marks_incomplete_pushes_unknown_without_rewriting_results() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        store.0.lock().unwrap().execute_batch("INSERT INTO pool_pushes(stream,replica_id,state,created_at,updated_at) VALUES ('waiting','copy','applying',1,1),('done','copy','synced',1,1);").unwrap();
        interrupted_at_startup(&store).unwrap();
        let rows = list(&store, "copy").unwrap();
        assert_eq!(
            rows.iter()
                .find(|row| row.stream == "waiting")
                .unwrap()
                .state,
            "unknown"
        );
        assert_eq!(
            rows.iter().find(|row| row.stream == "done").unwrap().state,
            "synced"
        );
    }

    #[test]
    fn old_conflicts_do_not_crowd_out_pushes_without_a_result() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let conn = store.0.lock().unwrap();
        for (state, count) in [("conflict", 30), ("unknown", 3), ("synced", 2)] {
            for i in 0..count {
                conn.execute(
                    "INSERT INTO pool_pushes(stream,replica_id,state,created_at,updated_at) VALUES(?1,'copy',?2,?3,1)",
                    params![format!("{state}-{i:02}"), state, i],
                )
                .unwrap();
            }
        }
        drop(conn);
        let mut found = unsettled(&store, "copy").unwrap();
        found.sort();
        let expected = [
            ("conflict-26", true),
            ("conflict-27", true),
            ("conflict-28", true),
            ("conflict-29", true),
            ("unknown-00", false),
            ("unknown-01", false),
            ("unknown-02", false),
        ];
        assert_eq!(found, expected.map(|(id, old)| (id.to_string(), old)));
    }

    #[cfg(windows)]
    #[tokio::test]
    async fn windows_pool_watch_claims_child_and_descendant_via_job() {
        let mut cmd = tokio::process::Command::new("cmd");
        cmd.args(["/C", "ping -n 30 127.0.0.1 >NUL"])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        let mut child = cmd.spawn().unwrap();
        let watch = Watch::new_child(&child).unwrap();
        let pid = child.id().unwrap();
        // 透過 Job 比對自己與子孫程序，不依賴 Windows 不提供的 ppid。
        claim_error(Some(pid), "busy", "共享文件夹正忙");
        assert_eq!(
            watch.outcome().error,
            Some(("busy".into(), "共享文件夹正忙".into()))
        );
        claim(Some(pid), "stream-1");
        assert_eq!(watch.outcome().stream.as_deref(), Some("stream-1"));
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}
