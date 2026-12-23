//! 本機 CLI 帳號保管與切換的 HTTP 接口。

use super::{ensure_account_supported, AccountError};
use crate::{
    http::ApiError,
    sessions::reconnect::{AccountReconnectProgress, AccountReconnectRow},
    AppState,
};
use axum::{
    body::Bytes,
    extract::{Path, State},
    http::StatusCode,
    response::IntoResponse,
    routing::{get, patch, post, put},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, MutexGuard, OnceLock,
    },
    time::Instant,
};
use uuid::Uuid;

static SWITCHES_REVISION: AtomicU64 = AtomicU64::new(0);

pub(crate) fn switches_revision() -> u64 {
    SWITCHES_REVISION.load(Ordering::Relaxed)
}

pub(crate) fn bump_switches() {
    SWITCHES_REVISION.fetch_add(1, Ordering::Relaxed);
    crate::events::notify();
}

impl From<AccountError> for ApiError {
    fn from(error: AccountError) -> Self {
        match error {
            AccountError::BadRequest(msg) => ApiError(StatusCode::BAD_REQUEST, msg),
            AccountError::NotFound(msg) => ApiError(StatusCode::NOT_FOUND, msg),
            AccountError::Conflict(msg) => ApiError(StatusCode::CONFLICT, msg),
            AccountError::Internal(msg) => ApiError(StatusCode::INTERNAL_SERVER_ERROR, msg),
        }
    }
}

pub fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/agents/{id}/accounts", get(list).post(create))
        .route("/agents/{id}/accounts/capture", post(capture))
        .route("/agents/{id}/accounts/cleanup-legacy", post(cleanup_legacy))
        .route("/agents/{id}/accounts/risk-ack", put(acknowledge_risk))
        .route(
            "/agents/{id}/accounts/{account}",
            patch(rename).delete(remove),
        )
        .route("/agents/{id}/accounts/{account}/login", post(prepare_login))
        .route("/agents/{id}/accounts/{account}/switch", post(switch))
        .route("/agents/{id}/account-switches", post(start_switch))
        .route(
            "/agents/{id}/account-switches/{operation}",
            get(switch_progress),
        )
}

#[derive(Deserialize)]
struct NameRequest {
    name: String,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SwitchRequest {
    /// 保留舊欄位供相容解析，獨立設定檔目錄模式下忽略此欄位。
    #[serde(default)]
    _capture_name: Option<String>,
}

#[derive(Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct SwitchTarget {
    profile_id: Option<String>,
    account_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StartSwitch {
    request_id: String,
    #[serde(flatten)]
    target: SwitchTarget,
}

#[derive(Default)]
pub(super) struct Switches {
    /// 同一程序內，配置套用及排定也屬於同一次換號，避免前一筆在後一筆之後才改配置。
    active: Mutex<()>,
    requests: Mutex<Operations>,
}

const OPERATION_LIMIT: usize = 50;

#[derive(Default)]
struct Operations {
    requests: HashMap<(String, String), String>,
    by_id: HashMap<String, OperationEntry>,
}

struct OperationEntry {
    key: (String, String),
    created: Instant,
    operation: Arc<Operation>,
}

impl Operations {
    /// 冪等重播以同一程序內仍保留的紀錄為限。滿 50 筆先淘汰最舊的已結束操作；
    /// 換槽或重連仍在進行的保留。如果全都在進行，請稍後重新送出。
    fn register(
        &mut self,
        cli: String,
        request: StartSwitch,
    ) -> Result<Arc<Operation>, AccountError> {
        let key = (cli, request.request_id);
        if let Some(id) = self.requests.get(&key) {
            let op = &self.by_id[id].operation;
            if op.target != request.target {
                return Err(AccountError::conflict("该请求编号已用于其他切换目标"));
            }
            return Ok(Arc::clone(op));
        }
        if self.by_id.len() >= OPERATION_LIMIT {
            let oldest = self
                .by_id
                .values()
                .filter(|entry| {
                    entry.operation.result.get().is_some_and(|done| {
                        done.sessions.iter().all(|row| {
                            !matches!(row.lock().unwrap().status, "scheduled" | "reconnecting")
                        })
                    })
                })
                .min_by_key(|entry| entry.created)
                .map(|entry| entry.operation.id.clone())
                .ok_or_else(|| AccountError::conflict("进行中的账号切换过多，请稍后重试"))?;
            let evicted = self.by_id.remove(&oldest).unwrap();
            self.requests.remove(&evicted.key);
        }
        let operation = Arc::new(Operation {
            id: Uuid::new_v4().to_string(),
            target: request.target,
            result: OnceLock::new(),
        });
        self.requests.insert(key.clone(), operation.id.clone());
        self.by_id.insert(
            operation.id.clone(),
            OperationEntry {
                key,
                created: Instant::now(),
                operation: Arc::clone(&operation),
            },
        );
        Ok(operation)
    }

    fn get(&self, cli: &str, id: &str) -> Option<Arc<Operation>> {
        self.by_id
            .get(id)
            .filter(|entry| entry.key.0 == cli)
            .map(|entry| Arc::clone(&entry.operation))
    }
}

impl Switches {
    fn begin(&self) -> Result<MutexGuard<'_, ()>, AccountError> {
        self.active
            .try_lock()
            .map_err(|_| AccountError::conflict("已有切换进行中"))
    }
}

struct Operation {
    id: String,
    target: SwitchTarget,
    // 同一 requestId 同時送到時共用第一次的結果，不重寫槽也不重排會話。
    result: OnceLock<Completed>,
}

struct Completed {
    summary: SwitchSummary,
    sessions: Vec<AccountReconnectRow>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct SwitchSummary {
    operation_id: String,
    phase: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    slot_status: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    active_account_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    generation: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    profile_applied: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SwitchProgress {
    #[serde(flatten)]
    summary: SwitchSummary,
    sessions: Vec<AccountReconnectProgress>,
    #[serde(skip_serializing_if = "Option::is_none")]
    external_action: Option<&'static str>,
}

async fn list(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let result = tokio::task::spawn_blocking(move || state.accounts.list(&id))
        .await
        .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "读取账号列表失败".into()))?
        .map_err(ApiError::from)?;
    Ok(Json(result))
}

async fn create(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<NameRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let result =
        tokio::task::spawn_blocking(move || state.accounts.create_profile_account(&id, &body.name))
            .await
            .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "创建账号失败".into()))?
            .map_err(ApiError::from)?;
    Ok((StatusCode::CREATED, Json(result)))
}

async fn prepare_login(
    State(state): State<Arc<AppState>>,
    Path((id, account)): Path<(String, String)>,
) -> Result<impl IntoResponse, ApiError> {
    let result = tokio::task::spawn_blocking(move || state.accounts.prepare_login(&id, &account))
        .await
        .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "准备登录配置失败".into()))?
        .map_err(ApiError::from)?;
    Ok(Json(result))
}

async fn cleanup_legacy(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let result = tokio::task::spawn_blocking(move || state.accounts.cleanup_legacy(&id))
        .await
        .map_err(|_| {
            ApiError(
                StatusCode::INTERNAL_SERVER_ERROR,
                "清理旧版账号文件失败".into(),
            )
        })?
        .map_err(ApiError::from)?;
    Ok(Json(result))
}

async fn acknowledge_risk(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let cli = id.clone();
    tokio::task::spawn_blocking(move || state.accounts.acknowledge_risk(&id))
        .await
        .map_err(|_| {
            ApiError(
                StatusCode::INTERNAL_SERVER_ERROR,
                "保存风险确认状态失败".into(),
            )
        })?
        .map_err(ApiError::from)?;
    Ok(Json(json!({ "cli": cli, "riskAcknowledged": true })))
}

async fn capture(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<NameRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let result =
        tokio::task::spawn_blocking(move || state.accounts.capture_current(&id, &body.name))
            .await
            .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "收录账号失败".into()))?
            .map_err(ApiError::from)?;
    let status = if result.created {
        StatusCode::CREATED
    } else {
        StatusCode::OK
    };
    Ok((status, Json(result)))
}

async fn rename(
    State(state): State<Arc<AppState>>,
    Path((id, account)): Path<(String, String)>,
    Json(body): Json<NameRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let updated =
        tokio::task::spawn_blocking(move || state.accounts.rename(&id, &account, &body.name))
            .await
            .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "更改账号名称失败".into()))?
            .map_err(ApiError::from)?;
    Ok(Json(json!({ "account": updated })))
}

async fn remove(
    State(state): State<Arc<AppState>>,
    Path((id, account)): Path<(String, String)>,
) -> Result<impl IntoResponse, ApiError> {
    let deleted_id = account.clone();
    tokio::task::spawn_blocking(move || {
        state.accounts.delete_checking_live(&id, &account, |dir| {
            state.sessions.has_running_profile_session(&id, dir)
        })?;
        // 解除曾綁定此帳號的配置引用，讓舊配置退回沿用目前登入。
        let _ = state.sessions.clear_profile_account(&id, &account);
        Ok::<(), AccountError>(())
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "删除账号失败".into()))?
    .map_err(ApiError::from)?;
    Ok(Json(json!({ "deleted": true, "id": deleted_id })))
}

async fn switch(
    State(state): State<Arc<AppState>>,
    Path((id, account)): Path<(String, String)>,
    body: Bytes,
) -> Result<impl IntoResponse, ApiError> {
    if !body.iter().all(|byte| byte.is_ascii_whitespace()) {
        let _: SwitchRequest =
            serde_json::from_slice(&body).map_err(|_| ApiError::bad("请求格式无效"))?;
    }
    let result = tokio::task::spawn_blocking(move || {
        let _switch = state.accounts.switches.begin()?;
        let result = state.accounts.switch(&id, &account)?;
        if result.changed {
            crate::quota::notify_account_changed(&state, &id);
            if let Err(error) =
                state
                    .sessions
                    .schedule_account_reconnect(&id, None, result.generation)
            {
                crate::log_warn!("{id} 账号已切换，无法排定会话重新连接：{error:#}");
            }
        }
        Ok::<_, AccountError>(result)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "切换账号失败".into()))?
    .map_err(ApiError::from)?;
    Ok(Json(result))
}

fn perform_switch(state: &AppState, cli: &str, op: &Operation) -> Result<Completed, AccountError> {
    let _switch = state.accounts.switches.begin()?;
    let profile = op.target.profile_id.as_deref();
    let explicit = op.target.account_id.as_deref();
    let account = if let Some(profile) = profile {
        let profiles = state
            .sessions
            .profiles(cli)
            .map_err(|_| AccountError::internal("读取配置失败"))?;
        if !profiles.has(profile) {
            return Err(AccountError::not_found("未找到所选配置"));
        }
        let bound = profiles.pick(Some(profile)).account_id.as_deref();
        if explicit.is_some() && explicit != bound {
            return Err(AccountError::conflict("所选配置与账号不一致"));
        }
        bound
            .ok_or_else(|| AccountError::bad("所选配置未绑定账号"))?
            .to_owned()
    } else {
        explicit
            .ok_or_else(|| AccountError::bad("请选择配置或账号"))?
            .to_owned()
    };
    let result = state.accounts.switch(cli, &account)?;
    if result.changed {
        crate::quota::notify_account_changed(state, cli);
    }
    Ok(complete_switch(
        &state.sessions,
        cli,
        &op.id,
        profile,
        result,
        |profile| {
            state
                .sessions
                .set_account_switch_profile(cli, profile, &account)
        },
    ))
}

fn complete_switch(
    manager: &crate::sessions::Manager,
    cli: &str,
    operation: &str,
    profile: Option<&str>,
    result: super::SwitchResult,
    save_profile: impl FnOnce(&str) -> anyhow::Result<()>,
) -> Completed {
    let mut warnings = Vec::new();
    if result.list_unavailable {
        warnings.push("无法读取账号列表");
    }
    let profile_applied = profile.map(|profile| match save_profile(profile) {
        Ok(()) => true,
        Err(error) => {
            crate::log_warn!("{cli} 账号已确认，无法保存默认配置：{error:#}");
            warnings.push("未能将所选配置设为默认配置");
            false
        }
    });
    let effective_profile = profile.filter(|_| profile_applied == Some(true));
    let sessions = if result.changed || effective_profile.is_some() {
        manager
            .schedule_account_reconnect(cli, effective_profile, result.generation)
            .unwrap_or_else(|error| {
                crate::log_warn!("{cli} 账号已确认，无法排定会话重新连接：{error:#}");
                warnings.push("未能排定会话重新连接");
                Vec::new()
            })
    } else {
        Vec::new()
    };
    Completed {
        summary: SwitchSummary {
            operation_id: operation.to_owned(),
            phase: "committed",
            slot_status: Some("switched"),
            active_account_id: Some(result.active_account_id),
            generation: Some(result.generation),
            profile_applied,
            error: (!warnings.is_empty()).then(|| warnings.join("；")),
        },
        sessions,
    }
}

async fn start_switch(
    State(state): State<Arc<AppState>>,
    Path(cli): Path<String>,
    body: Bytes,
) -> Result<impl IntoResponse, ApiError> {
    let request: StartSwitch =
        serde_json::from_slice(&body).map_err(|_| ApiError::bad("请求格式无效"))?;
    ensure_account_supported(&cli)?;
    if request.request_id.is_empty()
        || request.request_id.len() > 128
        || !request
            .request_id
            .bytes()
            .all(|byte| byte.is_ascii_graphic())
    {
        return Err(ApiError::bad("切换请求编号格式有误"));
    }
    let summary = tokio::task::spawn_blocking(move || {
        let op = state
            .accounts
            .switches
            .requests
            .lock()
            .unwrap()
            .register(cli.clone(), request)?;
        bump_switches();
        let done = op.result.get_or_init(|| {
            perform_switch(&state, &cli, &op).unwrap_or_else(|error| Completed {
                summary: SwitchSummary {
                    operation_id: op.id.clone(),
                    phase: "failed",
                    slot_status: None,
                    active_account_id: None,
                    generation: None,
                    profile_applied: None,
                    error: Some(error.to_string()),
                },
                sessions: Vec::new(),
            })
        });
        bump_switches();
        Ok::<_, AccountError>(done.summary.clone())
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "切换账号失败".into()))??;
    Ok((StatusCode::ACCEPTED, Json(summary)))
}

fn build_switch_progress(state: &AppState, cli: &str, id: &str) -> Option<SwitchProgress> {
    let op = state
        .accounts
        .switches
        .requests
        .lock()
        .unwrap()
        .get(cli, id)?;
    let Some(done) = op.result.get() else {
        return Some(SwitchProgress {
            summary: SwitchSummary {
                operation_id: op.id.clone(),
                phase: "switching",
                slot_status: None,
                active_account_id: None,
                generation: None,
                profile_applied: None,
                error: None,
            },
            sessions: Vec::new(),
            external_action: None,
        });
    };
    let sessions = done
        .sessions
        .iter()
        .map(|row| row.lock().unwrap().clone())
        .collect();
    Some(SwitchProgress {
        summary: done.summary.clone(),
        sessions,
        external_action: None,
    })
}

/// 取得帳號切換進度的 JSON 視圖（與 HTTP `GET /agents/{id}/account-switches/{operation}` 同構）。
pub(crate) fn switch_progress_value(state: &AppState, cli: &str, id: &str) -> Option<Value> {
    let progress = build_switch_progress(state, cli, id)?;
    serde_json::to_value(progress).ok()
}

async fn switch_progress(
    State(state): State<Arc<AppState>>,
    Path((cli, id)): Path<(String, String)>,
) -> Result<impl IntoResponse, ApiError> {
    let result = tokio::task::spawn_blocking(move || -> Result<SwitchProgress, AccountError> {
        build_switch_progress(&state, &cli, &id)
            .ok_or_else(|| AccountError::not_found("未找到账号切换操作"))
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "读取切换进度失败".into()))??;
    Ok(Json(result))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switch_history_evicts_the_oldest_finished_operation_and_preserves_active_ones() {
        let mut history = Operations::default();
        let request = |id: &str| StartSwitch {
            request_id: id.into(),
            target: SwitchTarget::default(),
        };
        let changing_slot = history.register("agy".into(), request("changing")).unwrap();
        let reconnecting = history
            .register("agy".into(), request("reconnecting"))
            .unwrap();
        let finish = |op: &Operation, sessions| {
            assert!(op
                .result
                .set(Completed {
                    sessions,
                    summary: SwitchSummary {
                        operation_id: op.id.clone(),
                        phase: "committed",
                        slot_status: Some("switched"),
                        active_account_id: None,
                        generation: Some(1),
                        profile_applied: None,
                        error: None
                    },
                })
                .is_ok());
        };
        finish(
            &reconnecting,
            vec![Arc::new(Mutex::new(AccountReconnectProgress {
                old_id: "session".into(),
                new_id: None,
                status: "scheduled",
                reason: None,
            }))],
        );
        let oldest = history.register("agy".into(), request("first")).unwrap();
        history.by_id.get_mut(&oldest.id).unwrap().created =
            Instant::now() - std::time::Duration::from_secs(1);
        finish(&oldest, Vec::new());
        for n in 3..OPERATION_LIMIT {
            let op = history
                .register("agy".into(), request(&n.to_string()))
                .unwrap();
            finish(&op, Vec::new());
        }
        let latest = history.register("agy".into(), request("latest")).unwrap();
        assert_eq!(history.by_id.len(), OPERATION_LIMIT);
        assert_eq!(history.requests.len(), OPERATION_LIMIT);
        assert!(history.get("agy", &oldest.id).is_none());
        assert!(history.get("agy", &changing_slot.id).is_some());
        assert!(history.get("agy", &reconnecting.id).is_some());
        assert_eq!(
            history
                .register("agy".into(), request("latest"))
                .unwrap()
                .id,
            latest.id
        );
        assert_ne!(
            history.register("agy".into(), request("first")).unwrap().id,
            oldest.id
        );
    }
}
