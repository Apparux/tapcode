//! 核心池 A 端共享管理 HTTP 接口。
//!
//! 包括 A 的共享管理與 Git 通道，以及 B 的共享查詢。
//! 功能預設開啟；`TAP_CODE_POOL=0` 關閉時所有路由回傳 404（`code: "disabled"`），不觸碰磁碟或資料庫。

use super::shares::{self, AuthorizeShareInput, CreateShareInput, PatchShareInput, PreviewInput};
use super::{enabled, local_name, Limits, PoolError};
use crate::memory_guard::api::{direct_writable as writable, relayed};
use crate::storage::Credential;
use crate::AppState;
use axum::{
    extract::{ws::WebSocketUpgrade, Path, State},
    http::{HeaderMap, StatusCode},
    response::Response,
    routing::{delete, get, post},
    Extension, Json, Router,
};
use serde_json::{json, Value};
use std::sync::Arc;

pub fn routes() -> Router<Arc<AppState>> {
    Router::new()
        .route("/pool/shares", get(list_shares).post(create_share))
        .route("/pool/shares/authorize", post(authorize_share))
        .route("/pool/shares/preview", post(preview_share))
        .route(
            "/pool/shares/{id}",
            get(get_share).patch(patch_share).delete(delete_share),
        )
        .route(
            "/pool/shares/{id}/grants/{target}",
            delete(revoke_share_grant),
        )
        .route("/pool/shares/{id}/rebuild", post(rebuild_share))
        .route("/pool/shares/{id}/git/branches", get(source_branches))
        .route("/pool/shares/{id}/git/checkout", post(source_checkout))
        .route("/pool/shares/{id}/transactions", get(list_transactions))
        .route("/pool/shares/{id}/transactions/{tx}", get(transaction))
        .route(
            "/pool/shares/{id}/transactions/{tx}/resolve",
            post(resolve_transaction),
        )
        .route("/pool/shares/{id}/transactions/{tx}/diff", get(diff_item))
        .route(
            "/pool/shares/{id}/transactions/{tx}/abandon",
            post(abandon_transaction),
        )
        .route(
            "/pool/shares/{id}/transactions/{tx}/artifacts",
            delete(clear_artifacts),
        )
        .route("/pool/shares/{id}/status", get(push_status))
        .route("/pool/shares/{id}/check", get(probe_share))
        .route("/pool/peer", post(register_peer))
        .route("/pool/peers", get(list_peers))
        .route("/pool/peers/{backend_id}", delete(remove_peer))
        .route("/pool/available", get(available_for_peer))
        .route("/pool/servers/{id}/available", get(available_from_server))
        .route("/pool/git", get(git_upgrade))
        .route("/pool/reverse-channel", get(reverse_upgrade))
        .route("/pool/execute", post(execute_pool_session))
        .route(
            "/pool/remote/{server_id}/replicas/{replica_id}/fetch",
            post(remote_fetch_replica),
        )
        .route(
            "/pool/remote/{server_id}/replicas/{replica_id}/update",
            post(remote_update_replica),
        )
        .route(
            "/pool/remote/{server_id}/replicas/{replica_id}/switch",
            post(remote_switch_replica),
        )
        .route(
            "/pool/remote/{server_id}/replicas/{replica_id}/push",
            post(remote_push_replica),
        )
        .route(
            "/pool/remote/{server_id}/replicas/{replica_id}/push-preview",
            post(remote_push_preview),
        )
        .route("/pool/replicas", get(list_replicas).post(add_replica))
        .route("/pool/replicas/ensure", post(ensure_replica))
        .route("/pool/replicas/{id}", delete(remove_replica))
        .route(
            "/pool/replicas/{id}/clone",
            post(clone_replica).get(clone_progress).delete(cancel_clone),
        )
        .route(
            "/pool/execute/{key}",
            get(execute_progress).delete(cancel_execute),
        )
        .route("/pool/replicas/{id}/fetch", post(fetch_replica))
        .route("/pool/replicas/{id}/update", post(update_replica))
        .route("/pool/replicas/{id}/switch", post(switch_replica))
        .route(
            "/pool/replicas/{id}/push",
            post(push_replica).delete(cancel_push),
        )
        .route(
            "/pool/replicas/{id}/push-preview",
            post(push_preview_replica),
        )
        .route("/pool/replicas/{id}/pushes", get(replica_pushes))
}

fn ensure_pool_ready(state: &AppState) -> Result<(), PoolError> {
    if !enabled() {
        return Err(PoolError::disabled(&local_name(state)));
    }
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    if state
        .pool_recovery_failed
        .load(std::sync::atomic::Ordering::Acquire)
    {
        return Err(PoolError::conflict("blocked", "共享文件夹恢复未完成"));
    }
    Ok(())
}

fn ensure_b_ready(state: &AppState) -> Result<(), PoolError> {
    if !enabled() {
        return Err(PoolError::disabled(&local_name(state)));
    }
    if !super::b_available() {
        return Err(PoolError::unsupported_platform());
    }
    if state
        .pool_recovery_failed
        .load(std::sync::atomic::Ordering::Acquire)
    {
        return Err(PoolError::conflict("blocked", "共享文件夹恢复未完成"));
    }
    Ok(())
}

fn require_writable(
    state: &AppState,
    credential: &Credential,
    headers: &HeaderMap,
) -> Result<(), PoolError> {
    let is_relayed = relayed(headers);
    if !state.store.credential_exists(&credential.id) {
        return Err(PoolError::unauthorized());
    }
    if !writable(state, credential, is_relayed) {
        return Err(PoolError::relayed());
    }
    Ok(())
}

#[cfg(any(unix, windows))]
fn require_replica_writable(
    state: &AppState,
    credential: &Credential,
    headers: &HeaderMap,
    replica_id: &str,
) -> Result<(), PoolError> {
    if require_writable(state, credential, headers).is_ok() {
        return Ok(());
    }
    if super::peers::direct_device(state, credential, headers).is_ok() {
        if let Ok(row) = super::replicas::get(&state.store, replica_id) {
            if let Some(ref owner) = row.source_backend {
                if super::reverse::verify_owner_device(&state.store, owner, &credential.id).is_ok()
                {
                    return Ok(());
                }
            }
        }
    }
    require_writable(state, credential, headers)
}

async fn run_blocking<T, F>(task: F) -> Result<T, PoolError>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, PoolError> + Send + 'static,
{
    tokio::task::spawn_blocking(task)
        .await
        .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))?
}

async fn list_shares(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    let is_relayed = relayed(&headers);
    let can_write = writable(&state, &credential, is_relayed);
    let shares = run_blocking(move || shares::list(&state)).await?;
    Ok(Json(json!({
        "shares": shares,
        "writable": can_write,
    })))
}

async fn preview_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Json(input): Json<PreviewInput>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let limits = Limits::from_env();
    let result = run_blocking(move || shares::preview(input, limits)).await?;
    Ok(Json(json!(result)))
}

async fn create_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Json(input): Json<CreateShareInput>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    crate::servers::refresh_pool_capabilities(&state).await;
    let limits = Limits::from_env();
    let created = {
        let state = Arc::clone(&state);
        run_blocking(move || shares::create(&state, input, limits)).await?
    };
    // 第一個共享建好時才啟動本機端點與背景工作（見 pool::Runtime）。
    super::activate(&state);
    Ok(Json(json!(created)))
}

async fn authorize_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    input: Result<Json<AuthorizeShareInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "项目授权请求格式有误"))?;
    crate::servers::refresh_pool_capabilities(&state).await;
    let limits = Limits::from_env();
    let authorized = {
        let state = Arc::clone(&state);
        run_blocking(move || shares::authorize(&state, input, limits)).await?
    };
    super::activate(&state);
    Ok(Json(json!(authorized)))
}

async fn revoke_share_grant(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, target)): Path<(String, String)>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let updated = run_blocking(move || shares::revoke_grant(&state, &id, &target)).await?;
    Ok(Json(json!(updated)))
}

async fn get_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    let is_relayed = relayed(&headers);
    let can_write = writable(&state, &credential, is_relayed);
    let detail = run_blocking(move || shares::get(&state, &id, can_write)).await?;
    Ok(Json(json!(detail)))
}

async fn patch_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    Json(input): Json<PatchShareInput>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    if input.peers.is_some() {
        crate::servers::refresh_pool_capabilities(&state).await;
    }
    let limits = Limits::from_env();
    let updated = run_blocking(move || shares::update(&state, &id, input, limits)).await?;
    Ok(Json(json!(updated)))
}

async fn delete_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let id_ret = id.clone();
    run_blocking(move || shares::delete(&state, &id)).await?;
    Ok(Json(json!({ "ok": true, "id": id_ret })))
}

async fn rebuild_share(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let limits = Limits::from_env();
    let rebuilt = run_blocking(move || shares::rebuild(&state, &id, limits)).await?;
    Ok(Json(json!(rebuilt)))
}

/// 來源資料夾的分支只給 A 自己的頁面看與切換：中轉、另一台執行內核的憑據一律拒絕。
#[cfg(any(unix, windows))]
fn require_source_writable(
    state: &AppState,
    credential: &Credential,
    headers: &HeaderMap,
) -> Result<(), PoolError> {
    ensure_pool_ready(state)?;
    require_writable(state, credential, headers)?;
    if super::peers::is_peer(state, credential)? {
        return Err(PoolError::relayed());
    }
    Ok(())
}

#[cfg(any(unix, windows))]
async fn source_branches(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    require_source_writable(&state, &credential, &headers)?;
    Ok(Json(
        run_blocking(move || super::source_git::branches(&state, &id)).await?,
    ))
}

#[cfg(not(any(unix, windows)))]
async fn source_branches() -> PoolError {
    PoolError::unsupported_platform()
}

#[cfg(any(unix, windows))]
async fn source_checkout(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    input: Result<Json<super::source_git::Checkout>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    require_source_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "切换分支的请求格式有误"))?;
    let limits = Limits::from_env();
    Ok(Json(
        run_blocking(move || super::source_git::checkout(&state, &id, &input, limits)).await?,
    ))
}

#[cfg(not(any(unix, windows)))]
async fn source_checkout() -> PoolError {
    PoolError::unsupported_platform()
}

async fn register_peer(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    input: Result<Json<super::peers::Registration>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, PoolError> {
    ensure_pool_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "执行内核登记信息有误"))?;
    super::peers::register(&state, &credential, input)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_peers(State(state): State<Arc<AppState>>) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    crate::servers::refresh_pool_capabilities(&state).await;
    Ok(Json(json!({"peers": super::peers::list(&state)?})))
}

async fn remove_peer(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    super::peers::remove(&state, &id)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn available_for_peer(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let shares = run_blocking(move || super::peers::available(&state, &credential)).await?;
    Ok(Json(json!({"shares": shares})))
}

async fn available_from_server(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    let shares = super::proxy::available(&state, &id).await?;
    // 那台已把資料夾共享給這台：先開好本機端點，會話裡手動 `git clone tap-pool://…` 也能用。
    // 沒有共享給這台時不啟動（新建會話頁每次都會問一次，不能因此啟動）。
    if !shares.is_empty() {
        super::activate(&state);
    }
    Ok(Json(json!({"shares": shares})))
}

async fn git_upgrade(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ws: Result<WebSocketUpgrade, axum::extract::ws::rejection::WebSocketUpgradeRejection>,
) -> Result<Response, PoolError> {
    ensure_pool_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let backend = super::peers::backend(&state, &credential).map_err(|mut error| {
        if error.code == "not_shared" {
            error.status = StatusCode::FORBIDDEN;
        }
        error
    })?;
    let ws = ws.map_err(|_| PoolError::bad("protocol_error", "需要 WebSocket 连接"))?;
    super::git::upgrade(state, credential, backend, ws)
}

async fn reverse_upgrade(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    ws: Result<WebSocketUpgrade, axum::extract::ws::rejection::WebSocketUpgradeRejection>,
) -> Result<Response, PoolError> {
    ensure_b_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let ws = ws.map_err(|_| PoolError::bad("protocol_error", "需要 WebSocket 连接"))?;
    super::reverse::upgrade(state, credential, ws)
}

async fn execute_pool_session(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    input: Result<Json<super::execute::ExecuteInput>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "远程执行请求格式有误"))?;
    let (status, body) = if input.background {
        let key = super::execute::job_key(&input.idempotency_key);
        let jobs = &state.pool_flows.jobs;
        jobs.run(&key, super::execute::execute(Arc::clone(&state), input));
        jobs.wait(&key, Some(&key), super::jobs::FIRST_WAIT)
            .await
            .ok_or_else(|| PoolError::internal("后台任务中断"))??
    } else {
        super::execute::execute(state, input).await?
    };
    Ok((status, Json(body)))
}

/// 遠端執行還在同步副本時的進度；做完時跟 `POST /pool/execute` 同樣的結果。
async fn execute_progress(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(key): Path<String>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let key = super::execute::job_key(&key);
    let (status, body) = state
        .pool_flows
        .jobs
        .wait(&key, Some(&key), super::jobs::FIRST_WAIT)
        .await
        .ok_or_else(not_running)??;
    Ok((status, Json(body)))
}

async fn cancel_execute(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(key): Path<String>,
) -> Result<StatusCode, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    state
        .pool_flows
        .jobs
        .transferring(&super::execute::job_key(&key))
        .ok_or_else(not_running)?
        .cancel();
    Ok(StatusCode::NO_CONTENT)
}

async fn remote_fetch_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((server_id, replica_id)): Path<(String, String)>,
    body: Result<Option<Json<Value>>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let payload = body
        .map_err(|_| PoolError::bad("invalid_request", "取回副本请求格式有误"))?
        .map(|Json(v)| v);
    let (status, value) =
        super::execute::remote_replica_action(state, &server_id, &replica_id, "fetch", payload)
            .await?;
    Ok((status, Json(value)))
}

async fn remote_update_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((server_id, replica_id)): Path<(String, String)>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let (status, value) =
        super::execute::remote_replica_action(state, &server_id, &replica_id, "update", None)
            .await?;
    Ok((status, Json(value)))
}

async fn remote_switch_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((server_id, replica_id)): Path<(String, String)>,
    body: Result<Option<Json<Value>>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let payload = body
        .map_err(|_| PoolError::bad("invalid_request", "切换分支请求格式有误"))?
        .map(|Json(v)| v);
    let (status, value) =
        super::execute::remote_replica_action(state, &server_id, &replica_id, "switch", payload)
            .await?;
    Ok((status, Json(value)))
}

async fn remote_push_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((server_id, replica_id)): Path<(String, String)>,
    body: Result<Option<Json<Value>>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let payload = body
        .map_err(|_| PoolError::bad("invalid_request", "推送副本请求格式有误"))?
        .map(|Json(v)| v);
    let (status, value) =
        super::execute::remote_replica_action(state, &server_id, &replica_id, "push", payload)
            .await?;
    Ok((status, Json(value)))
}

/// 經 A 轉給執行內核的「推送前列出改動」：與推送一樣要可寫入的憑據。
async fn remote_push_preview(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((server_id, replica_id)): Path<(String, String)>,
    body: Result<Option<Json<Value>>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let payload = body
        .map_err(|_| PoolError::bad("invalid_request", "推送副本请求格式有误"))?
        .map(|Json(v)| v);
    let (status, value) = super::execute::remote_replica_action(
        state,
        &server_id,
        &replica_id,
        "push-preview",
        payload,
    )
    .await?;
    Ok((status, Json(value)))
}

#[cfg(any(unix, windows))]
use axum::extract::Query;

#[cfg(any(unix, windows))]
async fn list_transactions(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    query: Result<Query<super::transactions::Page>, axum::extract::rejection::QueryRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    let Query(query) =
        query.map_err(|_| PoolError::bad("invalid_request", "写回记录查询参数有误"))?;
    Ok(Json(
        run_blocking(move || super::transactions::list(&state, &id, query)).await?,
    ))
}

#[cfg(any(unix, windows))]
async fn transaction(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, tx)): Path<(String, String)>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    let writable = writable(&state, &credential, relayed(&headers));
    Ok(Json(
        run_blocking(move || super::transactions::detail(&state, &id, &tx, writable)).await?,
    ))
}

#[cfg(any(unix, windows))]
async fn resolve_transaction(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, tx)): Path<(String, String)>,
    input: Result<Json<super::resolve::Input>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "冲突处理请求格式有误"))?;
    Ok(Json(
        run_blocking(move || super::resolve::resolve(&state, &id, &tx, input)).await?,
    ))
}

/// 一個衝突檔案的內容對照；含來源目前的檔案內容，只給 A 自己的頁面。
#[cfg(any(unix, windows))]
async fn diff_item(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, tx)): Path<(String, String)>,
    query: Result<Query<super::compare::Query>, axum::extract::rejection::QueryRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    if !super::frame::valid_id(&id) || !super::frame::valid_id(&tx) {
        return Err(super::resolve::not_found());
    }
    let Query(query) =
        query.map_err(|_| PoolError::bad("invalid_request", "请指定要对照的文件"))?;
    let diff = run_blocking(move || super::compare::diff(&state, &id, &tx, &query)).await?;
    Ok(Json(json!(diff)))
}

#[cfg(any(unix, windows))]
async fn abandon_transaction(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, tx)): Path<(String, String)>,
    input: Result<Json<super::abandon::Input>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "放弃写回的请求格式有误"))?;
    Ok(Json(
        run_blocking(move || super::abandon::abandon(&state, &id, &tx, input)).await?,
    ))
}

#[cfg(any(unix, windows))]
async fn clear_artifacts(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path((id, tx)): Path<(String, String)>,
) -> Result<StatusCode, PoolError> {
    ensure_pool_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    run_blocking(move || super::retention::clear(&state, &id, &tx)).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(any(unix, windows))]
async fn push_status(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    query: Result<Query<super::transactions::Status>, axum::extract::rejection::QueryRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_pool_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let backend = super::peers::backend(&state, &credential)?;
    super::peers::authorize_folder(&state, &credential, &backend, &id)?;
    // 即使共享暂时封锁也必须能查到这次推送是否已被收下。
    let Query(query) =
        query.map_err(|_| PoolError::bad("invalid_request", "推送结果查询参数有误"))?;
    Ok(Json(
        run_blocking(move || super::transactions::status(&state, &id, query)).await?,
    ))
}

/// 給已登記的 B 背景檢查來源有沒有尚未快照的改動；授權與 `status` 相同。
#[cfg(any(unix, windows))]
async fn probe_share(
    query: Result<Query<shares::CheckQuery>, axum::extract::rejection::QueryRejection>,
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    let client_branches = query.is_ok_and(|Query(q)| q.branches);
    ensure_pool_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let backend = super::peers::backend(&state, &credential)?;
    super::peers::authorize_folder(&state, &credential, &backend, &id)?;
    let limits = Limits::from_env();
    let probe = run_blocking(move || {
        shares::probe(
            &state,
            &id,
            client_branches,
            || super::peers::peer_name(&state, None, &backend),
            limits,
        )
    })
    .await?;
    Ok(Json(json!(probe)))
}

#[cfg(not(any(unix, windows)))]
async fn unsupported_transaction() -> PoolError {
    PoolError::unsupported_platform()
}
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as list_transactions;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as transaction;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as resolve_transaction;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as abandon_transaction;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as diff_item;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as clear_artifacts;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as push_status;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as probe_share;

/// 清單的一筆。`local` 讀不到時是 null（不省略），`sourceChanged` 與 `branchFromSource` 一律是布林值。
#[cfg(any(unix, windows))]
async fn replica_value(
    state: &AppState,
    row: super::replicas::Replica,
) -> Result<Value, PoolError> {
    let latest = super::pushes::latest(&state.store, &row.id)?;
    let id = row.id.clone();
    let (local, branch_from_source) =
        super::replicas::local_and_from_source(&state.store, &row).await;
    let mut value = serde_json::to_value(row).map_err(PoolError::internal)?;
    value["latestPush"] = json!(latest);
    value["local"] = json!(local);
    value["branchFromSource"] = json!(branch_from_source);
    value["queuedPush"] = json!(super::queued::get(&state.store, &id)?);
    Ok(value)
}

/// 只要某幾個副本（會話頁只查自己的副本）：給了 `id` 或 `path` 其中一個，就只回傳 `id` 相同、或 `path` 位於其目錄裡的副本，
/// 其他副本不讀本地狀態。兩者都沒給時回傳全部。
#[cfg(any(unix, windows))]
#[derive(serde::Deserialize)]
struct ReplicaFilter {
    id: Option<String>,
    path: Option<String>,
}

#[cfg(any(unix, windows))]
impl ReplicaFilter {
    fn keeps(&self, row: &super::replicas::Replica) -> bool {
        if self.id.is_none() && self.path.is_none() {
            return true;
        }
        self.id.as_deref() == Some(row.id.as_str())
            || self
                .path
                .as_deref()
                .is_some_and(|path| may_contain(&row.path, path))
    }
}

/// `path` 是否可能在副本目錄 `base` 裡。只粗篩：逐段比對、不分大小寫、兩種分隔符都認，略過重複的分隔符與 `.`；
/// 精確的比對（取最長、排除磁碟根目錄）由前端的 `matchReplicaForPath` 做。路徑帶 `..` 時一律保留。
#[cfg(any(unix, windows))]
fn may_contain(base: &str, path: &str) -> bool {
    fn parts(path: &str) -> Vec<String> {
        crate::winpath::comparison_key(path.trim())
            .split('/')
            .filter(|part| !part.is_empty() && *part != ".")
            .map(str::to_owned)
            .collect()
    }
    let (base, path) = (parts(base), parts(path));
    !base.is_empty()
        && !path.is_empty()
        && (path.iter().any(|part| part == "..") || path.starts_with(&base))
}

#[cfg(any(unix, windows))]
async fn list_replicas(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Query(filter): Query<ReplicaFilter>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    let can_write = writable(&state, &credential, relayed(&headers));
    let replicas = futures_util::future::join_all(
        super::replicas::list(&state.store)?
            .into_iter()
            .filter(|row| filter.keeps(row))
            .map(|row| replica_value(&state, row)),
    )
    .await
    .into_iter()
    .collect::<Result<Vec<_>, _>>()?;
    let mut sources=super::replicas::sources(&state.store)?.into_values().map(|s|json!({"id":s.id,"name":s.name,"backendId":s.backend_id,"connected":!s.disconnected,"paired":s.device.is_some()})).collect::<Vec<_>>();
    for (owner_id, name, connected) in super::reverse::list_owners(&state) {
        if !sources
            .iter()
            .any(|s| s["id"].as_str() == Some(owner_id.as_str()))
        {
            sources.push(json!({
                "id": owner_id,
                "name": name,
                // 反向通道的來源以執行內核識別登記；同一台另有伺服器項目時，用戶端照它合併成一組。
                "backendId": owner_id,
                "connected": connected,
                "paired": true,
            }));
        }
    }
    sources.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    Ok(Json(
        json!({"replicas":replicas,"servers":sources,"writable":can_write}),
    ))
}

#[cfg(any(unix, windows))]
async fn add_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    input: Result<Json<super::replicas::Add>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_b_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "添加副本请求格式有误"))?;
    let row = super::replicas::add(&state, input).await?;
    super::activate(&state);
    Ok((StatusCode::CREATED, Json(replica_value(&state, row).await?)))
}

#[cfg(any(unix, windows))]
async fn ensure_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    input: Result<Json<super::replicas::EnsureReplica>, axum::extract::rejection::JsonRejection>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_b_ready(&state)?;
    super::peers::direct_device(&state, &credential, &headers)?;
    let Json(input) =
        input.map_err(|_| PoolError::bad("invalid_request", "同步副本请求格式有误"))?;
    if !input.background {
        return Ok((
            StatusCode::OK,
            Json(ensure_outcome(&state, &credential, input).await?),
        ));
    }
    // 發問的內核帶同樣的內容再問：鍵裡有全部參數，換了選擇就是另一個工作。
    let key = format!(
        "ensure:{}:{}",
        credential.id,
        serde_json::to_string(&input).map_err(PoolError::internal)?
    );
    let transfer = super::replicas::ensure_transfer(&state.store, &input);
    let (job_state, job_credential) = (Arc::clone(&state), credential.clone());
    let jobs = &state.pool_flows.jobs;
    if !jobs.waiting(&key) {
        jobs.run(&key, async move {
            ensure_outcome(&job_state, &job_credential, input)
                .await
                .map(|body| (StatusCode::OK, body))
        });
    }
    let outcome = jobs
        .wait(&key, transfer.as_deref(), super::jobs::FIRST_WAIT)
        .await
        .ok_or_else(|| PoolError::internal("后台任务中断"))?;
    if !matches!(outcome, Ok((StatusCode::ACCEPTED, _))) {
        jobs.forget(&key);
    }
    let (status, mut body) = outcome?;
    if status == StatusCode::ACCEPTED {
        body["replicaId"] = json!(transfer);
    }
    Ok((status, Json(body)))
}

#[cfg(any(unix, windows))]
async fn ensure_outcome(
    state: &Arc<AppState>,
    credential: &Credential,
    input: super::replicas::EnsureReplica,
) -> Result<Value, PoolError> {
    let outcome = super::replicas::ensure(state, credential, input).await?;
    let mut body = json!({
        "replica": replica_value(state, outcome.replica).await?,
        "projectId": outcome.project_id,
        "branches": outcome.branches,
    });
    if let Some(presync) = outcome.presync {
        body["presync"] = json!(presync);
    }
    if let Some(sw) = outcome.switched {
        body["switch"] = sw.to_value();
    }
    if let Some(ref archived) = outcome.archived {
        archived.merge_into(&mut body);
    }
    Ok(body)
}

#[cfg(any(unix, windows))]
async fn remove_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, PoolError> {
    ensure_b_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    super::replicas::remove(&state, &id).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(any(unix, windows))]
async fn clone_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: axum::body::Bytes,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_b_ready(&state)?;
    require_writable(&state, &credential, &headers)?;
    let request = if body.iter().all(u8::is_ascii_whitespace) {
        super::replicas::CloneRequest::default()
    } else {
        serde_json::from_slice::<super::replicas::CloneRequest>(&body)
            .map_err(|_| PoolError::bad("invalid_request", "取得副本请求格式有误"))?
    };
    let background = request.background;
    let (job_state, job_id) = (Arc::clone(&state), id.clone());
    let work = async move {
        let confirm = request.archive_confirm.as_ref();
        let outcome = super::replicas::clone_replica(&job_state, &job_id, confirm).await?;
        let mut value = replica_value(&job_state, outcome.replica).await?;
        if let Some(ref archived) = outcome.archived {
            archived.merge_into(&mut value);
        }
        Ok((StatusCode::OK, value))
    };
    let (status, body) = if background {
        let key = format!("clone:{id}");
        state.pool_flows.jobs.run(&key, work);
        state
            .pool_flows
            .jobs
            .wait(&key, Some(&id), super::jobs::FIRST_WAIT)
            .await
            .ok_or_else(|| PoolError::internal("后台任务中断"))??
    } else {
        work.await?
    };
    Ok((status, Json(body)))
}

/// 沒有正在做、也沒有剛做完的工作（例如執行內核重啟過）。
fn not_running() -> PoolError {
    PoolError::new(
        StatusCode::NOT_FOUND,
        "not_running",
        "没有正在进行的操作，请刷新后重试",
    )
}

/// 取得副本的進度：還在做時 202，做完時跟 `POST …/clone` 同樣的結果（開會話、遠端執行帶起的取得只有進度）。
#[cfg(any(unix, windows))]
async fn clone_progress(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<(StatusCode, Json<Value>), PoolError> {
    ensure_b_ready(&state)?;
    let jobs = &state.pool_flows.jobs;
    let (status, body) = match jobs.transferring(&id) {
        Some(transfer) => super::jobs::pending(Some(transfer.progress())),
        None => jobs
            .wait(&format!("clone:{id}"), Some(&id), std::time::Duration::ZERO)
            .await
            .ok_or_else(not_running)??,
    };
    Ok((status, Json(body)))
}

#[cfg(any(unix, windows))]
async fn cancel_clone(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    state
        .pool_flows
        .jobs
        .transferring(&id)
        .ok_or_else(not_running)?
        .cancel();
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(any(unix, windows))]
#[derive(Default, serde::Deserialize)]
struct FetchReplica {
    #[serde(default)]
    confirm: bool,
}

#[cfg(any(unix, windows))]
async fn fetch_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: Option<Json<FetchReplica>>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    let confirm = body.is_some_and(|Json(body)| body.confirm);
    if confirm {
        require_replica_writable(&state, &credential, &headers, &id)?;
    }
    let row = super::replicas::fetch(&state, &id, confirm).await?;
    Ok(Json(replica_value(&state, row).await?))
}

/// 一鍵更新：fetch 之後快進。
#[cfg(any(unix, windows))]
async fn update_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    let (row, result, files) = super::replicas::update(&state, &id).await?;
    Ok(Json(json!({
        "replica": replica_value(&state, row).await?,
        "result": result,
        "files": files,
    })))
}

/// 切換到來源目前的分支：檢查來源分支、抓取、確認本地無未提交改動與忙碌會話後以 `--no-overwrite-ignore` 切換。
#[cfg(any(unix, windows))]
async fn switch_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: Result<Json<super::replicas::SwitchRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    let Json(body) = body.map_err(|_| PoolError::bad("invalid_request", "切换分支请求格式有误"))?;
    let (row, outcome) = super::replicas::switch(&state, &id, body).await?;
    let mut out = outcome.to_value();
    out["replica"] = replica_value(&state, row).await?;
    Ok(Json(out))
}

#[cfg(any(unix, windows))]
#[derive(Default, serde::Deserialize)]
struct PushReplica {
    #[serde(default)]
    message: Option<String>,
    /// 推送前列出改動時拿到的指紋（`push-preview` 的 `fingerprint`）；舊用戶端不帶，照舊直接推送。
    #[serde(default)]
    expect: Option<String>,
    /// 連不上來源時記下這次推送，來源恢復連線後自動送出；舊用戶端不帶，照舊回錯誤。
    #[serde(default)]
    queue: bool,
}

#[cfg(any(unix, windows))]
#[derive(Default, serde::Deserialize)]
struct PushPreviewQuery {
    /// 發問的會話：不算進同一副本裡其他執行中的會話。
    #[serde(default)]
    session: Option<String>,
    /// 只查看這個檔案的差異；經主導端代理時原樣轉給執行端，不必另開接口。
    #[serde(default)]
    path: Option<String>,
}

/// 推送前列出要提交的檔案、已有的本地提交與同一副本裡其他執行中的會話，不改任何東西。
#[cfg(any(unix, windows))]
async fn push_preview_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: Result<Option<Json<PushPreviewQuery>>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    let body = body
        .map_err(|_| PoolError::bad("invalid_request", "推送请求格式有误"))?
        .map(|Json(body)| body)
        .unwrap_or_default();
    if let Some(path) = body.path.as_deref() {
        let diff = super::replicas::push_diff(&state, &id, path).await?;
        return Ok(Json(json!(diff)));
    }
    let preview = super::replicas::push_preview(&state, &id, body.session.as_deref()).await?;
    Ok(Json(json!(preview)))
}

/// 一鍵推送：有未提交的改動時先提交，再推送並等寫回的結果。
#[cfg(any(unix, windows))]
async fn push_replica(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: Result<Option<Json<PushReplica>>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    let body = body
        .map_err(|_| PoolError::bad("invalid_request", "推送请求格式有误"))?
        .map(|Json(body)| body)
        .unwrap_or_default();
    let (row, committed, pushed) = super::replicas::push(
        &state,
        &id,
        body.message.as_deref(),
        body.expect.as_deref(),
        body.queue,
    )
    .await?;
    let (push, queued) = match pushed {
        super::replicas::Pushed::Sent(push) => (Some(push), None),
        super::replicas::Pushed::Queued(queued) => (None, Some(queued)),
    };
    Ok(Json(json!({
        "replica": replica_value(&state, row).await?,
        "committed": committed,
        "push": push,
        "queued": queued,
    })))
}

/// 取消等待來源恢復連線的推送，或關掉沒推成的原因；提交留在副本裡。
#[cfg(any(unix, windows))]
async fn cancel_push(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, PoolError> {
    ensure_b_ready(&state)?;
    require_replica_writable(&state, &credential, &headers, &id)?;
    super::replicas::cancel_queued(&state, &id)?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(any(unix, windows))]
#[derive(serde::Deserialize)]
struct Recheck {
    recheck: Option<u8>,
}

#[cfg(any(unix, windows))]
async fn replica_pushes(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(query): Query<Recheck>,
) -> Result<Json<Value>, PoolError> {
    ensure_b_ready(&state)?;
    let row = super::replicas::get(&state.store, &id)?;
    if query.recheck == Some(1) {
        super::pushes::recheck(&state, &row).await?;
    }
    Ok(Json(
        json!({"pushes":super::pushes::list(&state.store,&id)?}),
    ))
}

#[cfg(not(any(unix, windows)))]
use unsupported_transaction as list_replicas;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as add_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as ensure_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as remove_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as clone_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as clone_progress;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as cancel_clone;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as fetch_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as update_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as switch_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as push_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as cancel_push;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as push_preview_replica;
#[cfg(not(any(unix, windows)))]
use unsupported_transaction as replica_pushes;

#[cfg(all(test, any(unix, windows)))]
mod tests {
    use super::may_contain;

    #[test]
    fn may_contain_compares_by_components() {
        let base = "/data/pool/replicas/r-1";
        for inside in [
            base,
            "/data/pool/replicas/r-1/",
            "/data//pool/replicas/r-1/./src",
            "/data/pool/replicas/r-1/src/../../r-2",
        ] {
            assert!(may_contain(base, inside), "{inside}");
        }
        for outside in ["/data/pool/replicas/r-10", "/data/pool", "", "  "] {
            assert!(!may_contain(base, outside), "{outside}");
        }
        // 根目錄不算任何會話的副本。
        assert!(!may_contain("/", "/data"));
        // Windows：不分大小寫、兩種分隔符都認，網路路徑也一樣。
        assert!(may_contain(
            r"C:\Users\me\Replica",
            "c:/users/ME/replica/src"
        ));
        assert!(!may_contain(
            r"C:\Users\me\Replica",
            r"C:\Users\me\Replica2"
        ));
        assert!(may_contain(r"\\nas\share\r", r"\\NAS\share\r\x"));
    }
}
