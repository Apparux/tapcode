//! B 的 Core 才會向 A 送出已配對的 Bearer。HTTP 管理查詢與 Git 升級都直連，且不跟隨重新導向。

use super::{
    peers::{self, Available, Registration},
    PoolError,
};
use crate::{
    servers::{self, Server},
    AppState,
};
use axum::http::StatusCode;
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex},
    time::Duration,
};

const CONNECT: Duration = Duration::from_secs(10);

static HTTP: LazyLock<reqwest::Client> = LazyLock::new(|| {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .timeout(CONNECT)
        .user_agent(format!("Tap-Code/{}", crate::VERSION))
        .build()
        .expect("pool HTTP client")
});

#[derive(Default)]
pub struct Registrations(Mutex<HashMap<String, Arc<tokio::sync::Mutex<Option<String>>>>>);

fn target(state: &AppState, id: &str) -> Result<(Server, String), PoolError> {
    // 不把不可信的網址參數帶進錯誤訊息。
    if !super::frame::valid_id(id) {
        return Err(PoolError::bad(
            "server_unknown",
            "找不到服务器，请先在「设置 → 服务器」添加",
        ));
    }
    let (server, secret) = servers::pool_server(state, id).ok_or_else(|| {
        PoolError::new(
            StatusCode::NOT_FOUND,
            "server_unknown",
            format!("找不到服务器「{id}」，请先在「设置 → 服务器」添加"),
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
        return Err(peers::device_required());
    }
    Ok((server, secret))
}

fn unreachable(server: &Server, reason: &str) -> PoolError {
    PoolError::new(
        StatusCode::BAD_GATEWAY,
        "server_unreachable",
        format!("无法连接「{}」：{reason}", server.name),
    )
}

fn endpoint(server: &Server, route: &str) -> Result<reqwest::Url, PoolError> {
    let url = reqwest::Url::parse(&format!("{}api/v1/{route}", server.url))
        .map_err(|_| unreachable(server, "服务器地址有误"))?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(unreachable(server, "服务器地址有误"));
    }
    Ok(url)
}

fn remote_error(server: &Server, status: StatusCode, code: Option<&str>) -> PoolError {
    match (status, code) {
        (StatusCode::UNAUTHORIZED, _) => PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unauthorized",
            format!(
                "服务器「{}」的登录已失效，请在设置的「服务器」中重新连接",
                server.name
            ),
        ),
        (_, Some("not_shared")) => PoolError::not_shared(),
        (StatusCode::NOT_FOUND, _) => PoolError::disabled(&server.name),
        (StatusCode::FORBIDDEN, Some("relayed")) => PoolError::relayed(),
        (StatusCode::FORBIDDEN, Some("device_required")) => peers::device_required(),
        (StatusCode::FORBIDDEN, _) => PoolError::not_shared(),
        (StatusCode::CONFLICT | StatusCode::TOO_MANY_REQUESTS, _) => PoolError::busy(),
        _ => unreachable(server, "服务器拒绝连接"),
    }
}

async fn body(response: &mut reqwest::Response) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if bytes.len() + chunk.len() > 1024 * 1024 {
            return None;
        }
        bytes.extend_from_slice(&chunk);
    }
    Some(bytes)
}

async fn checked(
    server: &Server,
    request: reqwest::RequestBuilder,
) -> Result<reqwest::Response, PoolError> {
    let mut response = request.send().await.map_err(|error| {
        unreachable(
            server,
            if error.is_timeout() {
                "连接超时"
            } else {
                "无法建立连接"
            },
        )
    })?;
    if response.status().is_success() {
        return Ok(response);
    }
    let status = response.status();
    let value = body(&mut response)
        .await
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok());
    // 不回傳上游原始錯誤、標頭或任意欄位。
    Err(remote_error(
        server,
        status,
        value.as_ref().and_then(|value| value["code"].as_str()),
    ))
}

/// 那台開著共享文件夹嗎（`/info` 的 `capabilities.kernelPool`）。
async fn offers_pool(server: &Server, secret: &str) -> Result<(), PoolError> {
    let mut info = checked(
        server,
        HTTP.get(endpoint(server, "info")?).bearer_auth(secret),
    )
    .await?;
    let info = body(&mut info)
        .await
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .ok_or_else(|| unreachable(server, "无法读取服务器信息"))?;
    if info["capabilities"]["kernelPool"] != true {
        return Err(PoolError::disabled(&server.name));
    }
    Ok(())
}

/// 照 serverId 找到目標，與 [`target`] 相同；只有訪問凭据的舊條目先換成那台另發的裝置（同一台同時只換一次，
/// 見 `servers::device`），換好後清單變了，登記照原流程補上。那台沒開共享文件夹時不換，照實回「未开启」。
async fn device_target(state: &AppState, id: &str) -> Result<(Server, String), PoolError> {
    match target(state, id) {
        Err(error) if error.code == "device_required" => {}
        other => return other,
    }
    let (server, token) = servers::pool_server(state, id).ok_or_else(peers::device_required)?;
    offers_pool(&server, &token).await?;
    servers::device::ensure_device(state, id)
        .await
        .map_err(|failure| upgrade_error(&server, failure))?;
    target(state, id)
}

/// 換不成裝置時回給頁面與 helper 的錯誤：暫時的照連不上、登入失效處理，其餘仍是 `device_required`，寫明原因。
pub(super) fn upgrade_error(server: &Server, failure: servers::device::Failure) -> PoolError {
    use servers::device::Failure;
    let name = &server.name;
    match failure {
        Failure::Unreachable(reason) => unreachable(server, &reason),
        Failure::Unauthorized => remote_error(server, StatusCode::UNAUTHORIZED, None),
        Failure::Outdated => peers::device_required_because(format!(
            "「{name}」的版本过旧，无法自动完成配对；请升级「{name}」，或在「设置 → 服务器」中用配对码重新添加后再使用共享文件夹"
        )),
        Failure::Refused(reason) => peers::device_required_because(format!(
            "无法与「{name}」自动完成配对（{reason}），请在「设置 → 服务器」中用配对码重新添加后再使用共享文件夹"
        )),
    }
}

async fn register(state: &AppState, server: &Server, secret: &str) -> Result<(), PoolError> {
    let device = server.device.as_ref().ok_or_else(peers::device_required)?;
    let slot = state
        .pool_registrations
        .0
        .lock()
        .unwrap()
        .entry(server.id.clone())
        .or_default()
        .clone();
    let mut registered = slot.lock().await;
    if registered.as_ref() == Some(device) {
        return Ok(());
    }
    offers_pool(server, secret).await?;
    let registration = Registration {
        backend_id: state
            .store
            .backend_id()
            .map_err(|_| PoolError::internal("无法读取本机标识"))?,
        name: super::local_name(state),
        version: crate::VERSION.into(),
    };
    checked(
        server,
        HTTP.post(endpoint(server, "pool/peer")?)
            .bearer_auth(secret)
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .body(
                serde_json::to_vec(&registration)
                    .map_err(|_| PoolError::internal("无法生成登记信息"))?,
            ),
    )
    .await?;
    *registered = Some(device.clone());
    Ok(())
}

pub(super) async fn available(
    state: &Arc<AppState>,
    id: &str,
) -> Result<Vec<Available>, PoolError> {
    use super::flows::{Flows, Side};
    let flow = Flows::enter(state, Side::Outgoing { server: id.into() })?;
    tokio::select! {
        biased;
        reason = flow.cancelled() => Err(PoolError::new(StatusCode::SERVICE_UNAVAILABLE, "server_disconnected", reason)),
        result = async {
            if let Some(session) = super::reverse::resolve_owner(state, id) {
                return super::reverse::rpc_available(&session).await;
            }
            if let Some(owner_name) = super::reverse::offline_owner_name(state, id) {
                return Err(PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!("无法连接「{owner_name}」：来源内核当前不在线"),
                ));
            }
            fetch_available(state, id).await
        } => result,
    }
}

async fn fetch_available(state: &AppState, id: &str) -> Result<Vec<Available>, PoolError> {
    let (server, secret) = device_target(state, id).await?;
    register(state, &server, &secret).await?;
    let mut response = checked(
        &server,
        HTTP.get(endpoint(&server, "pool/available")?)
            .bearer_auth(&secret),
    )
    .await?;
    #[derive(serde::Deserialize)]
    struct Listing {
        shares: Vec<Available>,
    }
    let listing = body(&mut response)
        .await
        .and_then(|bytes| serde_json::from_slice::<Listing>(&bytes).ok())
        .ok_or_else(|| unreachable(&server, "无法读取共享文件夹清单"))?;
    Ok(listing.shares)
}

/// A 回的背景檢查（`GET /pool/shares/{id}/check`）；`Unsupported` 是 A 的版本太舊、沒有這個接口。
#[cfg(any(unix, windows))]
pub(super) enum Probe {
    Known {
        source: super::frame::BranchInfo,
        branches: bool,
        head: Option<String>,
        /// None：A 回「不確定」（目錄正被使用，或掃描期間檔案一直在變）。
        changed: Option<bool>,
    },
    Unsupported,
}

/// 背景檢查要掃描整個共享資料夾，比一般查詢給更長的時限；測試可透過環境變數縮短以驗證逾時退回。
#[cfg(any(unix, windows))]
fn probe_timeout() -> Duration {
    let ms = std::env::var("TAP_CODE_POOL_PROBE_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(30_000)
        .clamp(50, 120_000);
    Duration::from_millis(ms)
}

#[cfg(any(unix, windows))]
pub(super) async fn probe(
    state: &Arc<AppState>,
    id: &str,
    folder: &str,
) -> Result<Probe, PoolError> {
    use super::flows::{Flows, Side};
    if !super::frame::valid_id(folder) {
        return Err(PoolError::not_shared());
    }
    let flow = Flows::enter(state, Side::Outgoing { server: id.into() })?;
    tokio::select! {
        biased;
        reason = flow.cancelled() => Err(PoolError::new(StatusCode::SERVICE_UNAVAILABLE, "server_disconnected", reason)),
        result = async {
            if let Some(session) = super::reverse::resolve_owner(state, id) {
                return super::reverse::rpc_probe(&session, folder).await;
            }
            if let Some(owner_name) = super::reverse::offline_owner_name(state, id) {
                return Err(PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!("无法连接「{owner_name}」：来源内核当前不在线"),
                ));
            }
            fetch_probe(state, id, folder).await
        } => result,
    }
}

#[cfg(any(unix, windows))]
async fn fetch_probe(state: &AppState, id: &str, folder: &str) -> Result<Probe, PoolError> {
    use serde_json::Value;
    let (server, secret) = device_target(state, id).await?;
    let mut response = HTTP
        .get(endpoint(&server, &format!("pool/shares/{folder}/check"))?)
        .query(&super::shares::CheckQuery { branches: true })
        .bearer_auth(&secret)
        .timeout(probe_timeout())
        .send()
        .await
        .map_err(|error| {
            unreachable(
                &server,
                if error.is_timeout() {
                    "连接超时"
                } else {
                    "无法建立连接"
                },
            )
        })?;
    let status = response.status();
    let value = body(&mut response)
        .await
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    if status.is_success() {
        // 兩個鍵都要在：舊版 A 若回了別的內容，當成沒有這個接口。
        let known = value.as_ref().and_then(|value| {
            let head = match value.get("head")? {
                Value::Null => None,
                Value::String(oid) if super::frame::valid_oid(oid) => Some(oid.clone()),
                _ => return None,
            };
            let changed = match value.get("changed")? {
                Value::Null => None,
                Value::Bool(changed) => Some(*changed),
                _ => return None,
            };
            Some(Probe::Known {
                head,
                changed,
                source: serde_json::from_value(value.clone()).ok()?,
                branches: value["branches"].as_bool().unwrap_or(false),
            })
        });
        return Ok(known.unwrap_or(Probe::Unsupported));
    }
    let code = value.as_ref().and_then(|value| value["code"].as_str());
    // 舊版 A 沒有這條路由：回不帶核心池錯誤碼的 404。共享不在或未開啟時照常是錯誤。
    if matches!(
        status,
        StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED
    ) && !matches!(code, Some("not_shared" | "disabled"))
    {
        return Ok(Probe::Unsupported);
    }
    if status == StatusCode::CONFLICT && code == Some(super::frame::codes::UNSUPPORTED_VERSION) {
        let clean = value
            .as_ref()
            .and_then(|value| value["error"].as_str())
            .map(|msg| {
                msg.chars()
                    .filter(|c| !c.is_control())
                    .take(300)
                    .collect::<String>()
            })
            .filter(|msg| !msg.trim().is_empty())
            .unwrap_or_else(|| "对方的版本不支持此共享协议，请先更新".to_string());
        return Err(PoolError::conflict(
            super::frame::codes::UNSUPPORTED_VERSION,
            clean,
        ));
    }
    Err(remote_error(&server, status, code))
}

#[cfg(any(unix, windows))]
pub(super) async fn push_status(
    state: &AppState,
    id: &str,
    folder: &str,
    stream: &str,
) -> Result<super::pushes::RemoteResult, PoolError> {
    if !super::frame::valid_id(folder) || !super::frame::valid_id(stream) {
        return Err(PoolError::not_shared());
    }
    if let Some(session) = super::reverse::resolve_owner(state, id) {
        return super::reverse::rpc_push_status(&session, folder, stream).await;
    }
    if let Some(owner_name) = super::reverse::offline_owner_name(state, id) {
        return Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("无法连接「{owner_name}」：来源内核当前不在线"),
        ));
    }
    let (server, secret) = device_target(state, id).await?;
    let mut response = checked(
        &server,
        HTTP.get(endpoint(&server, &format!("pool/shares/{folder}/status"))?)
            .query(&[("stream", stream)])
            .bearer_auth(&secret),
    )
    .await?;
    let mut outcome: super::pushes::RemoteResult = body(&mut response)
        .await
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .ok_or_else(|| unreachable(&server, "无法读取推送结果"))?;
    outcome.redact(&secret);
    Ok(outcome)
}

/// 登記失敗後第一次重試的間隔；之後每次加倍，最多 [`RETRY_MAX`]。
#[cfg(any(unix, windows))]
const RETRY_FIRST: Duration = Duration::from_secs(60);
#[cfg(any(unix, windows))]
const RETRY_MAX: Duration = Duration::from_secs(3600);

/// 這種失敗等伺服器清單變了再試，不排計時：對方未開啟或版本太舊（升級後重新連上、讀到新的伺服器資訊時清單會變）、
/// 登入失效、斷開或已移除。
#[cfg(any(unix, windows))]
fn waits_for_change(error: &PoolError) -> bool {
    matches!(
        error.code,
        "disabled"
            | "server_unauthorized"
            | "server_disconnected"
            | "server_unknown"
            | "device_required"
    )
}

// 不改配對流程：伺服器清單變了（配對入庫、連接或斷開、狀態變化、讀到新的伺服器資訊）才登記，沒有每秒的輪詢；
// 已登記的直接略過。只有暫時的失敗（連不上、對方忙）才排重試，間隔加倍。第一次查清單或開流也會先等登記。
#[cfg(any(unix, windows))]
async fn register_known(state: Arc<AppState>) {
    use futures_util::StreamExt;
    use tokio::time::Instant;
    let mut shutdown = state.shutdown.subscribe();
    let mut changes = state.servers.subscribe();
    let mut revision = None;
    let mut retry: Option<Instant> = None;
    let mut backoff = RETRY_FIRST;
    let mut work = tokio::task::JoinSet::new();
    loop {
        let current = state.servers.revision();
        let due = retry.is_some_and(|at| Instant::now() >= at);
        if work.is_empty() && (revision != Some(current) || due) {
            revision = Some(current);
            retry = None;
            let servers = state
                .store
                .servers()
                .unwrap_or_default()
                .into_iter()
                .filter_map(|raw| serde_json::from_str::<Server>(&raw).ok())
                .collect::<Vec<_>>();
            state
                .pool_registrations
                .0
                .lock()
                .unwrap()
                .retain(|id, _| servers.iter().any(|s| s.id == *id));
            let state = Arc::clone(&state);
            work.spawn(async move {
                // 只有訪問凭据的舊條目也在這裡先換成裝置（見 device_target）。
                futures_util::stream::iter(
                    servers.into_iter().filter(|server| !server.disconnected),
                )
                .map(|server| {
                    let state = &state;
                    async move {
                        // 不碰「近期打开」計時，也不喚醒頁面通知連線。
                        use super::flows::{Flows, Side};
                        let Ok(flow) = Flows::enter(
                            state,
                            Side::Outgoing {
                                server: server.id.clone(),
                            },
                        ) else {
                            return false;
                        };
                        let work = async {
                            let (server, secret) = device_target(state, &server.id).await?;
                            register(state, &server, &secret).await
                        };
                        tokio::select! {
                            biased;
                            _ = flow.cancelled() => false,
                            result = work => result.is_err_and(|error| !waits_for_change(&error)),
                        }
                    }
                })
                .buffer_unordered(4)
                // 每一台都要做完，不在第一個失敗時停下。
                .fold(false, |any, transient| async move { any || transient })
                .await
            });
        }
        tokio::select! {
            _ = shutdown.wait_for(|value| *value) => break,
            done = work.join_next(), if !work.is_empty() => {
                if matches!(done, Some(Ok(true))) {
                    retry = Some(Instant::now() + backoff);
                    backoff = (backoff * 2).min(RETRY_MAX);
                } else {
                    backoff = RETRY_FIRST;
                }
            },
            _ = changes.changed() => {},
            _ = tokio::time::sleep_until(retry.unwrap_or_else(Instant::now)), if retry.is_some() && work.is_empty() => {},
        }
    }
}

/// 開關開著時由 serve 啟動：與有沒有共享無關（對方要先看得到這台，才能把資料夾共享給它）。
#[cfg(any(unix, windows))]
pub(super) fn spawn_registration(state: Arc<AppState>) {
    tokio::spawn(register_known(state));
}

#[cfg(any(unix, windows))]
mod relay;

#[cfg(any(unix, windows))]
pub(super) fn start(
    state: Arc<AppState>,
    data: &std::path::Path,
) -> std::io::Result<tokio::task::JoinHandle<()>> {
    let listener = relay::bind(data)?;
    Ok(tokio::spawn(relay::listen(state, listener)))
}
