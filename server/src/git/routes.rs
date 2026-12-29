//! 以會話為單位的 git API：`/api/v1/sessions/{id}/git/...`。工作目錄一律由
//! `Manager::work_dir` 決定（現在是專案目錄，之後每個會話有自己的 worktree 時改成它）。
//! 寫入成功後回傳新的狀態，前端直接換上、再讓相關的查詢重抓。

use super::cmd::{GitError, Kind, Repo};
use super::{log, pr, refs, tags, write, Status};
use crate::AppState;
use axum::{
    extract::{
        rejection::{JsonRejection, QueryRejection},
        Path, Query, State,
    },
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::json;
use std::{path::PathBuf, sync::Arc};

pub fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/sessions/{id}/git", get(status))
        .route("/sessions/{id}/git/compare", get(compare))
        .route("/sessions/{id}/git/diff", get(diff))
        .route(
            "/sessions/{id}/git/branches",
            get(branches).post(create_branch),
        )
        .route("/sessions/{id}/git/branches/delete", post(delete_branch))
        .route("/sessions/{id}/git/log", get(log_page))
        .route("/sessions/{id}/git/commits/{hash}", get(commit))
        .route("/sessions/{id}/git/commits/{hash}/diff", get(commit_diff))
        .route("/sessions/{id}/git/push-preview", get(push_preview))
        .route("/sessions/{id}/git/stash", get(stashes).post(stash))
        .route("/sessions/{id}/git/unstash", post(unstash))
        .route("/sessions/{id}/git/commit", post(commit_files))
        .route("/sessions/{id}/git/discard", post(discard))
        .route("/sessions/{id}/git/revert-hunk", post(revert_hunk))
        .route(
            "/sessions/{id}/git/pr",
            get(pull_info).post(create_pull).patch(update_pull),
        )
        .route("/sessions/{id}/git/pr/prefill", get(pull_prefill))
        .route("/sessions/{id}/git/pr/merge", post(merge_pull))
        .route("/sessions/{id}/git/pr/state", post(pull_state))
        .route("/sessions/{id}/git/pr/checks/log", get(pull_check_log))
        .route("/projects/{id}/github/issues", get(project_github_issues))
        .route("/sessions/{id}/git/resolve", post(resolve))
        .route("/sessions/{id}/git/checkout", post(checkout))
        .route("/sessions/{id}/git/merge", post(merge))
        .route("/sessions/{id}/git/rebase", post(rebase))
        .route("/sessions/{id}/git/fetch", post(fetch))
        .route("/sessions/{id}/git/update", post(update))
        .route("/sessions/{id}/git/pull", post(pull))
        .route("/sessions/{id}/git/push", post(push))
        .route("/sessions/{id}/git/abort", post(abort))
        .route("/sessions/{id}/git/continue", post(proceed))
        .route("/sessions/{id}/git/skip", post(skip))
        .route("/sessions/{id}/git/cherry-pick", post(cherry_pick))
        .route("/sessions/{id}/git/revert", post(revert))
        .route("/sessions/{id}/git/reset", post(reset))
        .route("/sessions/{id}/git/tag", post(tag))
        .route("/sessions/{id}/git/tags", get(tags))
        .route("/sessions/{id}/git/tags/remote", get(remote_tags))
        .route("/sessions/{id}/git/tags/push", post(push_tag))
        .route("/sessions/{id}/git/tags/delete", post(delete_tag))
        .route("/sessions/{id}/git/detach", post(detach))
}

/// 失敗的回應：`{ error, kind, detail }`。參數不對是 400，遠端認證或網路是 502，逾時 504，
/// 其他（衝突、未完全合併、有改動擋住…）是 409。
pub struct Failure(StatusCode, GitError);

impl From<GitError> for Failure {
    fn from(error: GitError) -> Self {
        let code = match error.kind {
            Kind::Invalid => StatusCode::BAD_REQUEST,
            Kind::Auth | Kind::Network => StatusCode::BAD_GATEWAY,
            Kind::Timeout => StatusCode::GATEWAY_TIMEOUT,
            _ => StatusCode::CONFLICT,
        };
        Self(code, error)
    }
}

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        (self.0, Json(&self.1)).into_response()
    }
}

type Reply<T> = Result<Json<T>, Failure>;

fn missing() -> Failure {
    Failure(
        StatusCode::NOT_FOUND,
        GitError::new(Kind::Invalid, "会话不存在"),
    )
}

/// 會話的工作目錄（在 worktree 裡工作的會話是那個 worktree）；worktree 被外部刪掉時回錯誤。
fn work_dir(state: &AppState, id: &str) -> Result<PathBuf, Failure> {
    match state.sessions.work_dir(id) {
        Ok(Some(dir)) => Ok(dir),
        Ok(None) => Err(missing()),
        Err(error) => Err(Failure(
            StatusCode::CONFLICT,
            GitError::new(Kind::Invalid, &error.to_string()),
        )),
    }
}

async fn repo(state: &AppState, id: &str) -> Result<Repo, Failure> {
    Ok(Repo::open(&work_dir(state, id)?).await?)
}

fn body<T>(body: Result<Json<T>, JsonRejection>) -> Result<T, Failure> {
    body.map(|Json(value)| value).map_err(|rejection| {
        GitError::invalid(format!("请求格式不对：{}", rejection.body_text())).into()
    })
}

fn query<T: DeserializeOwned>(query: Result<Query<T>, QueryRejection>) -> Result<T, Failure> {
    query
        .map(|Query(value)| value)
        .map_err(|_| GitError::invalid("缺少参数").into())
}

fn other(error: anyhow::Error) -> Failure {
    GitError::new(Kind::Other, error.to_string()).into()
}

/// 寫入成功：新的狀態加上那一句話（以及拉取要你選、推送失敗等補充）。寫入之後讀不到狀態（逾時、倉庫忙）時不帶
/// `status`，照樣回成功：寫入已經做了，回失敗會讓使用者重複提交或推送；頁面沒拿到狀態時自己重讀。
#[derive(Serialize)]
struct Written {
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<Status>,
    #[serde(flatten)]
    done: write::Done,
}

async fn written(repo: &Repo, done: write::Done) -> Reply<Written> {
    let status = super::status(&repo.dir).await.ok();
    Ok(Json(Written { status, done }))
}

// ---------- 讀取 ----------

/// 工作目錄的狀態：分支、與上游的差距、改了哪些檔案、是否停在合併或變基中途。
async fn status(State(state): State<Arc<AppState>>, Path(id): Path<String>) -> Reply<Status> {
    let dir = work_dir(&state, &id)?;
    Ok(Json(super::status(&dir).await.map_err(other)?))
}

/// 「对比分支」：這個分支相對預設分支分岔點的改動；沒有可以比較的分支時是 null。
async fn compare(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<Option<super::BranchChanges>> {
    let dir = work_dir(&state, &id)?;
    Ok(Json(super::branch(&dir).await.map_err(other)?))
}

#[derive(Deserialize)]
struct DiffQuery {
    path: String,
    /// `branch`：對預設分支的分岔點；省略時對 HEAD。
    base: Option<String>,
}

async fn diff(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<DiffQuery>, QueryRejection>,
) -> Reply<serde_json::Value> {
    let params: DiffQuery = query(params)?;
    let dir = work_dir(&state, &id)?;
    let (text, truncated) = match params.base.as_deref() {
        Some("branch") => super::branch_diff(&dir, &params.path).await,
        _ => super::diff(&dir, &params.path).await,
    }
    .map_err(|error| Failure::from(GitError::invalid(error.to_string())))?;
    Ok(Json(json!({"text": text, "truncated": truncated})))
}

async fn branches(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<refs::Branches> {
    Ok(Json(refs::list(&repo(&state, &id).await?).await?))
}

async fn tags(State(state): State<Arc<AppState>>, Path(id): Path<String>) -> Reply<tags::Tags> {
    Ok(Json(tags::list(&repo(&state, &id).await?).await?))
}

#[derive(Deserialize)]
struct RemoteTagsQuery {
    remote: Option<String>,
}

async fn remote_tags(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<RemoteTagsQuery>, QueryRejection>,
) -> Reply<tags::RemoteTags> {
    let params: RemoteTagsQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    Ok(Json(
        tags::list_remote(&repo, params.remote.as_deref()).await?,
    ))
}

#[derive(Deserialize)]
struct LogQuery {
    #[serde(default)]
    scope: log::Scope,
    #[serde(default)]
    query: String,
    #[serde(default)]
    skip: usize,
    limit: Option<usize>,
}

async fn log_page(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<LogQuery>, QueryRejection>,
) -> Reply<log::Page> {
    let params: LogQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    Ok(Json(
        log::page(
            &repo,
            params.scope,
            &params.query,
            params.skip,
            params.limit.unwrap_or(200),
        )
        .await?,
    ))
}

async fn commit(
    State(state): State<Arc<AppState>>,
    Path((id, hash)): Path<(String, String)>,
) -> Reply<log::Detail> {
    let repo = repo(&state, &id).await?;
    Ok(Json(log::detail(&repo, &hash).await?))
}

#[derive(Deserialize)]
struct PathQuery {
    path: String,
}

async fn commit_diff(
    State(state): State<Arc<AppState>>,
    Path((id, hash)): Path<(String, String)>,
    params: Result<Query<PathQuery>, QueryRejection>,
) -> Reply<serde_json::Value> {
    let params: PathQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    let (text, truncated) = log::file_diff(&repo, &hash, &params.path).await?;
    Ok(Json(json!({"text": text, "truncated": truncated})))
}

#[derive(Deserialize)]
struct BranchQuery {
    branch: Option<String>,
}

async fn push_preview(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<BranchQuery>, QueryRejection>,
) -> Reply<write::PushPreview> {
    let params: BranchQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    Ok(Json(
        write::push_preview(&repo, params.branch.as_deref()).await?,
    ))
}

async fn stashes(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<Vec<write::Stash>> {
    Ok(Json(write::stashes(&repo(&state, &id).await?).await?))
}

// ---------- 寫入 ----------

/// 寫入的 handler 都長一樣：找到會話的倉庫、讀 JSON、做、回新的狀態。
macro_rules! writes {
    ($($name:ident: $request:ty => $op:path;)*) => {$(
        async fn $name(
            State(state): State<Arc<AppState>>,
            Path(id): Path<String>,
            request: Result<Json<$request>, JsonRejection>,
        ) -> Reply<Written> {
            let request: $request = body(request)?;
            let repo = repo(&state, &id).await?;
            let done = $op(&repo, &request).await?;
            state.pr_feed.kick(&id);
            written(&repo, done).await
        }
    )*};
}

writes! {
    commit_files: write::CommitRequest => write::commit_and_push;
    resolve: write::ResolveRequest => write::resolve;
    checkout: write::CheckoutRequest => write::checkout;
    create_branch: write::BranchRequest => write::create_branch;
    delete_branch: write::DeleteRequest => write::delete_branch;
    merge: write::MergeRequest => write::merge;
    rebase: write::RebaseRequest => write::rebase;
    fetch: write::FetchRequest => write::fetch;
    update: write::UpdateRequest => write::update_branch;
    pull: write::PullRequest => write::pull;
    push: write::PushRequest => write::push;
    stash: write::StashRequest => write::stash;
    unstash: write::StashTarget => write::unstash;
    cherry_pick: write::HashRequest => write::cherry_pick;
    revert: write::HashRequest => write::revert;
    reset: write::ResetRequest => write::reset;
    tag: write::TagRequest => write::tag;
    push_tag: tags::PushTagRequest => tags::push;
    delete_tag: tags::DeleteTagRequest => tags::delete;
    detach: write::HashRequest => write::detach;
}

#[derive(Deserialize)]
struct PathsRequest {
    paths: Vec<String>,
}

async fn discard(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<PathsRequest>, JsonRejection>,
) -> Reply<Written> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let done = write::discard(&repo, &request.paths).await?;
    written(&repo, done).await
}

fn session_worktree_base(state: &AppState, id: &str) -> Option<String> {
    let info = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(id)
        .map(|rt| rt.info.lock().unwrap().clone())
        .or_else(|| state.store.session(id).ok())?;
    info.worktree
        .filter(crate::worktree::Worktree::live)
        .map(|wt| wt.base)
}

fn session_display_title(state: &AppState, id: &str) -> Option<String> {
    state.store.session_label(id).or_else(|| {
        state
            .sessions
            .live
            .lock()
            .unwrap()
            .get(id)
            .map(|rt| rt.info.lock().unwrap().title.clone())
    })
}

/// 目前分支的 PR 與 CI（見 pr.rs）：gh 用不了時是 available: false 與原因，不算錯誤。
async fn pull_info(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Reply<pr::PullInfo> {
    let repo = repo(&state, &id).await?;
    let wt_base = session_worktree_base(&state, &id);
    let status = super::status(&repo.dir).await.map_err(other)?;
    Ok(Json(
        pr::info_for_session(&repo, &status, wt_base.as_deref()).await,
    ))
}

#[derive(Deserialize, Default)]
struct PrefillQuery {
    base: Option<String>,
}

/// 建立 PR 表單預填：候選基礎分支、未合併提交數與建議標題／描述。
async fn pull_prefill(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<PrefillQuery>, QueryRejection>,
) -> Reply<pr::Prefill> {
    let params: PrefillQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    let wt_base = session_worktree_base(&state, &id);
    let title = session_display_title(&state, &id);
    let status = super::status(&repo.dir).await.map_err(other)?;
    Ok(Json(
        pr::prefill(
            &repo,
            &status,
            params.base.as_deref(),
            wt_base.as_deref(),
            title.as_deref(),
        )
        .await?,
    ))
}

/// 在功能分支上建立 PR（還沒推送的先推送）。
async fn create_pull(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<pr::CreateRequest>, JsonRejection>,
) -> Reply<Written> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let wt_base = session_worktree_base(&state, &id);
    let status = super::status(&repo.dir).await.map_err(other)?;
    let done = pr::create_with_base(&repo, &status, &request, wt_base.as_deref()).await?;
    state.pr_feed.kick(&id);
    written(&repo, done).await
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PullActionReply {
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<Status>,
    info: pr::PullInfo,
    message: String,
}

async fn pull_action_reply(
    state: &AppState,
    id: &str,
    repo: &Repo,
    message: String,
) -> Reply<PullActionReply> {
    state.pr_feed.kick(id);
    let wt_base = session_worktree_base(state, id);
    let status = super::status(&repo.dir).await.ok();
    let info = match &status {
        Some(st) => pr::info_for_session(repo, st, wt_base.as_deref()).await,
        None => pr::PullInfo::default(),
    };
    Ok(Json(PullActionReply {
        status,
        info,
        message,
    }))
}

/// 編輯 PR 標題／描述或切換草稿狀態。
async fn update_pull(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<pr::UpdatePullRequest>, JsonRejection>,
) -> Reply<PullActionReply> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let message = pr::update_pull(&repo, &request).await?;
    pull_action_reply(&state, &id, &repo, message).await
}

/// 合併 PR（不在子工作樹切換分支，選配刪除遠端分支）。
async fn merge_pull(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<pr::MergePullRequest>, JsonRejection>,
) -> Reply<PullActionReply> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let status = super::status(&repo.dir).await.map_err(other)?;
    let message = pr::merge_pull(&repo, &status, &request).await?;
    pull_action_reply(&state, &id, &repo, message).await
}

/// 關閉或重新開啟 PR。
async fn pull_state(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<pr::PullStateRequest>, JsonRejection>,
) -> Reply<PullActionReply> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let message = pr::change_state(&repo, &request).await?;
    pull_action_reply(&state, &id, &repo, message).await
}

#[derive(Deserialize)]
struct CheckLogQuery {
    url: String,
    #[serde(default)]
    name: Option<String>,
}

/// 讀取當前倉庫 GitHub Actions 檢查的失敗日誌摘錄。
async fn pull_check_log(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<CheckLogQuery>, QueryRejection>,
) -> Reply<pr::CheckLog> {
    let params: CheckLogQuery = query(params)?;
    let repo = repo(&state, &id).await?;
    Ok(Json(pr::check_log(&repo, &params.url, params.name).await?))
}

#[derive(Deserialize, Default)]
struct IssuesQuery {
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    q: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
}

/// 列出專案對應 GitHub 倉庫的 Issues。
async fn project_github_issues(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    params: Result<Query<IssuesQuery>, QueryRejection>,
) -> Reply<pr::IssuesResponse> {
    let params: IssuesQuery = query(params)?;
    let issue_state = match params
        .state
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .as_deref()
    {
        None | Some("") | Some("open") => "open",
        Some("closed") => "closed",
        Some("all") => "all",
        Some(_) => return Err(GitError::invalid("状态参数无效").into()),
    };
    if let Some(q) = params.q.as_deref() {
        if q.contains('\0') || q.chars().count() > 200 {
            return Err(GitError::invalid("搜索词不能超过 200 个字符").into());
        }
    }
    let limit = match params.limit {
        None => 30,
        Some(n) if (1..=50).contains(&n) => n,
        Some(_) => return Err(GitError::invalid("数量范围须为 1–50").into()),
    };
    let project_path = tokio::task::spawn_blocking({
        let state = Arc::clone(&state);
        move || {
            state
                .store
                .projects()
                .ok()
                .and_then(|list| list.into_iter().find(|p| p.id == id))
                .map(|p| PathBuf::from(p.path))
        }
    })
    .await
    .map_err(|err| other(anyhow::Error::new(err)))?
    .ok_or_else(|| {
        Failure(
            StatusCode::NOT_FOUND,
            GitError::new(Kind::Invalid, "项目不存在"),
        )
    })?;

    Ok(Json(
        pr::list_issues(&project_path, issue_state, params.q.as_deref(), limit).await?,
    ))
}

/// 只撤銷一個檔案的其中一段（見 write::revert_hunk）。
async fn revert_hunk(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Result<Json<write::HunkRequest>, JsonRejection>,
) -> Reply<Written> {
    let request = body(request)?;
    let repo = repo(&state, &id).await?;
    let done = write::revert_hunk(&repo, &request).await?;
    written(&repo, done).await
}

/// 中止、繼續、跳過不帶參數。
macro_rules! steps {
    ($($name:ident => $op:path;)*) => {$(
        async fn $name(State(state): State<Arc<AppState>>, Path(id): Path<String>) -> Reply<Written> {
            let repo = repo(&state, &id).await?;
            let done = $op(&repo).await?;
            written(&repo, done).await
        }
    )*};
}

steps! {
    abort => write::abort;
    proceed => write::proceed;
    skip => write::skip;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo(dir: &std::path::Path) -> Repo {
        Repo {
            dir: dir.to_path_buf(),
            top: dir.to_path_buf(),
            git_dir: dir.join(".git"),
            common: dir.join(".git"),
        }
    }

    fn done() -> write::Done {
        write::Done {
            message: "已提交".into(),
            choice: None,
            warning: None,
        }
    }

    /// 寫入已經成功、接著讀狀態失敗（這裡用損壞的倉庫重現，逾時同理）：照樣回成功，只是不帶 status。
    #[tokio::test]
    async fn a_write_that_succeeded_stays_successful_when_the_status_cannot_be_read() {
        let broken = tempfile::tempdir().unwrap();
        std::fs::write(broken.path().join(".git"), "").unwrap();
        let Ok(Json(reply)) = written(&repo(broken.path()), done()).await else {
            panic!("寫入成功後讀不到狀態，不應該回失敗");
        };
        let json = serde_json::to_value(&reply).unwrap();
        assert!(json.get("status").is_none(), "{json}");
        assert_eq!(json["message"], "已提交");

        // 讀得到時照舊帶新的狀態。
        let good = tempfile::tempdir().unwrap();
        assert!(std::process::Command::new("git")
            .arg("-C")
            .arg(good.path())
            .args(["init", "-q", "-b", "main"])
            .status()
            .unwrap()
            .success());
        let Ok(Json(reply)) = written(&repo(good.path()), done()).await else {
            panic!("讀得到狀態時應該成功");
        };
        let json = serde_json::to_value(&reply).unwrap();
        assert_eq!(json["status"]["repo"], true);
    }

    #[tokio::test]
    async fn tag_routes_serve_local_remote_push_and_delete_over_http() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let work = root.path().join("work");
        let bare = root.path().join("remote.git");
        std::fs::create_dir_all(&data).unwrap();
        std::fs::create_dir_all(&work).unwrap();
        std::fs::create_dir_all(&bare).unwrap();
        let run_git = |dir: &std::path::Path, args: &[&str]| {
            let out = std::process::Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(args)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        run_git(&bare, &["init", "-q", "--bare"]);
        run_git(&work, &["init", "-q", "-b", "main"]);
        run_git(&work, &["config", "user.name", "t"]);
        run_git(&work, &["config", "user.email", "t@example.com"]);
        run_git(&work, &["config", "commit.gpgsign", "false"]);
        run_git(&work, &["config", "tag.gpgsign", "false"]);
        run_git(&work, &["remote", "add", "origin", bare.to_str().unwrap()]);
        std::fs::write(work.join("a.txt"), "hello\n").unwrap();
        run_git(&work, &["add", "-A"]);
        run_git(&work, &["commit", "-q", "-m", "initial"]);
        let c1 = run_git(&work, &["rev-parse", "HEAD"]);

        let state = AppState::for_test(&data);
        let project = state
            .store
            .add_project("demo", work.to_str().unwrap())
            .unwrap();
        let session_id = uuid::Uuid::new_v4().to_string();
        state
            .store
            .save_session(
                &serde_json::from_value(json!({
                    "id": session_id,
                    "projectId": project.id,
                    "title": "tag-test",
                    "agent": "shell",
                    "executable": "sh",
                    "args": [],
                    "createdAt": 1,
                    "status": "exited"
                }))
                .unwrap(),
            )
            .unwrap();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = router().with_state(state);
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let base = format!("http://{addr}/sessions/{session_id}/git");
        let client = reqwest::Client::new();

        let post_json = |url: String, body: serde_json::Value| {
            client
                .post(url)
                .header("content-type", "application/json")
                .body(body.to_string())
                .send()
        };

        // POST /tag（僅本機建立）
        let res = post_json(
            format!("{base}/tag"),
            json!({"name": "v0.1", "hash": c1, "message": "First note\nExtra"}),
        )
        .await
        .unwrap();
        assert_eq!(res.status(), StatusCode::OK);

        // GET /tags
        let local_bytes = client
            .get(format!("{base}/tags"))
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap();
        let local: serde_json::Value = serde_json::from_slice(&local_bytes).unwrap();
        assert_eq!(local["defaultRemote"], "origin");
        assert_eq!(local["tags"][0]["name"], "v0.1");
        assert_eq!(local["tags"][0]["hash"], c1);
        assert_eq!(local["tags"][0]["annotated"], true);
        assert_eq!(local["tags"][0]["subject"], "First note");

        // POST /tags/push
        let pushed = post_json(format!("{base}/tags/push"), json!({"name": "v0.1"}))
            .await
            .unwrap();
        assert_eq!(pushed.status(), StatusCode::OK);

        // GET /tags/remote?remote=origin
        let remote_bytes = client
            .get(format!("{base}/tags/remote?remote=origin"))
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap();
        let remote: serde_json::Value = serde_json::from_slice(&remote_bytes).unwrap();
        assert_eq!(remote["remote"], "origin");
        assert_eq!(remote["tags"][0]["name"], "v0.1");
        assert_eq!(remote["tags"][0]["hash"], c1);

        // POST /tags/delete（expectedHash 不符回 409）
        let mismatch = post_json(
            format!("{base}/tags/delete"),
            json!({
                "name": "v0.1",
                "scope": "remote",
                "remote": "origin",
                "expectedHash": "0000000000000000000000000000000000000000"
            }),
        )
        .await
        .unwrap();
        assert_eq!(mismatch.status(), StatusCode::CONFLICT);

        // POST /tags/delete（遠端與本機各刪一次）
        let del_remote = post_json(
            format!("{base}/tags/delete"),
            json!({
                "name": "v0.1",
                "scope": "remote",
                "remote": "origin",
                "expectedHash": c1
            }),
        )
        .await
        .unwrap();
        assert_eq!(del_remote.status(), StatusCode::OK);

        let del_local = post_json(
            format!("{base}/tags/delete"),
            json!({
                "name": "v0.1",
                "scope": "local",
                "expectedHash": c1
            }),
        )
        .await
        .unwrap();
        assert_eq!(del_local.status(), StatusCode::OK);

        server.abort();
    }
}
