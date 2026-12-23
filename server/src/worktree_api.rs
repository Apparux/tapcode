//! worktree 的 HTTP 介面：新建會話表單要的分支、會話 worktree 的狀態、合併回 base、從 base 同步、
//! 刪除。git 的工作都在 `worktree`，這裡只找出會話、檢查 CLI 有沒有在跑，並把結果寫回會話資料。

use crate::{
    sessions::Manager,
    storage::{now, SessionInfo, Store},
    worktree::{self, Mode, Refused, Removal, Worktree},
    AppState,
};
use axum::{
    extract::{rejection::QueryRejection, Path, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{path::PathBuf, sync::atomic::Ordering, sync::Arc};
use uuid::Uuid;

/// 失敗的回應：一般錯誤是 400 `{error}`；拒絕與衝突是 409，附上 `code` 與檔案，網頁依此再確認一次。
pub struct Failure(StatusCode, Value);

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        (self.0, Json(self.1)).into_response()
    }
}

impl From<anyhow::Error> for Failure {
    fn from(error: anyhow::Error) -> Self {
        match error.downcast_ref::<Refused>() {
            Some(refused) => Self(
                StatusCode::CONFLICT,
                json!({"error": refused.message, "code": refused.code, "files": refused.files}),
            ),
            None => Self(StatusCode::BAD_REQUEST, json!({"error": error.to_string()})),
        }
    }
}

fn missing(message: &str) -> Failure {
    Failure(StatusCode::NOT_FOUND, json!({"error": message}))
}

type Reply<T> = Result<Json<T>, Failure>;

pub fn routes() -> Router<Arc<AppState>> {
    Router::new()
        .route("/projects/{id}/worktree/bases", get(bases))
        .route("/sessions/{id}/worktree", get(status).delete(remove))
        .route("/sessions/{id}/worktree/merge", post(merge))
        .route("/sessions/{id}/worktree/sync", post(sync))
        .route("/sessions/{id}/worktree/changes", get(changes))
}

/// 會話的 worktree 與它所屬的專案。
struct Target {
    project: PathBuf,
    worktree: Worktree,
    /// 用這個 worktree 的 CLI 還在跑（恢復過的會話與原會話共用同一個 worktree）。
    running: bool,
}

fn target(state: &AppState, id: &str) -> Result<Target, Failure> {
    if Uuid::parse_str(id).is_err() {
        return Err(missing("会话不存在"));
    }
    let live = state.sessions.live.lock().unwrap().get(id).cloned();
    let info: SessionInfo = match live {
        Some(runtime) => runtime.info.lock().unwrap().clone(),
        None => state.store.session(id).map_err(|_| missing("会话不存在"))?,
    };
    let worktree = info
        .worktree
        .filter(Worktree::live)
        .ok_or_else(|| missing("这个会话没有 worktree"))?;
    let project = state
        .store
        .projects()
        .map_err(Failure::from)?
        .into_iter()
        .find(|project| project.id == info.project_id)
        .map(|project| PathBuf::from(project.path))
        .ok_or_else(|| missing("项目不存在"))?;
    let running = in_use(&state.sessions, &worktree.path);
    Ok(Target {
        project,
        worktree,
        running,
    })
}

/// 在背景執行緒做 git 的工作（每個命令最多 30 秒），不卡住伺服器。
async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> anyhow::Result<T> + Send + 'static,
) -> Result<T, Failure> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| Failure::from(anyhow::Error::new(error)))?
        .map_err(Failure::from)
}

/// 新建會話表單：專案是不是 git 倉庫、目前的分支，以及可以當 base 的本地分支。
async fn bases(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<worktree::Bases> {
    let project = state
        .store
        .projects()
        .map_err(Failure::from)?
        .into_iter()
        .find(|project| project.id == id)
        .ok_or_else(|| missing("项目不存在"))?;
    let path = PathBuf::from(project.path);
    Ok(Json(blocking(move || Ok(worktree::bases(&path))).await?))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct StatusReply {
    #[serde(flatten)]
    status: worktree::Status,
    running: bool,
}

/// worktree 的狀態：相對 base 領先、落後，沒提交的改動、沒解決的衝突，主工作目錄在哪個分支。
async fn status(State(state): State<Arc<AppState>>, Path(id): Path<String>) -> Reply<StatusReply> {
    let target = target(&state, &id)?;
    let running = target.running;
    let status = blocking(move || Ok(worktree::status(&target.project, &target.worktree))).await?;
    Ok(Json(StatusReply { status, running }))
}

/// 取出會話存活且目錄仍存在的 worktree（供事件連線監聽變更使用）。
pub(crate) fn worktree_of(state: &AppState, id: &str) -> Option<Worktree> {
    let worktree = target(state, id).ok()?.worktree;
    worktree.exists().then_some(worktree)
}

/// 方案比較：這個 worktree 從 base 開出來之後改了什麼（還沒提交的也算）。
async fn changes(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<crate::git::BranchChanges> {
    let worktree = target(&state, &id)?.worktree;
    if !worktree.exists() {
        return Err(missing("worktree 的目录已经不在了"));
    }
    let changes = crate::git::since(&worktree.dir(), &worktree.base, &worktree.base_commit)
        .await
        .map_err(Failure::from)?;
    Ok(Json(changes))
}

#[derive(Deserialize)]
struct MergeRequest {
    mode: Mode,
    #[serde(default)]
    message: Option<String>,
    /// 先把 worktree 裡沒提交的改動提交（這是提交信息），再合併。
    #[serde(default)]
    commit: Option<String>,
}

/// 合併回 base（在主工作目錄執行）；有衝突時還原，回 409 與衝突的檔案。
async fn merge(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(request): Json<MergeRequest>,
) -> Reply<worktree::Merged> {
    if [request.message.as_deref(), request.commit.as_deref()]
        .into_iter()
        .flatten()
        .any(|message| message.len() > 4096 || message.contains('\0'))
    {
        return Err(Failure(
            StatusCode::BAD_REQUEST,
            json!({"error": "提交信息太长"}),
        ));
    }
    let target = target(&state, &id)?;
    Ok(Json(
        blocking(move || {
            if let Some(message) = request.commit.as_deref() {
                worktree::commit_all(&target.worktree, message)?;
            }
            worktree::merge(
                &target.project,
                &target.worktree,
                request.mode,
                request.message.as_deref(),
            )
        })
        .await?,
    ))
}

/// 從 base 同步（在 worktree 裡合併）：有衝突就停在合併中，回傳衝突的檔案，讓 CLI 解決。
async fn sync(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<worktree::Synced> {
    let target = target(&state, &id)?;
    Ok(Json(
        blocking(move || worktree::sync(&target.worktree)).await?,
    ))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct RemoveQuery {
    force: Option<String>,
    delete_branch: Option<String>,
    force_branch: Option<String>,
}

fn flag(value: &Option<String>) -> bool {
    matches!(value.as_deref(), Some("1" | "true"))
}

/// 刪除 worktree：CLI 還在跑時先要求結束；有沒提交的改動、要刪的分支還沒合併時回 409 再確認。
/// 刪掉之後，用這個 worktree 的會話都記下刪除的時間（之後像一般會話，在專案目錄裡恢復）。
async fn remove(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<RemoveQuery>, QueryRejection>,
) -> Reply<worktree::Removed> {
    let Query(query) =
        query.map_err(|_| Failure(StatusCode::BAD_REQUEST, json!({"error": "查询参数无效"})))?;
    let options = Removal {
        force: flag(&query.force),
        delete_branch: flag(&query.delete_branch),
        force_branch: flag(&query.force_branch),
    };
    let target = target(&state, &id)?;
    if target.running {
        return Err(Failure::from(anyhow::Error::new(Refused {
            code: "running",
            message: "会话的 CLI 还在运行：先结束它，再删除 worktree".into(),
            files: Vec::new(),
        })));
    }
    let path = target.worktree.path.clone();
    let removed =
        blocking(move || worktree::remove(&target.project, &target.worktree, options)).await?;
    let state = Arc::clone(&state);
    blocking(move || mark_removed(&state, &path)).await?;
    Ok(Json(removed))
}

/// 有沒有還在跑的會話用著這個 worktree（恢復過的會話與原會話共用同一個 worktree；正在結束、程序還沒結束的也算）。
pub fn in_use(sessions: &Manager, path: &str) -> bool {
    sessions.live.lock().unwrap().values().any(|runtime| {
        let info = runtime.info.lock().unwrap();
        info.status == "running"
            && info
                .worktree
                .as_ref()
                .is_some_and(|other| other.path == path)
    })
}

/// 用這個 worktree 的會話（原會話與恢復出來的新執行）都記下刪除的時間，並通知各頁面。
pub fn mark_removed(state: &AppState, path: &str) -> anyhow::Result<()> {
    mark_removed_in(&state.sessions, &state.store, path)
}

/// 同 `mark_removed`：執行中的會話改它在記憶體裡的那一份再存（程序結束時存的是這一份，不會把刪除的時間蓋掉），
/// 其他的改資料庫裡的那一份。團隊歸檔時清理 worktree 也照這個做。
pub fn mark_removed_in(sessions: &Manager, store: &Store, path: &str) -> anyhow::Result<()> {
    let at = now();
    let projects = store.projects()?;
    let mark = |info: &mut SessionInfo| mark_directory_removed(info, path, at, &projects);
    let mut updated = std::collections::HashSet::new();
    for runtime in sessions.live_runtimes() {
        let saved = {
            let mut info = runtime.info.lock().unwrap();
            mark(&mut info).then(|| info.clone())
        };
        if let Some(info) = saved {
            store.update_session(&info)?;
            runtime.touch();
            updated.insert(info.id);
        }
    }
    for mut info in store.sessions()? {
        if !updated.contains(&info.id) && mark(&mut info) {
            store.update_session(&info)?;
        }
    }
    sessions.catalog.fetch_add(1, Ordering::Relaxed);
    sessions.changed.notify_waiters();
    Ok(())
}

fn mark_directory_removed(
    info: &mut SessionInfo,
    path: &str,
    at: u64,
    projects: &[crate::storage::Project],
) -> bool {
    let Some(worktree) = info
        .worktree
        .as_mut()
        .filter(|tree| tree.path == path && tree.removed_at.is_none())
    else {
        return false;
    };
    worktree.removed_at = Some(at);
    // 工作樹被刪除後，恢復回專案目錄；CLI 參數也不能再指向之前選過的子目錄。
    if info.directory.take().is_some() {
        if let Some(project) = projects
            .iter()
            .find(|project| project.id == info.project_id)
        {
            if let Some(cli) = crate::agents::defs::Kind::of(&info.agent).cli() {
                info.args = cli.directory_args(
                    std::mem::take(&mut info.args),
                    std::path::Path::new(&project.path),
                );
            }
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removing_a_worktree_resets_the_cli_directory_when_the_conversation_is_restored() {
        let mut info: SessionInfo = serde_json::from_value(json!({
            "id":"s", "projectId":"p", "title":"test", "agent":"codex", "executable":"codex",
            "args":["--cd","/tree/nodeseek","resume","conversation"], "createdAt":1, "status":"exited", "exitCode":0,
            "directory":"/tree/nodeseek",
            "worktree":{"name":"test","path":"/tree","branch":"test","base":"main","baseCommit":"abc"}
        })).unwrap();
        let projects = [crate::storage::Project {
            id: "p".into(),
            name: "Project".into(),
            path: "/project".into(),
        }];
        assert!(mark_directory_removed(&mut info, "/tree", 2, &projects));
        assert_eq!(info.directory, None);
        assert_eq!(info.args, ["--cd", "/project", "resume", "conversation"]);
        assert_eq!(info.worktree.as_ref().unwrap().removed_at, Some(2));
        assert!(!mark_directory_removed(&mut info, "/tree", 3, &projects));
    }
}
