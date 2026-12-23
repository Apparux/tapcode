//! A 端的登記與共享對象核對。裝置 ID 來自已驗證的憑據，不採信 OPEN 的 via。

use super::{frame, shares, PoolError};
use crate::{
    storage::{now, Credential},
    AppState,
};
use axum::http::{HeaderMap, StatusCode};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Registration {
    pub backend_id: String,
    pub name: String,
    pub version: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Peer {
    pub backend_id: String,
    pub name: String,
    pub version: String,
    pub seen_at: u64,
    pub device_valid: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub server_id: Option<String>,
    pub reverse_capable: bool,
    pub connected: bool,
}

/// 授權給 B 的共享清單項目（直連 `GET /pool/available`、反向通道初始 `Hello`、增量 `Catalog` 與 `RpcData::Available` 共用）。
///
/// `source` 帶資料庫中記錄的 `branch` 與 `versioned`；`syncState` 不為清單另外觀測來源目錄，維持 `Unknown` 並於序列化時省略，
/// B 以 `/check` 為準。
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Available {
    #[serde(flatten)]
    pub source: crate::pool::frame::BranchInfo,
    pub(super) id: String,
    pub(super) name: String,
    pub(super) state: String,
    pub(super) epoch: u64,
    pub(super) head: Option<String>,
}

fn db_error(_: rusqlite::Error) -> PoolError {
    PoolError::internal("无法访问共享登记记录")
}

pub(super) fn device_required() -> PoolError {
    device_required_because("请用配对码添加此执行内核后再使用共享文件夹")
}

/// 同一種錯誤，寫明原因（B 未能把訪問凭据自動換成裝置時，見 `proxy::device_target`）。
pub(super) fn device_required_because(message: impl Into<String>) -> PoolError {
    PoolError::new(StatusCode::FORBIDDEN, "device_required", message)
}

pub(super) fn direct_device(
    state: &AppState,
    credential: &Credential,
    headers: &HeaderMap,
) -> Result<(), PoolError> {
    // 現有 Core 配對也用「… 上的 Tap-Code」命名。舊式頁面中轉帶的是瀏覽器的 UA；新版 Core 直連帶其版本。
    // UA 不授權：仍須 Bearer 驗證、有裝置與登記；任何明示中轉標頭一律拒絕。
    let core = headers
        .get(axum::http::header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Tap-Code/"))
        .is_some_and(|version| !version.is_empty() && !version.chars().any(char::is_whitespace));
    if crate::memory_guard::api::relayed(headers)
        || (!core && crate::servers::legacy_relay_credential(&state.store, credential))
    {
        return Err(PoolError::relayed());
    }
    if !credential.device {
        return Err(device_required());
    }
    if !state.store.credential_exists(&credential.id) {
        return Err(PoolError::unauthorized());
    }
    Ok(())
}

pub(super) fn register(
    state: &AppState,
    credential: &Credential,
    input: Registration,
) -> Result<(), PoolError> {
    let name = input.name.trim();
    let version = input.version.trim();
    if !frame::valid_id(&input.backend_id)
        || state.store.backend_id().ok().as_ref() == Some(&input.backend_id)
        || name.is_empty()
        || name.chars().count() > 120
        || version.len() > 100
        || name.chars().chain(version.chars()).any(char::is_control)
    {
        return Err(PoolError::bad("invalid_request", "执行内核登记信息有误"));
    }

    let mut conn = state.store.0.lock().unwrap();
    let tx = conn.transaction().map_err(db_error)?;
    // 登記與撤銷共用資料庫鎖：不讓剛撤銷的裝置蓋掉原登記。
    let at = now();
    let valid: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM devices d JOIN tokens t ON t.id=d.token_id
          WHERE d.id=?1 AND (t.expires_at IS NULL OR t.expires_at>?2))",
            params![credential.id, at],
            |row| row.get(0),
        )
        .map_err(db_error)?;
    if !valid {
        return Err(PoolError::unauthorized());
    }
    let bound: Option<String> = tx
        .query_row(
            "SELECT backend_id FROM pool_peers WHERE device_id=?1",
            [&credential.id],
            |r| r.get(0),
        )
        .optional()
        .map_err(db_error)?;
    if bound.is_some_and(|id| id != input.backend_id) {
        return Err(PoolError::conflict(
            "invalid_request",
            "此设备已用于登记另一执行内核",
        ));
    }
    let old: Option<String> = tx
        .query_row(
            "SELECT device_id FROM pool_peers WHERE backend_id=?1",
            [&input.backend_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(db_error)?;
    tx.execute(
        "INSERT INTO pool_peers (backend_id,device_id,name,version,registered_at,seen_at) VALUES (?1,?2,?3,?4,?5,?5)
         ON CONFLICT(backend_id) DO UPDATE SET device_id=excluded.device_id,name=excluded.name,version=excluded.version,seen_at=excluded.seen_at,
           registered_at=CASE WHEN pool_peers.device_id=excluded.device_id THEN pool_peers.registered_at ELSE excluded.registered_at END",
        params![input.backend_id, credential.id, name, version, at],
    ).map_err(db_error)?;
    tx.commit().map_err(db_error)?;
    if let Some(old) = old.filter(|old| old != &credential.id) {
        state.pool_flows.device(&old);
    }
    crate::log_info!(
        "已登记核心池：执行内核 {}，设备 {}",
        input.backend_id,
        credential.id
    );
    Ok(())
}

pub(super) fn backend(state: &AppState, credential: &Credential) -> Result<String, PoolError> {
    let conn = state.store.0.lock().unwrap();
    conn.query_row(
        "SELECT backend_id FROM pool_peers WHERE device_id=?1",
        [&credential.id],
        |r| r.get(0),
    )
    .optional()
    .map_err(db_error)?
    .ok_or_else(PoolError::not_shared)
}

/// 這個憑據是否登記給另一台執行內核。裝置名稱可以修改，所以不照名稱判斷。
pub(super) fn is_peer(state: &AppState, credential: &Credential) -> Result<bool, PoolError> {
    let conn = state.store.0.lock().unwrap();
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM pool_peers WHERE device_id=?1)",
        [&credential.id],
        |r| r.get(0),
    )
    .map_err(db_error)
}

pub(super) fn authorize_folder(
    state: &AppState,
    credential: &Credential,
    backend: &str,
    folder: &str,
) -> Result<(), PoolError> {
    if !state.store.credential_exists(&credential.id) {
        return Err(PoolError::unauthorized());
    }
    let conn = state.store.0.lock().unwrap();
    let allowed: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pool_peers p JOIN pool_grants g USING(backend_id)
         WHERE p.device_id=?1 AND p.backend_id=?2 AND g.share_id=?3)",
            params![credential.id, backend, folder],
            |r| r.get(0),
        )
        .map_err(db_error)?;
    if !allowed {
        return Err(PoolError::not_shared());
    }
    conn.execute(
        "UPDATE pool_peers SET seen_at=?2 WHERE device_id=?1",
        params![credential.id, now()],
    )
    .map_err(db_error)?;
    Ok(())
}

pub(super) fn available(
    state: &AppState,
    credential: &Credential,
) -> Result<Vec<Available>, PoolError> {
    let conn = state.store.0.lock().unwrap();
    if conn
        .execute(
            "UPDATE pool_peers SET seen_at=?2 WHERE device_id=?1",
            params![credential.id, now()],
        )
        .map_err(db_error)?
        == 0
    {
        return Err(PoolError::not_shared());
    }
    let mut query = conn.prepare("SELECT s.id,s.name,s.state,s.epoch,s.head,s.branch,s.versioned FROM pool_peers p
        JOIN pool_grants g USING(backend_id) JOIN pool_shares s ON s.id=g.share_id WHERE p.device_id=?1 ORDER BY s.created_at,s.id").map_err(db_error)?;
    let rows = query
        .query_map([&credential.id], |r| {
            Ok(Available {
                source: super::frame::BranchInfo {
                    branch: r.get(5)?,
                    versioned: r.get(6)?,
                    ..Default::default()
                },
                id: r.get(0)?,
                name: r.get(1)?,
                state: r.get(2)?,
                epoch: r.get(3)?,
                head: r.get(4)?,
            })
        })
        .map_err(db_error)?;
    let mut list: Vec<Available> = rows.collect::<Result<_, _>>().map_err(db_error)?;
    drop(query);
    drop(conn);
    show_blocked(state, &mut list, true);
    Ok(list)
}

/// 直連與反向通道的清單共用：封鎖以磁碟上的標記為準；只是在等來源切換回去、而來源已經回去的，回封鎖前的狀態。
/// 要知道來源回去了沒有，得讀來源磁碟並執行 Git，沒有時限：只有對方主動查詢（`observe`）才做，呼叫者要在阻塞
/// 執行緒上，並先放開資料庫。
fn show_blocked(state: &AppState, list: &mut [Available], observe: bool) {
    #[cfg(any(unix, windows))]
    if let Ok(data) = shares::data_dir(&state.store) {
        for item in list {
            let paths = super::shadow::SharePaths::for_share(&data, &item.id);
            if item.state == "blocked" || super::recover::has_block_marker(&paths) {
                item.state = if observe {
                    super::recover::state_for_peers(state, &item.id, &paths).into()
                } else {
                    "blocked".into()
                };
            }
        }
    }
    #[cfg(not(any(unix, windows)))]
    let _ = (state, list, observe);
}

pub(super) fn authorize_grant(
    state: &AppState,
    backend: &str,
    folder: &str,
) -> Result<(), PoolError> {
    let conn = state.store.0.lock().unwrap();
    let allowed: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pool_grants WHERE backend_id=?1 AND share_id=?2)",
            params![backend, folder],
            |r| r.get(0),
        )
        .map_err(db_error)?;
    if !allowed {
        return Err(PoolError::not_shared());
    }
    Ok(())
}

/// 反向通道主動推送的清單（握手與每次變動）。在連線迴圈裡產生，不觀測來源：來源在沒有回應的磁碟上時，觀測會拖住
/// 同一條連線的心跳與世代確認。等待切換的寫回因此一律顯示封鎖；對方更新或推送之前都會重新查詢，那時才觀測。
pub(super) fn available_for_backend(
    state: &AppState,
    backend: &str,
) -> Result<Vec<Available>, PoolError> {
    let mut list = granted_to(state, backend)?;
    show_blocked(state, &mut list, false);
    Ok(list)
}

/// 對方經反向通道主動查詢的清單，會觀測封鎖中的來源。
pub(super) fn observed_for_backend(
    state: &AppState,
    backend: &str,
) -> Result<Vec<Available>, PoolError> {
    let mut list = granted_to(state, backend)?;
    show_blocked(state, &mut list, true);
    Ok(list)
}

fn granted_to(state: &AppState, backend: &str) -> Result<Vec<Available>, PoolError> {
    let conn = state.store.0.lock().unwrap();
    let mut query = conn
        .prepare(
            "SELECT s.id,s.name,s.state,s.epoch,s.head,s.branch,s.versioned
             FROM pool_grants g
             JOIN pool_shares s ON s.id=g.share_id
             WHERE g.backend_id=?1
             ORDER BY s.created_at,s.id",
        )
        .map_err(db_error)?;
    let rows = query
        .query_map([backend], |r| {
            Ok(Available {
                source: super::frame::BranchInfo {
                    branch: r.get(5)?,
                    versioned: r.get(6)?,
                    ..Default::default()
                },
                id: r.get(0)?,
                name: r.get(1)?,
                state: r.get(2)?,
                epoch: r.get(3)?,
                head: r.get(4)?,
            })
        })
        .map_err(db_error)?;
    rows.collect::<Result<_, _>>().map_err(db_error)
}

pub(super) fn list(state: &AppState) -> Result<Vec<Peer>, PoolError> {
    let registered: Vec<(String, String, String, u64, bool)> = {
        let conn = state.store.0.lock().unwrap();
        let mut query = conn
            .prepare(
                "SELECT p.backend_id,p.name,p.version,p.seen_at,
                 EXISTS(SELECT 1 FROM devices d JOIN tokens t ON t.id=d.token_id WHERE d.id=p.device_id AND (t.expires_at IS NULL OR t.expires_at>?1))
                 FROM pool_peers p ORDER BY p.seen_at DESC,p.backend_id",
            )
            .map_err(db_error)?;
        let rows = query
            .query_map([now()], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })
            .map_err(db_error)?;
        rows.collect::<Result<_, _>>().map_err(db_error)?
    };

    let mut candidates = crate::servers::pool_candidates(state);
    candidates.sort_by(|a, b| {
        b.created_at
            .cmp(&a.created_at)
            .then_with(|| a.id.cmp(&b.id))
    });
    let mut registered_by_backend: std::collections::HashMap<String, (String, String, u64, bool)> =
        std::collections::HashMap::new();
    let mut registered_order: Vec<String> = Vec::new();
    for (backend_id, name, version, seen_at, device_valid) in registered {
        registered_order.push(backend_id.clone());
        registered_by_backend.insert(backend_id, (name, version, seen_at, device_valid));
    }

    // 優先列出本機主動外連的遠端內核（`servers` 表，`server_id: Some(...)`），其後才附加僅透過舊版 B -> A 被動連入的記錄。
    let mut out = Vec::new();
    for server in candidates {
        let unauthorized = state.servers.is_unauthorized(&server.id);
        if let Some(backend_id) = server.backend_id.filter(|id| !id.is_empty()) {
            if let Some((_, reg_ver, seen_at, reg_valid)) =
                registered_by_backend.remove(&backend_id)
            {
                out.push(Peer {
                    backend_id,
                    name: server.name,
                    version: server.version.unwrap_or(reg_ver),
                    seen_at: seen_at.max(server.created_at),
                    device_valid: !unauthorized || reg_valid,
                    server_id: Some(server.id),
                    reverse_capable: server.kernel_pool_reverse.unwrap_or(false),
                    connected: !server.disconnected,
                });
            } else {
                out.push(Peer {
                    backend_id,
                    name: server.name,
                    version: server.version.unwrap_or_default(),
                    seen_at: server.created_at,
                    device_valid: !unauthorized,
                    server_id: Some(server.id),
                    reverse_capable: server.kernel_pool_reverse.unwrap_or(false),
                    connected: !server.disconnected,
                });
            }
        } else {
            // 升級前已添加但目前暫時離線、尚未補讀到 backendId 的本機外連伺服器：仍保留在清單中標示外連身份。
            out.push(Peer {
                backend_id: String::new(),
                name: server.name,
                version: server.version.unwrap_or_default(),
                seen_at: server.created_at,
                device_valid: !unauthorized,
                server_id: Some(server.id),
                reverse_capable: server.kernel_pool_reverse.unwrap_or(false),
                connected: false,
            });
        }
    }

    for backend_id in registered_order {
        let Some((name, version, seen_at, device_valid)) =
            registered_by_backend.remove(&backend_id)
        else {
            continue;
        };
        out.push(Peer {
            backend_id,
            name,
            version,
            seen_at,
            device_valid,
            server_id: None,
            reverse_capable: false,
            connected: device_valid,
        });
    }
    Ok(out)
}

pub(super) fn remove(state: &AppState, backend: &str) -> Result<(), PoolError> {
    let mut conn = state.store.0.lock().unwrap();
    let tx = conn.transaction().map_err(db_error)?;
    if tx
        .execute("DELETE FROM pool_peers WHERE backend_id=?1", [backend])
        .map_err(db_error)?
        == 0
    {
        return Err(PoolError::not_shared());
    }
    tx.execute("DELETE FROM pool_grants WHERE backend_id=?1", [backend])
        .map_err(db_error)?;
    tx.commit().map_err(db_error)?;
    state.pool_flows.peer(backend);
    super::reverse_notify_catalog(state, Some(backend));
    crate::log_info!("已移除核心池登记：执行内核 {}", backend);
    Ok(())
}

pub(super) fn peer_name(state: &AppState, server_id: Option<&str>, backend: &str) -> String {
    if let Some(sid) = server_id {
        if let Some((server, _)) = crate::servers::pool_server(state, sid) {
            let trimmed = server.name.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    if let Ok(Some(name)) = state
        .store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT name FROM pool_peers WHERE backend_id=?1",
            [backend],
            |r| r.get::<_, String>(0),
        )
        .optional()
    {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if let Some(name) = crate::servers::pool_candidates(state)
        .into_iter()
        .find(|s| s.backend_id.as_deref() == Some(backend))
        .map(|s| s.name)
    {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    backend.to_string()
}

pub(super) fn check_share(state: &AppState, folder: &str) -> Result<(), PoolError> {
    let share = shares::load_share(&state.store, folder)?.ok_or_else(PoolError::not_shared)?;
    #[cfg(any(unix, windows))]
    if let Ok(data) = shares::data_dir(&state.store) {
        if super::recover::has_block_marker(&super::shadow::SharePaths::for_share(&data, &share.id))
        {
            return Err(PoolError::blocked(&super::local_name(state)));
        }
    }
    shares::ensure_allows_snapshot(&share, &super::local_name(state))
}
