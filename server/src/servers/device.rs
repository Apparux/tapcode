//! 用訪問凭据添加的伺服器換成獨立的裝置。
//!
//! 那台只把共享文件夹給配對來的裝置：一台裝置對應一台執行內核，可以單獨撤銷；訪問凭据可能同時貼在好幾個地方。
//! 持有訪問凭据的一方本來就能在那台開配對、認領、核准、領取（`pairing.rs`），核准時那台另建一個 token 與其下
//! 一台裝置，跟原本的訪問凭据無關。這裡替使用者走完這四步，認領的名稱、User-Agent 與鑰匙照配對碼添加的流程
//! （`super::start`），那台看到的裝置與配對碼加的一樣。換到的裝置不比訪問凭据活得久（見 [`lifetime`]）。
//!
//! 兩個時機：用訪問凭据添加、重新連接之後（`after_token`），以及核心池用到只有訪問凭据的舊條目時
//! （`ensure_device`）。同一台同時只換一次；換不成時照舊用訪問凭据，添加本身不失敗。憑據只出現在請求的
//! 標頭與內容，不寫進日誌、錯誤訊息、環境變數或命令列。

use super::{device_name, hex, lookup, read_json, reason, revoke, stored, Server};
use crate::AppState;
use axum::http::{header, StatusCode};
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::time::Instant;

/// 每一步最多等多久（與配對碼添加的認領相同）。
const STEP: Duration = Duration::from_secs(15);
/// 不是暫時的失敗（版本太舊、被拒絕）：那台的版本沒變時，這段時間內不再試。
const RETRY_AFTER: Duration = Duration::from_secs(10 * 60);
/// 那台給的錯誤訊息最多留幾個字。
const REASON_LIMIT: usize = 120;
/// 一天（毫秒）：核准配對的有效期以天為單位（`validDays`，1–3650）。
const DAY_MS: u64 = 24 * 60 * 60 * 1000;
/// 算剩下的天數前先扣掉的餘裕，兩台的時鐘差一點也不會讓換到的裝置比訪問凭据晚到期。
const CLOCK_MARGIN_MS: u64 = 60 * 60 * 1000;

/// 換不成的原因。
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Failure {
    /// 那台沒有配對接口（版本太舊）。
    Outdated,
    /// 那台拒絕了（配對太多、配對已過期…）：那台給的訊息。
    Refused(String),
    /// 連不上、逾時、回應讀不懂：暫時的，下次用到時再試。
    Unreachable(String),
    /// 訪問凭据無效或已被撤銷。
    Unauthorized,
}

impl Failure {
    /// 給日誌看的原因（不含憑據）。
    pub(crate) fn reason(&self) -> String {
        match self {
            Failure::Outdated => "对方版本过旧，不支持配对".into(),
            Failure::Refused(reason) | Failure::Unreachable(reason) => reason.clone(),
            Failure::Unauthorized => "访问凭据无效或已被撤销".into(),
        }
    }

    fn lasting(&self) -> bool {
        !matches!(self, Failure::Unreachable(_))
    }
}

struct Declined {
    version: Option<String>,
    at: Instant,
    failure: Failure,
}

/// 換裝置的進行狀況（`Servers` 的一部分）。
#[derive(Default)]
pub(crate) struct Upgrades {
    /// 每台一把鎖：同一台同時只換一次，後到的等前一個做完再看還要不要換。
    turns: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    /// 不是暫時的失敗：那台的版本沒變、[`RETRY_AFTER`] 內不再試，避免每次查詢都在那台開一次配對。
    declined: Mutex<HashMap<String, Declined>>,
}

impl Upgrades {
    pub(super) async fn turn(&self, id: &str) -> tokio::sync::OwnedMutexGuard<()> {
        let turn = Arc::clone(
            self.turns
                .lock()
                .unwrap()
                .entry(id.to_string())
                .or_default(),
        );
        turn.lock_owned().await
    }

    fn declined(&self, server: &Server) -> Option<Failure> {
        let declined = self.declined.lock().unwrap();
        let entry = declined.get(&server.id)?;
        (entry.version == server.version && entry.at.elapsed() < RETRY_AFTER)
            .then(|| entry.failure.clone())
    }

    fn remember(&self, server: &Server, failure: &Failure) {
        let mut declined = self.declined.lock().unwrap();
        if failure.lasting() {
            declined.insert(
                server.id.clone(),
                Declined {
                    version: server.version.clone(),
                    at: Instant::now(),
                    failure: failure.clone(),
                },
            );
        } else {
            declined.remove(&server.id);
        }
    }

    pub(super) fn forget(&self, id: &str) {
        self.declined.lock().unwrap().remove(id);
    }
}

fn warn(server: &Server, failure: &Failure) {
    crate::log_warn!(
        "未能将服务器「{}」的访问凭据换成设备凭据（{}），继续使用访问凭据",
        server.name,
        failure.reason()
    );
}

/// 剛用訪問凭据存好的一台（添加或重新連接，呼叫端已拿著 [`Upgrades::turn`]）：換成獨立的裝置。換不成時記一則
/// 警告，照舊用訪問凭据。
pub(super) async fn after_token(state: &AppState, server: Server, token: &str) -> Server {
    // 換了新的訪問凭据：之前記著的失敗不算。
    state.servers.upgrades.forget(&server.id);
    match upgrade(state, &server, token).await {
        Ok(next) => next,
        Err(failure) => {
            warn(&server, &failure);
            state.servers.upgrades.remember(&server, &failure);
            server
        }
    }
}

/// 核心池用到一台只有訪問凭据的舊條目：先換成裝置。找不到、已斷開或已經是裝置（別處剛換好）時什麼都不做，
/// 由呼叫端照原本的規則回錯誤。
pub(crate) async fn ensure_device(state: &AppState, id: &str) -> Result<(), Failure> {
    let _turn = state.servers.upgrades.turn(id).await;
    let Some((server, token)) = lookup(state, id) else {
        return Ok(());
    };
    if server.device.is_some() || server.disconnected {
        return Ok(());
    }
    if let Some(failure) = state.servers.upgrades.declined(&server) {
        return Err(failure);
    }
    match upgrade(state, &server, &token).await {
        Ok(_) => Ok(()),
        Err(failure) => {
            warn(&server, &failure);
            state.servers.upgrades.remember(&server, &failure);
            Err(failure)
        }
    }
}

async fn upgrade(state: &AppState, server: &Server, token: &str) -> Result<Server, Failure> {
    let (device, secret) = exchange(state, &server.url, token).await?;
    adopt(state, server, &device, &secret).await
}

/// 送一個請求：成功時傳回內容；那台的錯誤照狀態碼分類，只留它給的訊息。
async fn send(request: reqwest::RequestBuilder) -> Result<Value, Failure> {
    let response = request
        .timeout(STEP)
        .send()
        .await
        .map_err(|error| Failure::Unreachable(reason(&error)))?;
    let status = response.status();
    let body = read_json(response).await;
    if status.is_success() {
        return body.map_err(|_| Failure::Unreachable("无法读取服务器的回应".into()));
    }
    let message = body.ok().and_then(|body| {
        body["error"]
            .as_str()
            .map(|text| text.trim().chars().take(REASON_LIMIT).collect::<String>())
            .filter(|text| !text.is_empty())
    });
    Err(match status {
        StatusCode::UNAUTHORIZED => Failure::Unauthorized,
        StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED => Failure::Outdated,
        status if status.is_server_error() => {
            Failure::Unreachable(format!("服务器返回 {}", status.as_u16()))
        }
        status => {
            Failure::Refused(message.unwrap_or_else(|| format!("服务器返回 {}", status.as_u16())))
        }
    })
}

/// 換到的裝置有效幾天（`validDays`）：不能比原本的訪問凭据活得久。永久的照永久（None）；有期限的取剩下的整天數
/// （向下取整，最多早一天到期）；剩不到一天、讀不到期限時不換。
///
/// 期限只有 `GET /tokens` 有（這次用的那一把標著 `current`）：`/credential` 從來不帶期限。訪問凭据的期限、清單的
/// `expiresAt` 與核准時的 `validDays` 是同一次加的，有配對接口的發佈版本都有；讀不到時寧可不換，也不做出一台永久裝置。
fn lifetime(tokens: &Value, now: u64) -> Result<Option<u32>, Failure> {
    let unknown = || Failure::Refused("无法确认访问凭据的有效期".into());
    let current = tokens
        .as_array()
        .and_then(|list| list.iter().find(|token| token["current"] == true))
        .ok_or_else(unknown)?;
    let expires = match current.get("expiresAt").ok_or_else(unknown)? {
        Value::Null => return Ok(None),
        value => value.as_u64().ok_or_else(unknown)?,
    };
    let days = expires.saturating_sub(now).saturating_sub(CLOCK_MARGIN_MS) / DAY_MS;
    if days == 0 {
        return Err(Failure::Refused("访问凭据将在一天内过期".into()));
    }
    Ok(Some(days.min(3650) as u32))
}

/// 在那台開配對、認領、核准、領取，傳回新的裝置 ID 與裝置憑據。
async fn exchange(state: &AppState, url: &str, token: &str) -> Result<(String, String), Failure> {
    let client = &state.servers.client;
    // 先看訪問凭据還能用多久：換不成就不必在那台開配對。
    let tokens = send(client.get(format!("{url}api/v1/tokens")).bearer_auth(token)).await?;
    let days = lifetime(&tokens, crate::storage::now())?;
    let opened = send(
        client
            .post(format!("{url}api/v1/pairings"))
            .bearer_auth(token)
            .header(header::CONTENT_TYPE, "application/json")
            .body(json!({"by": device_name()}).to_string()),
    )
    .await?;
    let (Some(pairing), Some(code)) = (opened["id"].as_str(), opened["code"].as_str()) else {
        return Err(Failure::Refused("服务器返回的配对信息不完整".into()));
    };
    // 配對 ID 要放進網址：只收那台產生的十六進位。
    if pairing.is_empty() || !pairing.chars().all(|letter| letter.is_ascii_hexdigit()) {
        return Err(Failure::Refused("服务器返回的配对信息有误".into()));
    }
    let mut key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut key);
    let secret = hex(&key);
    let verifier: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
    let claimed = send(
        client
            .post(format!("{url}api/v1/pair/claim"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(
                json!({"code": code, "name": device_name(), "verifier": hex(&verifier)})
                    .to_string(),
            ),
    )
    .await;
    // 認領、核准沒成：取消這個配對，不佔那台的配對名額。
    if let Err(failure) = claimed {
        cancel(client, url, pairing, token).await;
        return Err(failure);
    }
    // 名稱留空：那台照認領的名稱（「… 上的 Tap-Code」），與配對碼添加時預設的一樣；有效期照訪問凭据剩下的。
    let approved = send(
        client
            .post(format!("{url}api/v1/pairings/{pairing}/approve"))
            .bearer_auth(token)
            .header(header::CONTENT_TYPE, "application/json")
            .body(json!({"name": "", "validDays": days}).to_string()),
    )
    .await;
    if let Err(failure) = approved {
        // 回應丟了的不取消：那台可能已經核准，取消會留下沒人用也不會被收回的裝置；核准了卻沒用上的，那台寬限期
        // 過後自己撤銷，沒核准的五分鐘後過期。
        if !matches!(failure, Failure::Unreachable(_)) {
            cancel(client, url, pairing, token).await;
        }
        return Err(failure);
    }
    let collected = send(
        client
            .post(format!("{url}api/v1/pair/collect"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(json!({"code": code, "secret": secret}).to_string()),
    )
    .await?;
    match (
        collected["state"].as_str(),
        collected["device"].as_str(),
        collected["token"].as_str(),
    ) {
        (Some("approved"), Some(device), Some(credential)) => {
            Ok((device.to_string(), credential.to_string()))
        }
        _ => Err(Failure::Refused("服务器返回的凭据不完整".into())),
    }
}

/// 取消在那台開的配對；連不上就算了（五分鐘後自己過期）。
async fn cancel(client: &reqwest::Client, url: &str, pairing: &str, token: &str) {
    let _ = client
        .delete(format!("{url}api/v1/pairings/{pairing}"))
        .bearer_auth(token)
        .timeout(Duration::from_secs(5))
        .send()
        .await;
}

/// 用新的裝置憑據再問一次 `/info`（那台照它算本機已經領走，見 `pairing.rs` 的 `seen`），確認是同一台，
/// 再存成裝置、換掉訪問凭据。沒存成時盡力撤銷剛領到的裝置。
async fn adopt(
    state: &AppState,
    server: &Server,
    device: &str,
    secret: &str,
) -> Result<Server, Failure> {
    let result = async {
        let info = send(
            state
                .servers
                .client
                .get(format!("{}api/v1/info", server.url))
                .bearer_auth(secret),
        )
        .await?;
        if server.backend_id.is_some() && info["backendId"].as_str() != server.backend_id.as_deref()
        {
            return Err(Failure::Refused("服务器标识不一致".into()));
        }
        // 照最新存的那一筆改（這段時間裡可能改了名稱、圖示或斷開了）。
        let latest = stored(state)
            .ok()
            .and_then(|list| list.into_iter().find(|item| item.id == server.id))
            .ok_or_else(|| Failure::Refused("该服务器已移除".into()))?;
        if latest.device.is_some() {
            // 別處（例如配對碼重新連接）已經換成裝置：留著那一把。
            return Ok((latest, false));
        }
        let mut next = latest;
        next.device = Some(device.to_string());
        next.learn(&info);
        let data = serde_json::to_string(&next)
            .map_err(|_| Failure::Refused("无法保存服务器信息".into()))?;
        let saved = state
            .store
            .replace_server(&next.id, &data, secret)
            .map_err(|_| Failure::Refused("无法保存服务器信息".into()))?;
        if !saved {
            return Err(Failure::Refused("该服务器已移除".into()));
        }
        Ok((next, true))
    }
    .await;
    match result {
        Ok((next, true)) => {
            state.servers.forget();
            state.servers.bump();
            crate::pool::reverse_notify(state);
            crate::log_info!("已将服务器「{}」的访问凭据换成独立的设备凭据", next.name);
            Ok(next)
        }
        Ok((next, false)) => {
            revoke(state, &server.url, device, secret).await;
            Ok(next)
        }
        Err(failure) => {
            revoke(state, &server.url, device, secret).await;
            Err(failure)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn server(version: Option<&str>) -> Server {
        Server {
            id: "a".into(),
            name: "A".into(),
            url: "http://127.0.0.1:1/".into(),
            host: None,
            version: version.map(str::to_string),
            backend_id: None,
            device: None,
            created_at: 0,
            disconnected: false,
            icon: None,
            os: None,
            arch: None,
            remote_name: None,
            remote_icon: None,
            kernel_pool: None,
            kernel_pool_reverse: None,
            relay_admin: None,
        }
    }

    #[tokio::test(start_paused = true)]
    async fn lasting_failures_wait_for_a_new_version_or_ten_minutes() {
        let upgrades = Upgrades::default();
        let old = server(Some("1.0"));
        upgrades.remember(&old, &Failure::Outdated);
        assert_eq!(upgrades.declined(&old), Some(Failure::Outdated));
        // 那台升級了：馬上再試。
        assert_eq!(upgrades.declined(&server(Some("1.1"))), None);
        tokio::time::advance(RETRY_AFTER - Duration::from_secs(1)).await;
        assert_eq!(upgrades.declined(&old), Some(Failure::Outdated));
        tokio::time::advance(Duration::from_secs(1)).await;
        assert_eq!(upgrades.declined(&old), None);
        // 暫時的失敗不記，也清掉之前記的；換了新的訪問凭据也清掉。
        upgrades.remember(&old, &Failure::Refused("配对太多".into()));
        upgrades.remember(&old, &Failure::Unreachable("连接超时".into()));
        assert_eq!(upgrades.declined(&old), None);
        upgrades.remember(&old, &Failure::Unauthorized);
        upgrades.forget(&old.id);
        assert_eq!(upgrades.declined(&old), None);
    }

    #[test]
    fn the_device_never_outlives_the_access_token() {
        let now = 1_000 * DAY_MS;
        let token = |expires: Value| json!([{"id":"x","current":false,"expiresAt":null},{"id":"t","current":true,"expiresAt":expires}]);
        assert_eq!(lifetime(&token(Value::Null), now), Ok(None));
        // 7 天的剛建好：6 天多一點，向下取 6 天。
        assert_eq!(
            lifetime(&token(json!(now + 7 * DAY_MS - 1)), now),
            Ok(Some(6))
        );
        assert_eq!(
            lifetime(&token(json!(now + 30 * DAY_MS + 2 * CLOCK_MARGIN_MS)), now),
            Ok(Some(30))
        );
        assert_eq!(
            lifetime(&token(json!(now + 20_000 * DAY_MS)), now),
            Ok(Some(3650))
        );
        let soon = Err(Failure::Refused("访问凭据将在一天内过期".into()));
        assert_eq!(lifetime(&token(json!(now + DAY_MS)), now), soon);
        assert_eq!(lifetime(&token(json!(now - 1)), now), soon);
        // 讀不到期限：不換。
        let unknown = Err(Failure::Refused("无法确认访问凭据的有效期".into()));
        assert_eq!(lifetime(&json!([{"id":"t","current":true}]), now), unknown);
        assert_eq!(
            lifetime(&json!([{"id":"t","expiresAt":null}]), now),
            unknown
        );
        assert_eq!(lifetime(&json!({"error":"x"}), now), unknown);
        assert_eq!(lifetime(&token(json!("明天")), now), unknown);
    }

    #[tokio::test]
    async fn one_upgrade_at_a_time_per_server() {
        let upgrades = Arc::new(Upgrades::default());
        let first = upgrades.turn("a").await;
        // 另一台不受影響。
        drop(upgrades.turn("b").await);
        let waiting = tokio::spawn({
            let upgrades = Arc::clone(&upgrades);
            async move { drop(upgrades.turn("a").await) }
        });
        tokio::task::yield_now().await;
        assert!(!waiting.is_finished());
        drop(first);
        tokio::time::timeout(Duration::from_secs(30), waiting)
            .await
            .unwrap()
            .unwrap();
    }
}
