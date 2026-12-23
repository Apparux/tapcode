use crate::AppState;
use axum::{
    extract::{Request, State},
    http::{header, HeaderMap, HeaderValue, StatusCode, Uri},
    middleware::Next,
    response::{IntoResponse, Response},
    Json,
};
use serde_json::json;
use std::sync::Arc;

pub fn browser_origin_allowed(state: &AppState, origin: &HeaderValue, headers: &HeaderMap) -> bool {
    let Ok(origin) = origin.to_str() else {
        return false;
    };
    if state.origins.iter().any(|allowed| allowed == origin) {
        return true;
    }
    // The reverse proxy preserves Host. Compare that authority, never an
    // untrusted Forwarded/X-Forwarded-Host header, to accept only same-origin UI.
    let Ok(uri) = origin.parse::<Uri>() else {
        return false;
    };
    matches!(uri.scheme_str(), Some("http" | "https"))
        && uri.authority().is_some_and(|authority| {
            // Uri parsing can discard a fragment. Compare the original authority
            // too: a browser Origin must not contain a path, query or fragment.
            origin
                .split_once("://")
                .is_some_and(|(_, raw_authority)| raw_authority == authority.as_str())
                && headers
                    .get(header::HOST)
                    .and_then(|host| host.to_str().ok())
                    .is_some_and(|host| authority.as_str().eq_ignore_ascii_case(host))
        })
}

pub fn origin_allowed(state: &AppState, headers: &HeaderMap) -> bool {
    headers
        .get(header::ORIGIN)
        .is_none_or(|origin| browser_origin_allowed(state, origin, headers))
}

/// 這次請求用的憑據 ID（裝置憑據或直接用的 token；`guard` 驗證通過後放進請求，例如推送訂閱
/// 要綁在憑據上：那台裝置登出或 token 被撤銷時一起刪除）。完整的憑據也放進請求（`Credential`）。
#[derive(Clone)]
pub struct TokenId(pub String);

/// 驗證請求的來源與憑據：通過時記下使用的時間與瀏覽器，傳回憑據；不通過時傳回要回給頁面的錯誤。
/// `guard` 與轉到其他伺服器的請求（servers.rs，自己驗證）共用。
pub fn check(
    state: &AppState,
    headers: &HeaderMap,
) -> Result<crate::storage::Credential, Response> {
    if !origin_allowed(state, headers) {
        return Err((
            StatusCode::FORBIDDEN,
            Json(json!({"error":"此网页来源未获后端允许，请检查 Origin 配置"})),
        )
            .into_response());
    }
    let token = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "));
    let Some(credential) = token.and_then(|token| state.store.authenticate(token)) else {
        return Err((
            StatusCode::UNAUTHORIZED,
            Json(json!({"error":"访问凭据无效或已被撤销"})),
        )
            .into_response());
    };
    // 設定裡的裝置與憑據清單顯示最近用過的時間與瀏覽器。
    let agent = headers
        .get(header::USER_AGENT)
        .and_then(|value| value.to_str().ok());
    state.store.touch(&credential, agent);
    // 掃碼配對發出去的憑據第一次用上：手機領走了（見 pairing.rs）。
    if credential.device {
        state.pairings.seen(&credential.id);
    }
    // 記下通過驗證請求的公開 HTTPS 來源，供 Bark 推播自動帶上 Tap-Code 圖示網址。
    state.push.channels.remember_headers(&state.store, headers);
    Ok(credential)
}

pub async fn guard(
    State(state): State<Arc<AppState>>,
    mut request: Request,
    next: Next,
) -> Response {
    let management = request
        .extensions()
        .get::<crate::discovery::admin::ManagementRequest>()
        .is_some();
    let credential = match check(&state, request.headers()) {
        Ok(credential) => credential,
        Err(response) => {
            if response.status() == StatusCode::FORBIDDEN
                && matches!(
                    request.uri().path().trim_start_matches("/api/v1"),
                    "/system/service/impact" | "/system/service/stop" | "/system/service/uninstall"
                )
            {
                return crate::update::lifecycle::denied();
            }
            if management {
                return crate::discovery::admin::auth_error(response.status());
            }
            let path = request.uri().path();
            if path.trim_start_matches("/api/v1").starts_with("/pool/") {
                let error = if response.status() == StatusCode::UNAUTHORIZED {
                    crate::pool::PoolError::unauthorized()
                } else {
                    crate::pool::PoolError::new(
                        StatusCode::FORBIDDEN,
                        "origin_denied",
                        "此网页来源未获允许",
                    )
                };
                return error.into_response();
            }
            if request.method() == axum::http::Method::PATCH
                && matches!(path, "/system/memory-guard" | "/api/v1/system/memory-guard")
            {
                return crate::memory_guard::api::denied();
            }
            if (path.starts_with("/teams/") || path.starts_with("/api/v1/teams/"))
                && path.contains("/watchdog/")
            {
                return match response.status() {
                    StatusCode::UNAUTHORIZED => (
                        StatusCode::UNAUTHORIZED,
                        Json(json!({"code":"unauthorized","error":"请重新连接服务器"})),
                    )
                        .into_response(),
                    StatusCode::FORBIDDEN => (
                        StatusCode::FORBIDDEN,
                        Json(json!({"code":"forbidden","error":"你无权操作此团队"})),
                    )
                        .into_response(),
                    _ => response,
                };
            }
            return response;
        }
    };
    if management && !crate::discovery::admin::allowed(&state, &request, &credential) {
        return crate::discovery::admin::denied();
    }
    request
        .extensions_mut()
        .insert(TokenId(credential.id.clone()));
    request.extensions_mut().insert(credential);
    next.run(request).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers_with(host: &str, origin: Option<&str>, forwarded_host: Option<&str>) -> HeaderMap {
        let mut map = HeaderMap::new();
        map.insert(header::HOST, HeaderValue::from_str(host).unwrap());
        if let Some(origin) = origin {
            map.insert(header::ORIGIN, HeaderValue::from_str(origin).unwrap());
        }
        if let Some(forwarded) = forwarded_host {
            map.insert(
                "x-forwarded-host",
                HeaderValue::from_str(forwarded).unwrap(),
            );
        }
        map
    }

    #[test]
    fn lan_http_same_origin_is_allowed_without_widening_cross_origin_rules() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        assert!(state.origins.is_empty());

        // 同源區域網 IPv4 與 IPv6 瀏覽器請求（HTTP API 與 WebSocket 共用 origin_allowed）無須設定 TAP_CODE_ORIGINS 即可通過。
        assert!(origin_allowed(
            &state,
            &headers_with("192.168.1.20:3001", Some("http://192.168.1.20:3001"), None),
        ));
        assert!(origin_allowed(
            &state,
            &headers_with("[fd00::12]:3001", Some("http://[fd00::12]:3001"), None),
        ));
        assert!(origin_allowed(
            &state,
            &headers_with("192.168.1.20:3001", None, None),
        ));

        // 跨源請求（其他內網 IP、其他埠、外部網站、null Origin、偽造 X-Forwarded-Host）一律拒絕。
        for bad in [
            "http://192.168.1.99:3001",
            "http://192.168.1.20:8080",
            "http://127.0.0.1:3001",
            "https://evil.example",
            "null",
            "http://192.168.1.20:3001/extra",
        ] {
            assert!(
                !origin_allowed(&state, &headers_with("192.168.1.20:3001", Some(bad), None)),
                "unexpectedly allowed origin: {bad}"
            );
        }
        assert!(!origin_allowed(
            &state,
            &headers_with(
                "192.168.1.20:3001",
                Some("https://evil.example"),
                Some("evil.example"),
            ),
        ));
    }
}
