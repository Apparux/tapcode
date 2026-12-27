//! 本地項目遠端執行編排與遠端副本同步轉發（`POST /api/v1/pool/execute`、`POST /api/v1/pool/remote/{server}/replicas/{replica}/{action}`）。
//!
//! 由擁有端 `A` 單點負責：校驗本地項目授權、確保 `A -> B` 出站反向通道就緒並送達最新授權目錄、
//! 以 Core-to-Core 請求在執行端 `B` 冪等建立／首次同步副本（`/pool/replicas/ensure`），再以同一個
//! `idempotencyKey` 在 `B` 啟動會話並寫入來源項目關聯欄位，全程持久化於 `pool_executions`，杜絕重試重複開會話。

use super::{frame, jobs::Transfer, local_name, peers, proxy, reverse, shares, PoolError};
use crate::{
    servers::{self, Server},
    storage::now,
    AppState,
};
use axum::http::StatusCode;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    sync::{Arc, LazyLock},
    time::Duration,
};

const ENSURE_TIMEOUT: Duration = Duration::from_secs(130);
const LAUNCH_TIMEOUT: Duration = Duration::from_secs(30);
const REVERSE_READY_TIMEOUT: Duration = Duration::from_secs(15);

static EXEC_HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .user_agent(format!("Tap-Code/{}", crate::VERSION))
        .build()
        .expect("pool execute HTTP client")
});

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UnpushedBranch {
    pub branch: String,
    pub commits: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveConfirm {
    pub epoch: u64,
    #[serde(default)]
    pub sessions: u64,
    #[serde(default)]
    pub dirty: u64,
    #[serde(default)]
    pub unpushed: Vec<UnpushedBranch>,
}

impl ArchiveConfirm {
    pub(crate) fn validate(&self) -> Result<(), PoolError> {
        if self.epoch == 0 {
            return Err(PoolError::bad("invalid_request", "封存确认的世代无效"));
        }
        if self.unpushed.len() > 4096
            || self
                .unpushed
                .iter()
                .any(|u| u.branch.trim().is_empty() || u.branch.chars().any(char::is_control))
        {
            return Err(PoolError::bad("invalid_request", "封存确认格式有误"));
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchChoice {
    pub mode: String,
    pub branch: String,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExecuteInput {
    pub idempotency_key: String,
    pub project_id: String,
    pub server_id: String,
    pub agent: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default, alias = "firstMessage")]
    pub initial_prompt: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub profile: Option<String>,
    #[serde(default)]
    pub context_window: Option<u64>,
    #[serde(default)]
    pub branch_choice: Option<BranchChoice>,
    #[serde(default)]
    pub archive_confirm: Option<ArchiveConfirm>,
    /// 還沒做完就先回 202，之後查 `GET /pool/execute/{冪等鍵}`。
    #[serde(default)]
    pub background: bool,
}

/// 這次遠端執行的工作與進度的鍵（見 jobs.rs）。
pub(super) fn job_key(idempotency_key: &str) -> String {
    format!("execute:{idempotency_key}")
}

pub(super) fn plausible_branch_name(name: &str) -> bool {
    crate::git::cmd::plausible_ref(name)
        && !name.starts_with('/')
        && !name.ends_with('/')
        && !name.contains("//")
        && !name.contains("..")
}

impl BranchChoice {
    pub(super) fn validate(&self) -> Result<(), PoolError> {
        if !matches!(self.mode.as_str(), "keep" | "follow") {
            return Err(PoolError::bad("invalid_request", "分支选择方式无效"));
        }
        if self.branch.trim().is_empty() {
            return Err(PoolError::bad("invalid_request", "请输入分支名称"));
        }
        if !plausible_branch_name(&self.branch) {
            return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
        }
        Ok(())
    }
}

#[derive(Debug, PartialEq, Eq)]
enum LocalShareObservation {
    Active(String),
    Paused(frame::SyncState),
}

fn local_source_paused_error(name: &str, sync_state: frame::SyncState) -> PoolError {
    let message = match sync_state {
        frame::SyncState::PausedDetached | frame::SyncState::PausedRebase => {
            format!("「{name}」当前不在任何分支上，已暂停同步")
        }
        frame::SyncState::PausedNoGit => {
            format!("「{name}」未找到原 Git 仓库，已暂停同步")
        }
        _ => format!("「{name}」已暂停同步"),
    };
    PoolError::conflict("paused", message)
}

#[cfg(any(unix, windows))]
async fn observe_local_share_source(
    state: &Arc<AppState>,
    share: &shares::ShareRecord,
) -> Result<LocalShareObservation, PoolError> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    loop {
        let store = Arc::clone(&state.store);
        let share_id = share.id.clone();
        let share_path = share.path.clone();
        let share_format = share.format;
        let last_versioned = share.source.versioned;
        let res =
            tokio::task::spawn_blocking(move || -> Result<LocalShareObservation, PoolError> {
                let data = shares::data_dir(&store)?;
                let paths = super::shadow::SharePaths::for_share(&data, &share_id);
                let obs =
                    super::branch::observe(std::path::Path::new(&share_path), &paths.git_home)?;
                match super::history::ObservedSource::from_observation(&obs, Some(&paths))?
                    .since(last_versioned)
                {
                    super::history::ObservedSource::Active { branch, .. } => {
                        if share_format == 0 {
                            Ok(LocalShareObservation::Active("main".to_string()))
                        } else {
                            Ok(LocalShareObservation::Active(branch))
                        }
                    }
                    super::history::ObservedSource::Paused(sync_state) => {
                        Ok(LocalShareObservation::Paused(sync_state))
                    }
                }
            })
            .await
            .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))?;
        match res {
            Err(err) if err.code == "busy" && tokio::time::Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            other => return other,
        }
    }
}

#[cfg(not(any(unix, windows)))]
async fn observe_local_share_source(
    _state: &Arc<AppState>,
    share: &shares::ShareRecord,
) -> Result<LocalShareObservation, PoolError> {
    if share.format == 0 {
        Ok(LocalShareObservation::Active("main".to_string()))
    } else {
        Err(PoolError::unsupported_platform())
    }
}

fn validate_idempotency_key(raw: &str) -> Result<&str, PoolError> {
    if raw.is_empty() || raw.len() > 128 || raw.chars().any(char::is_control) {
        return Err(PoolError::bad("invalid_request", "幂等键格式有误"));
    }
    Ok(raw)
}

fn execute_fingerprint(input: &ExecuteInput) -> Result<String, PoolError> {
    // 沒帶新欄位時維持與既有指紋逐位元組完全相同；只有帶了 branchChoice 或 archiveConfirm 時才納入。
    let bytes = match (&input.branch_choice, &input.archive_confirm) {
        (None, None) => serde_json::to_vec(&(
            &input.project_id,
            &input.server_id,
            &input.agent,
            &input.args,
            &input.initial_prompt,
            &input.title,
            &input.profile,
            &input.context_window,
        )),
        (Some(choice), None) => serde_json::to_vec(&(
            &input.project_id,
            &input.server_id,
            &input.agent,
            &input.args,
            &input.initial_prompt,
            &input.title,
            &input.profile,
            &input.context_window,
            &choice.mode,
            &choice.branch,
        )),
        (choice, Some(confirm)) => {
            let choice_pair = choice.as_ref().map(|c| (&c.mode, &c.branch));
            let unpushed_pairs: Vec<(&str, u64)> = confirm
                .unpushed
                .iter()
                .map(|u| (u.branch.as_str(), u.commits))
                .collect();
            serde_json::to_vec(&(
                &input.project_id,
                &input.server_id,
                &input.agent,
                &input.args,
                &input.initial_prompt,
                &input.title,
                &input.profile,
                &input.context_window,
                &choice_pair,
                confirm.epoch,
                confirm.sessions,
                confirm.dirty,
                &unpushed_pairs,
            ))
        }
    }
    .map_err(PoolError::internal)?;
    let digest = Sha256::digest(&bytes);
    Ok(digest.iter().map(|b| format!("{b:02x}")).collect())
}

fn endpoint(server: &Server, route: &str) -> Result<reqwest::Url, PoolError> {
    let url = reqwest::Url::parse(&format!("{}api/v1/{route}", server.url)).map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("「{}」的服务器地址有误", server.name),
        )
    })?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("「{}」的服务器地址有误", server.name),
        ));
    }
    Ok(url)
}

async fn read_body_bounded(response: &mut reqwest::Response) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
            return None;
        }
        bytes.extend_from_slice(&chunk);
    }
    Some(bytes)
}

async fn resolve_ready_executor(
    state: &Arc<AppState>,
    server_id: &str,
) -> Result<(Server, String, String), PoolError> {
    if !frame::valid_id(server_id) {
        return Err(PoolError::bad(
            "server_unknown",
            "找不到所选远程服务器，请先在「设置 → 服务器」添加",
        ));
    }
    let (mut server, mut secret) = servers::pool_server(state, server_id).ok_or_else(|| {
        PoolError::new(
            StatusCode::NOT_FOUND,
            "server_unknown",
            "找不到所选远程服务器，请先在「设置 → 服务器」添加",
        )
    })?;
    if server.disconnected {
        return Err(PoolError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_disconnected",
            format!(
                "已断开与「{}」的连接，请先在「设置 → 服务器」中连接",
                server.name
            ),
        ));
    }
    if server.device.is_none() {
        servers::device::ensure_device(state, server_id)
            .await
            .map_err(|failure| proxy::upgrade_error(&server, failure))?;
        (server, secret) = servers::pool_server(state, server_id).ok_or_else(|| {
            PoolError::new(
                StatusCode::NOT_FOUND,
                "server_unknown",
                "找不到所选远程服务器",
            )
        })?;
    }
    if server.backend_id.is_none() || server.kernel_pool_reverse.is_none() {
        servers::refresh_server_info(state, &server, &secret).await;
        (server, secret) = servers::pool_server(state, server_id).ok_or_else(|| {
            PoolError::new(
                StatusCode::NOT_FOUND,
                "server_unknown",
                "找不到所选远程服务器",
            )
        })?;
    }
    if server.kernel_pool == Some(false) {
        return Err(PoolError::disabled(&server.name));
    }
    if server.kernel_pool_reverse == Some(false) {
        return Err(PoolError::new(
            StatusCode::CONFLICT,
            "unsupported_version",
            format!(
                "「{}」的版本过旧，尚未支持反向共享通道，请先升级该服务器",
                server.name
            ),
        ));
    }
    let backend_id = server.backend_id.clone().ok_or_else(|| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("无法确认「{}」的内核标识", server.name),
        )
    })?;
    Ok((server, secret, backend_id))
}

fn map_remote_failure(server: &Server, status: StatusCode, payload: Option<&Value>) -> PoolError {
    if status == StatusCode::UNAUTHORIZED {
        return PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unauthorized",
            format!(
                "服务器「{}」的登录已失效，请在「设置 → 服务器」中重新连接",
                server.name
            ),
        );
    }
    if let Some(val) = payload {
        let msg = val["error"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("远程内核「{}」拒绝执行请求", server.name));
        if let Some(code) = val["code"].as_str() {
            let mut err = match code {
                "idempotency_conflict" => PoolError::conflict("idempotency_conflict", msg),
                _ => PoolError::from_code(code, msg),
            };
            err.status = status;
            if let Some(obj) = val.as_object() {
                let mut extra = serde_json::Map::new();
                for (k, v) in obj {
                    if k != "code" && k != "error" {
                        extra.insert(k.clone(), v.clone());
                    }
                }
                if !extra.is_empty() {
                    err = err.with_extra(extra);
                }
            }
            return err;
        }
        return PoolError::new(
            if status.is_client_error() {
                status
            } else {
                StatusCode::BAD_GATEWAY
            },
            "remote_failed",
            msg,
        );
    }
    PoolError::new(
        StatusCode::BAD_GATEWAY,
        "server_unreachable",
        format!(
            "远程内核「{}」返回异常状态（{}）",
            server.name,
            status.as_u16()
        ),
    )
}

/// 請執行端備妥副本。新版的執行端還在取得時先回 202：帶同樣的內容再問，期間轉達進度與取消；舊版的一次等到底。
async fn ensure_on(
    server: &Server,
    secret: &str,
    url: reqwest::Url,
    payload: Vec<u8>,
    transfer: &Transfer,
) -> Result<(StatusCode, Option<Value>), PoolError> {
    const AGAIN: Duration = Duration::from_millis(500);
    /// 已經在取得時，短暫連不上再試這麼多次。
    const RETRIES: usize = 5;
    let mut started = false;
    let mut failed = 0;
    loop {
        let sent = EXEC_HTTP
            .post(url.clone())
            .timeout(ENSURE_TIMEOUT)
            .bearer_auth(secret)
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .body(payload.clone())
            .send()
            .await;
        let mut response = match sent {
            Ok(response) => response,
            Err(_) if started && failed < RETRIES => {
                failed += 1;
                tokio::time::sleep(AGAIN * 4).await;
                continue;
            }
            Err(err) => {
                return Err(PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!(
                        "无法连接「{}」：{}",
                        server.name,
                        if err.is_timeout() {
                            "同步副本超时"
                        } else {
                            "网络请求失败"
                        }
                    ),
                ))
            }
        };
        failed = 0;
        let status = response.status();
        let body = read_body_bounded(&mut response)
            .await
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
        let Some(pending) = body
            .as_ref()
            .filter(|body| status == StatusCode::ACCEPTED && body["pending"] == true)
        else {
            return Ok((status, body));
        };
        started = true;
        if let Ok(progress) = serde_json::from_value(pending["progress"].clone()) {
            transfer.set(progress);
        }
        tokio::select! {
            _ = tokio::time::sleep(AGAIN) => {}
            _ = transfer.cancelled() => {
                if let Some(id) = pending["replicaId"].as_str().filter(|id| frame::valid_id(id)) {
                    let _ = EXEC_HTTP
                        .delete(endpoint(server, &format!("pool/replicas/{id}/clone"))?)
                        .timeout(Duration::from_secs(10))
                        .bearer_auth(secret)
                        .send()
                        .await;
                }
                return Err(PoolError::cancelled());
            }
        }
    }
}

pub(super) async fn execute(
    state: Arc<AppState>,
    input: ExecuteInput,
) -> Result<(StatusCode, Value), PoolError> {
    validate_idempotency_key(&input.idempotency_key)?;
    if input.project_id.trim().is_empty() || input.agent.trim().is_empty() {
        return Err(PoolError::bad("invalid_request", "请选择项目与执行工具"));
    }
    if let Some(ref choice) = input.branch_choice {
        choice.validate()?;
    }
    if let Some(ref confirm) = input.archive_confirm {
        confirm.validate()?;
    }
    let fingerprint = execute_fingerprint(&input)?;
    let _guard = state
        .pool_reverse
        .execute_lock(&input.idempotency_key)
        .await;

    let cached: Option<(String, String)> = state
        .store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT fingerprint, response_json FROM pool_executions WHERE idempotency_key = ?1",
            [&input.idempotency_key],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(PoolError::internal)?;
    if let Some((stored_fp, response_raw)) = cached {
        if stored_fp != fingerprint {
            return Err(PoolError::conflict(
                "idempotency_conflict",
                "幂等键已被不同参数的执行请求使用",
            ));
        }
        let parsed: Value = serde_json::from_str(&response_raw).map_err(PoolError::internal)?;
        return Ok((StatusCode::OK, parsed));
    }

    let project = state
        .store
        .projects()
        .map_err(PoolError::internal)?
        .into_iter()
        .find(|p| p.id == input.project_id)
        .ok_or_else(|| {
            PoolError::new(
                StatusCode::NOT_FOUND,
                "project_not_found",
                "未找到所选本地项目",
            )
        })?;

    let share = {
        let store = Arc::clone(&state.store);
        let project_path = project.path.clone();
        tokio::task::spawn_blocking(move || shares::find_share_by_path(&store, &project_path))
            .await
            .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))??
    }
    .ok_or_else(|| {
        PoolError::new(
            StatusCode::FORBIDDEN,
            "not_authorized",
            "此项目尚未授权给所选远程内核",
        )
    })?;

    let (server, secret, executor_backend_id) =
        resolve_ready_executor(&state, &input.server_id).await?;

    if peers::authorize_grant(&state, &executor_backend_id, &share.id).is_err() {
        return Err(PoolError::new(
            StatusCode::FORBIDDEN,
            "not_authorized",
            "此项目尚未授权给所选远程内核",
        ));
    }
    shares::ensure_allows_snapshot(&share, &local_name(&state))?;

    if let Some(ref choice) = input.branch_choice {
        if choice.mode == "follow" {
            match observe_local_share_source(&state, &share).await {
                Ok(LocalShareObservation::Active(a_branch)) if a_branch != choice.branch => {
                    return Err(PoolError::conflict(
                        "changed",
                        format!(
                            "「{}」当前在分支 {a_branch}，请重新确认后再切换",
                            local_name(&state)
                        ),
                    ));
                }
                Ok(LocalShareObservation::Paused(sync_state)) => {
                    return Err(local_source_paused_error(&local_name(&state), sync_state));
                }
                Ok(LocalShareObservation::Active(_)) | Err(_) => {}
            }
        }
    }

    let owner_backend_id = state
        .store
        .backend_id()
        .map_err(|_| PoolError::internal("无法读取本机标识"))?;

    super::activate(&state);
    reverse::ensure_connected(&state, &input.server_id, REVERSE_READY_TIMEOUT).await?;

    let ensure_url = endpoint(&server, "pool/replicas/ensure")?;
    let mut ensure_req = json!({
        "ownerBackendId": owner_backend_id,
        "folderId": share.id,
        "name": project.name,
        "background": true,
    });
    if let Some(ref choice) = input.branch_choice {
        ensure_req["branchChoice"] = json!(choice);
    }
    if let Some(ref confirm) = input.archive_confirm {
        ensure_req["archiveConfirm"] = json!(confirm);
    }
    let ensure_payload =
        serde_json::to_vec(&ensure_req).map_err(|_| PoolError::internal("无法编码副本同步请求"))?;
    let transfer = state
        .pool_flows
        .jobs
        .transfer(&job_key(&input.idempotency_key));
    let (ensure_status, ensure_json) =
        ensure_on(&server, &secret, ensure_url, ensure_payload, &transfer).await?;
    if !ensure_status.is_success() {
        return Err(map_remote_failure(
            &server,
            ensure_status,
            ensure_json.as_ref(),
        ));
    }
    let ensure_val = ensure_json.ok_or_else(|| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            format!("无法解析「{}」返回的副本信息", server.name),
        )
    })?;
    let replica_val = ensure_val.get("replica").cloned().ok_or_else(|| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            format!("「{}」返回的副本信息缺少字段", server.name),
        )
    })?;
    let replica_id = replica_val["id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            PoolError::new(
                StatusCode::BAD_GATEWAY,
                "protocol_error",
                format!("「{}」返回的副本标识无效", server.name),
            )
        })?
        .to_string();
    let remote_project_id = ensure_val["projectId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            PoolError::new(
                StatusCode::BAD_GATEWAY,
                "protocol_error",
                format!("「{}」返回的项目标识无效", server.name),
            )
        })?
        .to_string();

    let mut ensure_branches = ensure_val
        .get("branches")
        .filter(|v| v.is_object())
        .cloned();
    let pool_branch = if let Some(ref mut branches) = ensure_branches {
        let rep_opt = branches["replica"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let from_source = branches["fromSource"].as_bool().unwrap_or(false);
        let effective_share = if share.format == 0 {
            let store = Arc::clone(&state.store);
            let project_path = project.path.clone();
            let reloaded = tokio::task::spawn_blocking(move || {
                shares::find_share_by_path(&store, &project_path)
            })
            .await
            .ok()
            .and_then(Result::ok)
            .flatten();
            match reloaded {
                Some(cur) if cur.format > 0 && replica_val["epoch"].as_u64() == Some(cur.epoch) => {
                    cur
                }
                _ => share.clone(),
            }
        } else {
            share.clone()
        };
        match observe_local_share_source(&state, &effective_share).await {
            Ok(LocalShareObservation::Active(a_branch)) => {
                if let Some(ref choice) = input.branch_choice {
                    if choice.mode == "follow" && choice.branch != a_branch {
                        return Err(PoolError::conflict(
                            "changed",
                            format!(
                                "「{}」当前在分支 {a_branch}，请重新确认后再切换",
                                local_name(&state)
                            ),
                        ));
                    }
                }
                let is_switched = from_source && rep_opt.as_deref().is_some_and(|r| r != a_branch);
                branches["source"] = Value::String(a_branch.clone());
                branches["paused"] = Value::Bool(false);
                branches["switched"] = Value::Bool(is_switched);
                if input.branch_choice.is_none() && is_switched {
                    let replica_br = rep_opt.as_deref().unwrap_or("");
                    return Ok((
                        StatusCode::CONFLICT,
                        json!({
                            "code": "branch_choice",
                            "error": format!(
                                "「{}」上的副本在 {}，本机当前在 {}。请更新客户端后选择要使用的分支，或在本机切换回 {} 后重试",
                                server.name, replica_br, a_branch, replica_br
                            ),
                            "branches": {
                                "replica": replica_br,
                                "source": a_branch,
                            },
                        }),
                    ));
                }
            }
            Ok(LocalShareObservation::Paused(sync_state)) => {
                if let Some(ref choice) = input.branch_choice {
                    if choice.mode == "follow" {
                        return Err(local_source_paused_error(&local_name(&state), sync_state));
                    }
                }
                branches["paused"] = Value::Bool(true);
                branches["switched"] = Value::Bool(false);
            }
            Err(_) => {
                if input.branch_choice.is_none() && branches["switched"].as_bool() == Some(true) {
                    let replica_br = branches["replica"].as_str().unwrap_or("");
                    let source_br = branches["source"].as_str().unwrap_or("main");
                    return Ok((
                        StatusCode::CONFLICT,
                        json!({
                            "code": "branch_choice",
                            "error": format!(
                                "「{}」上的副本在 {}，本机当前在 {}。请更新客户端后选择要使用的分支，或在本机切换回 {} 后重试",
                                server.name, replica_br, source_br, replica_br
                            ),
                            "branches": {
                                "replica": branches["replica"],
                                "source": branches["source"],
                            },
                        }),
                    ));
                }
            }
        }
        rep_opt
    } else {
        // 舊版 B 回應沒有 branches：以 shares::ensure_branch_capability 擋下 Git 專案的新共享，
        // format = 0 與未使用 Git 的共享照現在的方式開始。
        let state_cap = Arc::clone(&state);
        let share_id_cap = share.id.clone();
        let server_name_cap = server.name.clone();
        tokio::task::spawn_blocking(move || {
            shares::ensure_branch_capability(&state_cap, &share_id_cap, false, || server_name_cap)
        })
        .await
        .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))??;
        None
    };

    // 確保本機往 B 的 UI 中轉處於活躍狀態，前端隨後訂閱 `/servers/{id}/api/...` 無須等待。
    state.servers.wake(&input.server_id);

    let mut launch_body = json!({
        "idempotencyKey": input.idempotency_key,
        "projectId": remote_project_id,
        "agent": input.agent,
        "args": input.args,
        "ownerBackendId": owner_backend_id,
        "ownerProjectId": project.id,
        "poolShareId": share.id,
        "poolReplicaId": replica_id,
    });
    if let Some(ref branch) = pool_branch {
        launch_body["poolBranch"] = Value::String(branch.clone());
    }
    if let Some(ref prompt) = input.initial_prompt {
        launch_body["initialPrompt"] = Value::String(prompt.clone());
    }
    if let Some(ref title) = input.title {
        launch_body["title"] = Value::String(title.clone());
    }
    if let Some(ref profile) = input.profile {
        launch_body["profile"] = Value::String(profile.clone());
    }
    if let Some(window) = input.context_window {
        launch_body["contextWindow"] = json!(window);
    }

    let sessions_url = endpoint(&server, "sessions")?;
    let launch_payload = serde_json::to_vec(&launch_body)
        .map_err(|_| PoolError::internal("无法编码会话启动请求"))?;
    let mut launch_resp = EXEC_HTTP
        .post(sessions_url)
        .timeout(LAUNCH_TIMEOUT)
        .bearer_auth(&secret)
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(launch_payload)
        .send()
        .await
        .map_err(|err| {
            PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!(
                    "无法在「{}」上启动会话：{}",
                    server.name,
                    if err.is_timeout() {
                        "请求超时"
                    } else {
                        "网络请求失败"
                    }
                ),
            )
        })?;
    let launch_status = launch_resp.status();
    let launch_json = read_body_bounded(&mut launch_resp)
        .await
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    if !launch_status.is_success() {
        return Err(map_remote_failure(
            &server,
            launch_status,
            launch_json.as_ref(),
        ));
    }
    let session_val = launch_json.ok_or_else(|| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            format!("无法解析「{}」返回的会话信息", server.name),
        )
    })?;

    let mut response_val = json!({
        "serverId": input.server_id,
        "shareId": share.id,
        "replicaId": replica_id,
        "remoteProjectId": remote_project_id,
        "replica": replica_val,
        "session": session_val,
    });
    // 執行端在沿用副本前做的同步檢查（舊版執行端沒有這個欄位）。
    if let Some(presync) = ensure_val.get("presync").filter(|v| v.is_object()) {
        response_val["presync"] = presync.clone();
    }
    if let Some(branches) = ensure_branches {
        response_val["branches"] = branches;
    }
    if let Some(sw) = ensure_val.get("switch").filter(|v| v.is_object()) {
        response_val["switch"] = sw.clone();
    }
    for key in [
        "archivePath",
        "archivedBranch",
        "archivedCommits",
        "archivedTotal",
    ] {
        if let Some(val) = ensure_val.get(key).filter(|v| !v.is_null()) {
            response_val[key] = val.clone();
        }
    }
    let serialized = serde_json::to_string(&response_val).map_err(PoolError::internal)?;
    state
        .store
        .0
        .lock()
        .unwrap()
        .execute(
            "INSERT OR REPLACE INTO pool_executions (
                idempotency_key, fingerprint, server_id, share_id, replica_id, remote_project_id, response_json, created_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                input.idempotency_key,
                fingerprint,
                input.server_id,
                share.id,
                replica_id,
                remote_project_id,
                serialized,
                now() as i64,
            ],
        )
        .map_err(PoolError::internal)?;

    let out_status = if launch_status == StatusCode::OK {
        StatusCode::OK
    } else {
        StatusCode::CREATED
    };
    Ok((out_status, response_val))
}

pub(super) async fn remote_replica_action(
    state: Arc<AppState>,
    server_id: &str,
    replica_id: &str,
    action: &str,
    body: Option<Value>,
) -> Result<(StatusCode, Value), PoolError> {
    if !frame::valid_id(replica_id)
        || !matches!(
            action,
            "fetch" | "update" | "push" | "push-preview" | "switch"
        )
    {
        return Err(PoolError::bad("invalid_request", "远程副本操作参数有误"));
    }
    let (server, secret, _) = resolve_ready_executor(&state, server_id).await?;
    state.servers.wake(server_id);
    super::activate(&state);
    reverse::ensure_connected(&state, server_id, REVERSE_READY_TIMEOUT).await?;

    let url = endpoint(&server, &format!("pool/replicas/{replica_id}/{action}"))?;
    let mut req = EXEC_HTTP
        .post(url)
        .timeout(ENSURE_TIMEOUT)
        .bearer_auth(&secret);
    if let Some(payload) = body {
        let encoded =
            serde_json::to_vec(&payload).map_err(|_| PoolError::internal("无法编码同步请求"))?;
        req = req
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .body(encoded);
    }
    let mut resp = req.send().await.map_err(|err| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!(
                "无法连接「{}」：{}",
                server.name,
                if err.is_timeout() {
                    "操作超时"
                } else {
                    "网络请求失败"
                }
            ),
        )
    })?;
    let status = resp.status();
    let parsed = read_body_bounded(&mut resp)
        .await
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    match parsed {
        Some(value) => Ok((status, value)),
        None if status.is_success() => Ok((status, json!({}))),
        // 舊版執行內核沒有這個操作（路由不存在、沒有內容）：照實回 404，用戶端照舊的做法。
        None if status == StatusCode::NOT_FOUND => Err(PoolError::new(
            StatusCode::NOT_FOUND,
            "unsupported",
            format!("远程内核「{}」的版本较旧，不支持此操作", server.name),
        )),
        None => Err(map_remote_failure(&server, status, None)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn execute_fingerprint_matches_fixed_hash_without_branch_choice_and_distinguishes_choices() {
        let base = ExecuteInput {
            idempotency_key: "key-ignored-by-fp".into(),
            project_id: "proj-1".into(),
            server_id: "srv-1".into(),
            agent: "codex".into(),
            args: vec!["--model".into(), "o3".into()],
            initial_prompt: Some("hello".into()),
            title: Some("Title".into()),
            profile: None,
            context_window: Some(128000),
            branch_choice: None,
            archive_confirm: None,
            background: false,
        };
        let fp_none = execute_fingerprint(&base).unwrap();
        assert_eq!(
            fp_none,
            "c6f304f264db65de4638742eef5b342fb02a9e629165f885a87d9635e6a307d1"
        );

        let mut keep_a = base.clone();
        keep_a.branch_choice = Some(BranchChoice {
            mode: "keep".into(),
            branch: "feature-a".into(),
        });
        let fp_keep_a = execute_fingerprint(&keep_a).unwrap();
        assert_ne!(fp_keep_a, fp_none);

        let mut follow_a = base.clone();
        follow_a.branch_choice = Some(BranchChoice {
            mode: "follow".into(),
            branch: "feature-a".into(),
        });
        let fp_follow_a = execute_fingerprint(&follow_a).unwrap();
        assert_ne!(fp_follow_a, fp_none);
        assert_ne!(fp_follow_a, fp_keep_a);

        let mut follow_b = base.clone();
        follow_b.branch_choice = Some(BranchChoice {
            mode: "follow".into(),
            branch: "feature-b".into(),
        });
        let fp_follow_b = execute_fingerprint(&follow_b).unwrap();
        assert_ne!(fp_follow_b, fp_follow_a);

        let mut with_confirm = base.clone();
        with_confirm.archive_confirm = Some(ArchiveConfirm {
            epoch: 2,
            sessions: 0,
            dirty: 1,
            unpushed: vec![UnpushedBranch {
                branch: "main".into(),
                commits: 2,
            }],
        });
        let fp_confirm = execute_fingerprint(&with_confirm).unwrap();
        assert_ne!(fp_confirm, fp_none);
        let mut with_confirm_e3 = with_confirm.clone();
        with_confirm_e3.archive_confirm.as_mut().unwrap().epoch = 3;
        assert_ne!(execute_fingerprint(&with_confirm_e3).unwrap(), fp_confirm);
    }

    #[test]
    fn shared_branch_choice_validation_accepts_keep_follow_and_rejects_bad_inputs() {
        for mode in ["keep", "follow"] {
            assert!(BranchChoice {
                mode: mode.into(),
                branch: "feature/sub-1".into(),
            }
            .validate()
            .is_ok());
        }
        assert_eq!(
            BranchChoice {
                mode: "merge".into(),
                branch: "main".into(),
            }
            .validate()
            .unwrap_err()
            .code,
            "invalid_request"
        );
        for bad_branch in ["", "   ", "-opt", "a..b", "/lead", "trail/", "a//b"] {
            assert_eq!(
                BranchChoice {
                    mode: "follow".into(),
                    branch: bad_branch.into(),
                }
                .validate()
                .unwrap_err()
                .code,
                "invalid_request",
                "{bad_branch:?}"
            );
        }
    }

    #[cfg(any(unix, windows))]
    #[tokio::test]
    async fn observe_legacy_format_zero_share_reports_paused_states_and_keeps_main_for_active_branches(
    ) {
        let tmp = tempfile::tempdir().unwrap();
        let data_dir = tmp.path().join("data");
        std::fs::create_dir_all(&data_dir).unwrap();
        let state = AppState::for_test(&data_dir);

        let plain_dir = tmp.path().join("plain");
        std::fs::create_dir_all(&plain_dir).unwrap();
        std::fs::write(plain_dir.join("a.txt"), "plain\n").unwrap();

        let make_record =
            |path: &std::path::Path, format: u64, versioned: Option<bool>| shares::ShareRecord {
                source: frame::BranchInfo {
                    branch: Some("main".into()),
                    versioned,
                    sync_state: frame::SyncState::Unknown,
                },
                format,
                id: "00000000-0000-0000-0000-000000000077".into(),
                name: "legacy".into(),
                path: path.to_string_lossy().into_owned(),
                root_dev: 0,
                root_ino: 0,
                root_ino_hi: 0,
                excludes: Vec::new(),
                use_gitignore: true,
                state: "active".into(),
                epoch: 1,
                head: None,
                applied_commit: None,
                created_at: 1,
                updated_at: 1,
            };

        // 1. 未使用 Git 的舊共享（versioned 為空）：回 Active("main")。
        assert_eq!(
            observe_local_share_source(&state, &make_record(&plain_dir, 0, None))
                .await
                .unwrap(),
            LocalShareObservation::Active("main".into())
        );

        // 2. 原本已記為 Git（versioned = true）但找不到 .git：回 Paused(PausedNoGit)。
        assert_eq!(
            observe_local_share_source(&state, &make_record(&plain_dir, 0, Some(true)))
                .await
                .unwrap(),
            LocalShareObservation::Paused(frame::SyncState::PausedNoGit)
        );

        // 3. Git 倉庫在非 main 分支：format = 0 仍回 Active("main")；format = 1 回實際分支。
        let repo_dir = tmp.path().join("repo");
        std::fs::create_dir_all(&repo_dir).unwrap();
        std::fs::write(repo_dir.join("f.txt"), "v1\n").unwrap();
        let (git_bin, git_path) = crate::pool::shadow::git_binary_and_path();
        let run_git = |args: &[&str]| {
            let st = std::process::Command::new(&git_bin)
                .args(args)
                .current_dir(&repo_dir)
                .env("PATH", &git_path)
                .env("HOME", tmp.path())
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .status()
                .unwrap();
            assert!(st.success(), "git {args:?} failed");
        };
        run_git(&["init", "-q", "-b", "feature/legacy"]);
        run_git(&["config", "user.email", "t@tap.local"]);
        run_git(&["config", "user.name", "Tester"]);
        run_git(&["add", "."]);
        run_git(&["commit", "-q", "-m", "c1"]);
        std::fs::write(repo_dir.join("f.txt"), "v2\n").unwrap();
        run_git(&["commit", "-q", "-am", "c2"]);

        assert_eq!(
            observe_local_share_source(&state, &make_record(&repo_dir, 0, None))
                .await
                .unwrap(),
            LocalShareObservation::Active("main".into())
        );
        assert_eq!(
            observe_local_share_source(&state, &make_record(&repo_dir, 1, Some(true)))
                .await
                .unwrap(),
            LocalShareObservation::Active("feature/legacy".into())
        );

        // 4. detached HEAD：format = 0 也必須回 Paused(PausedDetached)。
        run_git(&["checkout", "-q", "--detach", "HEAD~1"]);
        assert_eq!(
            observe_local_share_source(&state, &make_record(&repo_dir, 0, None))
                .await
                .unwrap(),
            LocalShareObservation::Paused(frame::SyncState::PausedDetached)
        );

        // 5. rebase 進行中（HEAD 處於游離且存在 rebase-merge）：format = 0 也必須回 Paused(PausedRebase)。
        std::fs::create_dir_all(repo_dir.join(".git/rebase-merge")).unwrap();
        assert_eq!(
            observe_local_share_source(&state, &make_record(&repo_dir, 0, None))
                .await
                .unwrap(),
            LocalShareObservation::Paused(frame::SyncState::PausedRebase)
        );
        std::fs::remove_dir_all(repo_dir.join(".git/rebase-merge")).unwrap();
        run_git(&["checkout", "-q", "feature/legacy"]);

        // 6. 移除 .git 後（versioned = true）：回 Paused(PausedNoGit)。
        std::fs::remove_dir_all(repo_dir.join(".git")).unwrap();
        assert_eq!(
            observe_local_share_source(&state, &make_record(&repo_dir, 0, Some(true)))
                .await
                .unwrap(),
            LocalShareObservation::Paused(frame::SyncState::PausedNoGit)
        );
    }
}
