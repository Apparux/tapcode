//! B 的管理守衛與設定路由。LAN 的暫備、發布及失效由後續步驟提供。
use super::{
    ingress::{Entry, Ingress},
    settings::{NearbyPatch, Patch, Settings},
    tailnet::{self, TailnetGuidance},
};
use crate::{memory_guard::api as auth_policy, storage::Credential, AppState};
use axum::{
    body::{self, Body},
    extract::{connect_info::ConnectInfo, Request, State},
    http::{header, HeaderValue, Method, StatusCode},
    middleware::Next,
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{
    de::{self, MapAccess, Visitor},
    Deserialize, Serialize,
};
use serde_json::json;
use std::{
    collections::HashSet, fmt, future::Future, net::SocketAddr, pin::Pin, sync::Arc, time::Duration,
};
use tokio::{
    sync::{Mutex, MutexGuard},
    time::Instant,
};

const SETTINGS: &str = "/system/connection-guidance";
/// 「重新检查」：清掉公告的暫停與退避、立刻重核一次（權限與 PATCH 相同；局域網入口與中轉一律拒絕）。
/// `routes()` 裡照字面寫同一條路徑：路由清冊的測試（server/tests/nearby_routes.rs）只認字面路徑。
const RECHECK: &str = "/system/connection-guidance/recheck";
const BODY_LIMIT: usize = 8 * 1024;
const BODY_TIME: Duration = Duration::from_secs(5);
pub const PREVIEW: bool = cfg!(all(
    feature = "nearby-guidance-preview",
    any(target_os = "linux", target_os = "macos")
));

#[derive(Clone, Copy, Debug)]
pub struct Error(pub StatusCode, pub &'static str, pub &'static str);

impl IntoResponse for Error {
    fn into_response(self) -> Response {
        no_store((self.0, Json(json!({"code":self.1, "error":self.2}))).into_response())
    }
}

const INVALID: Error = Error(StatusCode::BAD_REQUEST, "invalid_request", "请求格式有误");
const INTERFACE: Error = Error(
    StatusCode::BAD_REQUEST,
    "invalid_interface",
    "请选择可用的局域网接口",
);
const TLS: Error = Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "tls_unavailable",
    "无法安全开启附近连接",
);
const STORAGE: Error = Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "storage_unavailable",
    "无法保存附近连接设置",
);
const REVISION: Error = Error(
    StatusCode::CONFLICT,
    "revision_changed",
    "设置已变化，请刷新后重试",
);

pub(crate) fn denied() -> Response {
    Error(
        StatusCode::FORBIDDEN,
        "direct_admin_required",
        "请通过已验证的直接连接管理附近连接",
    )
    .into_response()
}

fn no_store(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

pub(crate) fn auth_error(code: StatusCode) -> Response {
    if code == StatusCode::UNAUTHORIZED {
        Error(code, "unauthorized", "访问凭据无效或已被撤销").into_response()
    } else {
        Error(code, "origin_denied", "此网页来源未获允许").into_response()
    }
}

#[derive(Clone, Copy)]
pub struct ManagementRequest;

fn original_entry(request: &Request) -> bool {
    request
        .extensions()
        .get::<ConnectInfo<Ingress>>()
        .is_some_and(|info| matches!(info.0.entry, Entry::Main | Entry::App | Entry::Twin))
        && !auth_policy::relayed(request.headers())
}

pub fn allowed(state: &AppState, request: &Request, credential: &Credential) -> bool {
    original_entry(request) && auth_policy::direct_writable(state, credential, false)
}

pub(crate) fn is_settings(method: &Method, path: &str) -> bool {
    let path = path.strip_prefix("/api/v1").unwrap_or(path);
    matches!(*method, Method::GET | Method::HEAD | Method::PATCH) && path == SETTINGS
        || *method == Method::POST && path == RECHECK
}

fn is_pairings(path: &str) -> bool {
    path.strip_prefix("/api/v1").unwrap_or(path) == "/pairings"
}

// 只需要頂層鍵，重複的鍵也不能被 JSON map 的覆寫規則掩蓋。
struct PairingKeys {
    route: bool,
    duplicate: bool,
}
impl<'de> Deserialize<'de> for PairingKeys {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Keys;
        impl<'de> Visitor<'de> for Keys {
            type Value = PairingKeys;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a pairing object")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Self::Value, M::Error> {
                let mut keys = HashSet::<String>::new();
                let mut duplicate = false;
                while let Some(key) = map.next_key()? {
                    duplicate |= !keys.insert(key);
                    map.next_value::<de::IgnoredAny>()?;
                }
                Ok(PairingKeys {
                    route: keys.contains("route"),
                    duplicate,
                })
            }
        }
        d.deserialize_map(Keys)
    }
}

async fn read_pairing(request: Request) -> Result<(Request, PairingKeys), ()> {
    if request.headers().contains_key(header::CONTENT_ENCODING) {
        return Err(());
    }
    let (parts, body) = request.into_parts();
    let bytes = tokio::time::timeout(BODY_TIME, body::to_bytes(body, BODY_LIMIT))
        .await
        .map_err(|_| ())?
        .map_err(|_| ())?;
    let keys = serde_json::from_slice(&bytes).map_err(|_| ())?;
    Ok((Request::from_parts(parts, Body::from(bytes)), keys))
}

/// 掛在 `auth::guard` 外側，僅標記新式請求；舊配對的本文原樣交回原 handler。
pub async fn classify(mut request: Request, next: Next) -> Response {
    if request.method() == Method::POST && is_pairings(request.uri().path()) {
        let direct = original_entry(&request);
        let (parts, original) = request.into_parts();
        let Ok(Ok(bytes)) =
            tokio::time::timeout(BODY_TIME, body::to_bytes(original, BODY_LIMIT)).await
        else {
            return if direct {
                INVALID.into_response()
            } else {
                denied()
            };
        };
        let keys = serde_json::from_slice::<PairingKeys>(&bytes);
        request = Request::from_parts(parts, Body::from(bytes));
        let Ok(keys) = keys else {
            // 舊版 JSON 提取器保留原本的錯誤回應；不讓 LAN／relay 傳入無法分類的本文。
            return if direct {
                next.run(request).await
            } else {
                denied()
            };
        };
        if keys.duplicate {
            return if direct {
                INVALID.into_response()
            } else {
                denied()
            };
        }
        if keys.route {
            request.extensions_mut().insert(ManagementRequest);
        }
    }
    if is_settings(request.method(), request.uri().path()) {
        request.extensions_mut().insert(ManagementRequest);
    }
    if request.extensions().get::<ManagementRequest>().is_some() && !original_entry(&request) {
        return denied();
    }
    next.run(request).await
}

/// 只比對管理路由；每一層驗證後仍以原始 URI 與本文轉送。
pub(crate) async fn filter_relay(path: &str, request: Request) -> Result<Request, ()> {
    let method = request.method();
    if !matches!(
        *method,
        Method::GET | Method::PATCH | Method::POST | Method::HEAD
    ) {
        return Ok(request);
    }
    let mut path = path.as_bytes().to_vec();
    // 在每一層比對，因多層轉發或中間代理可能只解其中一層。
    for _ in 0..=8 {
        if matches!(*method, Method::GET | Method::HEAD | Method::PATCH)
            && relay_matches(&path, &[b"system", b"connection-guidance"])
            || *method == Method::POST
                && relay_matches(&path, &[b"system", b"connection-guidance", b"recheck"])
        {
            return Err(());
        }
        if *method == Method::POST && relay_matches(&path, &[b"pairings"]) {
            let (restored, keys) = read_pairing(request).await?;
            return if keys.route || keys.duplicate {
                Err(())
            } else {
                Ok(restored)
            };
        }
        let next = decode_path_once(&path);
        if next == path {
            break;
        }
        path = next;
    }
    Ok(request)
}

/// 對不合法的轉義保留字面值，非 UTF-8 字元也不能讓無關路徑整條失敗。
pub(crate) fn decode_path_once(path: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(path.len());
    let hex = |b: u8| (b as char).to_digit(16).map(|v| v as u8);
    let mut i = 0;
    while i < path.len() {
        if path[i] == b'%' && i + 2 < path.len() {
            if let (Some(hi), Some(lo)) = (hex(path[i + 1]), hex(path[i + 2])) {
                bytes.push(hi * 16 + lo);
                i += 3;
                continue;
            }
        }
        bytes.push(path[i]);
        i += 1;
    }
    bytes
}

fn relay_matches(path: &[u8], expected: &[&[u8]]) -> bool {
    let mut normalized = Vec::new();
    for part in path
        .split(|b| matches!(b, b'/' | b'\\'))
        .filter(|part| !part.is_empty())
    {
        match part {
            b"." => (),
            b".." => {
                normalized.pop();
            }
            _ => normalized.push(part),
        }
    }
    let mut rest = normalized.as_slice();
    while let [servers, _, api, tail @ ..] = rest {
        if !servers.eq_ignore_ascii_case(b"servers") || !api.eq_ignore_ascii_case(b"api") {
            break;
        }
        rest = tail;
    }
    rest.len() == expected.len()
        && rest
            .iter()
            .zip(expected)
            .all(|(actual, expected)| actual.eq_ignore_ascii_case(expected))
}

#[derive(Clone, Debug, Serialize)]
pub struct Interface {
    pub id: String,
    pub label: String,
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Effective {
    pub effective: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub authority: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spki_sha256: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason_code: Option<&'static str>,
}

/// C/E 可在同一設定鎖下暫備資源，CAS 後才發布；沒有執行器時只儲存安全的設定意圖。
/// `prepare`／`Prepared` 的回呼同步執行，持鎖且在非同步工作執行緒上，不能等待網路、子程序或其他任務。
/// 若需較慢的檔案或介面查詢，先在鎖外以 `spawn_blocking` 準備，取鎖後重驗 revision 與資源；
/// 必須持鎖的有界同步 I/O 只能在保證為多執行緒 Tokio 的入口用 `block_in_place`，且不得重取設定鎖。
pub trait Runtime: Send + Sync {
    /// PATCH 驗證時持鎖，回應投影時不持鎖；只讀快速、不阻塞的介面快照。
    fn interfaces(&self) -> Vec<Interface>;
    /// 回應投影時不持鎖；只讀快速、不阻塞的快照。
    fn warnings(&self, _core: &[SocketAddr]) -> Vec<String> {
        Vec::new()
    }
    /// GET 與 PATCH 都持鎖呼叫；只讀快速、不阻塞的執行狀態。
    fn effective(&self, saved: &Settings) -> Effective;
    /// PATCH 取得設定鎖之前於鎖外非同步呼叫：可供執行器等待前一次停用／換址的舊 socket 非同步收尾，
    /// 避免在持鎖同步 `prepare` 內阻塞或 sleep。
    fn before_patch_unlocked(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
    /// PATCH 儲存後、放掉設定鎖之後於鎖外非同步呼叫：執行器可有界等待這一次的背景工作（例如公告）完成，
    /// handler 之後重新取鎖、重讀設定再計算回應的 `effective`。不得無限等待。
    fn after_patch_unlocked(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
    /// 「重新检查」：於鎖外非同步呼叫，清掉執行器的暫停與退避並立刻重試一次；可有界等待結果，不得無限等待。
    fn recheck(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async {})
    }
    /// PATCH 持鎖呼叫；暫備資源，不得提早接受流量或發布公告。
    fn prepare(
        &self,
        old: &Settings,
        next: &mut Settings,
        patch: &NearbyPatch,
    ) -> Result<Box<dyn Prepared>, Error>;
}

/// 尚未發布的資源由 Drop 釋放，涵蓋暫備後驗證、CAS 或請求取消失敗。
/// `before_save` 和 `publish` 都在設定鎖內同步呼叫。停用時先同步關閉入場並送出世代取消訊號
/// （包括已升級的 WebSocket）；等 accept 任務退出、釋放 socket 等收尾交給非同步任務。
/// 不在回呼中 `block_on` 或等待收尾。如果重新綁定必須等舊 socket 釋放，交由 C/E 的
/// 非同步生命週期處理：持同一設定鎖重驗版本，完成後才清除失敗紀錄。
pub trait Prepared: Send {
    /// 停用時在 CAS 前截斷既有入場；失敗也保持安全關閉。
    fn before_save(&mut self) -> Result<(), Error> {
        Ok(())
    }
    fn publish(self: Box<Self>, _saved: &Settings) -> Result<(), Error> {
        Ok(())
    }
}

struct Unavailable;
struct IntentOnly;
impl Prepared for IntentOnly {}
impl Runtime for Unavailable {
    fn interfaces(&self) -> Vec<Interface> {
        Vec::new()
    }
    fn effective(&self, saved: &Settings) -> Effective {
        Effective {
            reason: saved.enabled.then_some(TLS.2),
            reason_code: saved.enabled.then_some(TLS.1),
            ..Effective::default()
        }
    }
    fn prepare(
        &self,
        _: &Settings,
        _: &mut Settings,
        patch: &NearbyPatch,
    ) -> Result<Box<dyn Prepared>, Error> {
        if patch.enabled {
            Err(TLS)
        } else {
            Ok(Box::new(IntentOnly))
        }
    }
}

pub type Probe = Arc<
    dyn Fn(Vec<SocketAddr>) -> Pin<Box<dyn Future<Output = TailnetGuidance> + Send>> + Send + Sync,
>;

pub struct Admin {
    runtime: Arc<dyn Runtime>,
    probe: Probe,
    edit: Mutex<SettingsState>,
    cache: Mutex<Option<Cached>>,
}

#[derive(Default)]
struct SettingsState {
    publish_failure: Option<(u64, &'static str, &'static str)>,
}

/// PATCH、啟動與喚醒共用的設定鎖。讀到的設定版本與重新發布必須在同一次持鎖期間核對。
pub struct SettingsGuard<'a>(MutexGuard<'a, SettingsState>);

impl SettingsGuard<'_> {
    /// 在已持鎖的背景發布成功後清除同版本的故障；舊世代不能清掉新錯誤。
    pub fn mark_published(&mut self, revision: u64) {
        if self
            .0
            .publish_failure
            .is_some_and(|(failed, _, _)| failed == revision)
        {
            self.0.publish_failure = None;
        }
    }

    fn effective(&self, runtime: &dyn Runtime, saved: &Settings) -> Effective {
        if let Some((_, code, reason)) = self
            .0
            .publish_failure
            .filter(|(revision, _, _)| *revision == saved.revision)
        {
            return Effective {
                reason: Some(reason),
                reason_code: Some(code),
                ..Effective::default()
            };
        }
        runtime.effective(saved)
    }
}

struct Cached {
    core: Vec<SocketAddr>,
    at: Instant,
    result: TailnetGuidance,
}

impl Default for Admin {
    fn default() -> Self {
        Self::with_runtime(Arc::new(Unavailable))
    }
}

impl Admin {
    /// 正式組裝可注入 LAN 執行器，同時沿用預設的唯讀 tailnet 診斷。
    pub fn with_runtime(runtime: Arc<dyn Runtime>) -> Self {
        Self::new(
            runtime,
            Arc::new(|core| Box::pin(async move { tailnet::probe(&core).await })),
        )
    }

    pub fn new(runtime: Arc<dyn Runtime>, probe: Probe) -> Self {
        Self {
            runtime,
            probe,
            edit: Mutex::new(SettingsState::default()),
            cache: Mutex::new(None),
        }
    }

    /// 背景工作須先取鎖、重讀設定、核對 revision，再重新發布。不要持鎖等待探測或其他外部工作；
    /// 舊 listener 的非同步收尾不得等待任何也需要此鎖的任務。
    pub async fn lock_settings(&self) -> SettingsGuard<'_> {
        SettingsGuard(self.edit.lock().await)
    }

    /// 未持鎖的回呼可用此方法等 PATCH 記完故障再清除。已持鎖時改用 `SettingsGuard::mark_published`，
    /// 否則會重入同一把鎖。重新發布本身也必須走 `lock_settings`。
    pub async fn mark_published(&self, revision: u64) {
        self.lock_settings().await.mark_published(revision);
    }

    async fn tailnet(&self, core: &[SocketAddr]) -> TailnetGuidance {
        let mut cache = self.cache.lock().await;
        let mut core = core.to_vec();
        core.sort_unstable();
        core.dedup();
        if let Some(entry) = cache
            .as_ref()
            .filter(|entry| entry.core == core && entry.at.elapsed() < Duration::from_secs(10))
        {
            return entry.result.clone();
        }
        let result = (self.probe)(core.clone()).await;
        *cache = Some(Cached {
            core,
            at: Instant::now(),
            result: result.clone(),
        });
        result
    }
}

/// 相對於 `/api/v1`，與原路由共用驗證；測試可在預設 build 掛載。
pub fn routes() -> Router<Arc<AppState>> {
    Router::new()
        .route(SETTINGS, get(get_settings).patch(patch_settings))
        .route(
            "/system/connection-guidance/recheck",
            post(recheck_settings),
        )
}

async fn view(state: &AppState, saved: Settings, effective: Effective) -> Response {
    let admin = &state.guidance;
    let tailnet = admin.tailnet(&state.listening).await;
    let mut nearby = json!({"enabled":saved.enabled,"effective":effective.effective});
    for (key, value) in [
        ("interfaceId", json!(saved.interface_id)),
        ("instanceName", json!(saved.instance_name)),
        ("port", json!(saved.port)),
    ] {
        if !value.is_null() {
            nearby[key] = value;
        }
    }
    if effective.effective {
        if let Some(authority) = effective.authority {
            nearby["authority"] = json!(authority);
        }
        if let Some(pin) = effective.spki_sha256 {
            nearby["spkiSha256"] = json!(pin);
        }
    } else {
        if let Some(reason) = effective.reason {
            nearby["reason"] = json!(reason);
        }
        if let Some(code) = effective.reason_code {
            nearby["reasonCode"] = json!(code);
        }
    }
    no_store(Json(json!({"revision":saved.revision,"interfaces":admin.runtime.interfaces(),"warnings":admin.runtime.warnings(&state.listening),"tailnet":tailnet,"nearby":nearby})).into_response())
}

async fn get_settings(State(state): State<Arc<AppState>>, request: Request) -> Response {
    if !request
        .extensions()
        .get::<Credential>()
        .is_some_and(|credential| allowed(&state, &request, credential))
    {
        return denied();
    }
    let guard = state.guidance.lock_settings().await;
    match state.store.guidance_settings() {
        Ok(saved) => {
            let effective = guard.effective(state.guidance.runtime.as_ref(), &saved);
            drop(guard);
            view(&state, saved, effective).await
        }
        Err(_) => STORAGE.into_response(),
    }
}

/// 「重新检查」：本機權限被拒、名稱衝突、介面消失之後停止自動重試，使用者處理好之後按這個立刻重試一次。
/// 權限與 GET／PATCH 相同；先在鎖外請執行器重試並有界等待，再照 GET 回目前的狀態。
async fn recheck_settings(State(state): State<Arc<AppState>>, request: Request) -> Response {
    if !request
        .extensions()
        .get::<Credential>()
        .is_some_and(|credential| allowed(&state, &request, credential))
    {
        return denied();
    }
    state.guidance.runtime.recheck().await;
    let guard = state.guidance.lock_settings().await;
    match state.store.guidance_settings() {
        Ok(saved) => {
            let effective = guard.effective(state.guidance.runtime.as_ref(), &saved);
            drop(guard);
            view(&state, saved, effective).await
        }
        Err(_) => STORAGE.into_response(),
    }
}

async fn patch_settings(
    State(state): State<Arc<AppState>>,
    request: Request,
) -> Result<Response, Error> {
    let credential = request
        .extensions()
        .get::<Credential>()
        .filter(|credential| allowed(&state, &request, credential))
        .cloned();
    let Some(credential) = credential else {
        return Ok(denied());
    };
    let bytes = tokio::time::timeout(BODY_TIME, body::to_bytes(request.into_body(), BODY_LIMIT))
        .await
        .map_err(|_| INVALID)?
        .map_err(|_| INVALID)?;
    let patch: Patch = serde_json::from_slice(&bytes).map_err(|_| INVALID)?;
    if !patch.nearby.valid() {
        return Err(INVALID);
    }
    // 鎖外等待執行器前一次停用／換址的非同步收尾，確保進入設定鎖後的 `prepare` 完全不阻塞或 sleep。
    state.guidance.runtime.before_patch_unlocked().await;
    let mut guard = state.guidance.lock_settings().await;
    if !auth_policy::direct_writable(&state, &credential, false) {
        return Ok(denied());
    }
    let old = state.store.guidance_settings().map_err(|_| STORAGE)?;
    if old.revision != patch.expected_revision {
        return Err(REVISION);
    }
    let mut next = patch.nearby.apply(&old);
    let force = patch.nearby.rotate_key || patch.nearby.reselect_port;
    let changed = !(next == old && !force);
    let saved = if !changed {
        old
    } else {
        if next.enabled
            && next.interface_id.as_ref().is_none_or(|id| {
                !state
                    .guidance
                    .runtime
                    .interfaces()
                    .iter()
                    .any(|item| &item.id == id)
            })
        {
            return Err(INTERFACE);
        }
        let mut staged = state
            .guidance
            .runtime
            .prepare(&old, &mut next, &patch.nearby)?;
        staged.before_save()?;
        let saved = state
            .store
            .cas_guidance_settings(patch.expected_revision, next, force)
            .map_err(|_| STORAGE)?
            .ok_or(REVISION)?;
        let failure = staged.publish(&saved).err().map(|error| {
            crate::log_warn!("附近连接设置已保存，但发布失败：{}", error.2);
            (saved.revision, error.1, error.2)
        });
        guard.0.publish_failure = failure;
        saved
    };
    let mut effective = guard.effective(state.guidance.runtime.as_ref(), &saved);
    drop(guard);
    if changed {
        // 放鎖之後有界等待這一次的背景工作（公告），再重新取鎖計算：多半能直接回「已生效」。期間設定又被改過時
        // 保留剛才的結果（回應是這一次 PATCH 的 revision）。
        state.guidance.runtime.after_patch_unlocked().await;
        let guard = state.guidance.lock_settings().await;
        if let Ok(now) = state.store.guidance_settings() {
            if now.revision == saved.revision {
                effective = guard.effective(state.guidance.runtime.as_ref(), &now);
            }
        }
    }
    Ok(view(&state, saved, effective).await)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{discovery::ingress::TaggedListener, http};
    use axum::routing::any;
    use reqwest::{Client, Response as Reply};
    use serde_json::Value;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::{net::TcpListener, task::JoinHandle};

    trait JsonRequest {
        fn json(self, value: &Value) -> Self;
    }
    impl JsonRequest for reqwest::RequestBuilder {
        fn json(self, value: &Value) -> Self {
            self.header(header::CONTENT_TYPE, "application/json")
                .body(value.to_string())
        }
    }

    struct FakeRuntime;
    impl Runtime for FakeRuntime {
        fn interfaces(&self) -> Vec<Interface> {
            vec![Interface {
                id: "lan0".into(),
                label: "fixture".into(),
            }]
        }
        fn effective(&self, settings: &Settings) -> Effective {
            Effective {
                effective: settings.enabled,
                authority: Some("fixture.local:4333".into()),
                spki_sha256: Some("fixture-pin".into()),
                reason: None,
                reason_code: None,
            }
        }
        fn prepare(
            &self,
            _: &Settings,
            next: &mut Settings,
            _: &NearbyPatch,
        ) -> Result<Box<dyn Prepared>, Error> {
            if next.enabled {
                next.port = Some(4333);
            }
            Ok(Box::new(IntentOnly))
        }
    }

    struct Listener {
        addr: SocketAddr,
        task: JoinHandle<()>,
    }
    impl Drop for Listener {
        fn drop(&mut self) {
            self.task.abort();
        }
    }
    impl Listener {
        async fn open(router: Router, entry: Option<Entry>) -> Self {
            let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = socket.local_addr().unwrap();
            let task = tokio::spawn(async move {
                if let Some(entry) = entry {
                    axum::serve(
                        TaggedListener::new(socket, entry),
                        router.into_make_service_with_connect_info::<Ingress>(),
                    )
                    .await
                    .unwrap();
                } else {
                    axum::serve(socket, router).await.unwrap();
                }
            });
            Self { addr, task }
        }
        fn url(&self, path: &str) -> String {
            format!("http://{}/api/v1{path}", self.addr)
        }
    }

    struct Fixture {
        _root: tempfile::TempDir,
        state: Arc<AppState>,
        token: String,
        device: Value,
        client: Client,
        probes: Arc<AtomicUsize>,
    }
    impl Fixture {
        fn new() -> Self {
            Self::with_runtime(Arc::new(FakeRuntime))
        }

        fn with_runtime(runtime: Arc<dyn Runtime>) -> Self {
            let root = tempfile::tempdir().unwrap();
            let mut state = AppState::for_test(root.path());
            let token = state.store.create_token("fixture").unwrap();
            let device = state
                .store
                .create_device(token["id"].as_str().unwrap(), "fixture device", None)
                .unwrap();
            let st = Arc::get_mut(&mut state).unwrap();
            st.listening = vec![
                "127.0.0.1:3001".parse().unwrap(),
                "172.18.0.1:3001".parse().unwrap(),
                "127.0.0.1:3002".parse().unwrap(),
            ];
            let probes = Arc::new(AtomicUsize::new(0));
            let calls = Arc::clone(&probes);
            let core = st.listening.clone();
            st.guidance = Admin::new(
                runtime,
                Arc::new(move |got| {
                    assert!(core.iter().all(|addr| got.contains(addr)));
                    calls.fetch_add(1, Ordering::SeqCst);
                    Box::pin(async {
                        TailnetGuidance {
                            state: super::super::tailnet::TailnetState::NoServe,
                            private_url: None,
                            reason: None,
                            cli_version: Some("1.106.3".into()),
                            serve_example: Some("fixture/example".into()),
                        }
                    })
                }),
            );
            Self {
                _root: root,
                state,
                token: token["token"].as_str().unwrap().into(),
                device,
                client: Client::new(),
                probes,
            }
        }
    }

    fn patch(revision: u64, name: &str) -> Value {
        json!({"expectedRevision":revision,"nearby":{"enabled":true,"interfaceId":"lan0","instanceName":name}})
    }
    async fn json_reply(reply: Reply, status: StatusCode) -> Value {
        assert_eq!(reply.status(), status);
        serde_json::from_slice(&reply.bytes().await.unwrap()).unwrap()
    }

    #[tokio::test]
    async fn guidance_original_urls_accept_tokens_and_devices_and_cas_has_one_winner() {
        let f = Fixture::new();
        let mut revision = 0;
        for (entry, host, token) in [
            (Entry::Main, "workspace.fixture.invalid", f.token.as_str()),
            (
                Entry::App,
                "docker-proxy.fixture.invalid",
                f.device["secret"].as_str().unwrap(),
            ),
            (
                Entry::Twin,
                "fixture.tailnet.ts.net",
                f.device["secret"].as_str().unwrap(),
            ),
        ] {
            let l = Listener::open(http::guidance_router(f.state.clone()), Some(entry)).await;
            let req = |method| {
                f.client
                    .request(method, l.url(SETTINGS))
                    .bearer_auth(token)
                    .header(header::HOST, host)
                    .header(header::ORIGIN, format!("https://{host}"))
            };
            let get = req(Method::GET).send().await.unwrap();
            assert_eq!(get.headers()[header::CACHE_CONTROL], "no-store");
            let view = json_reply(get, StatusCode::OK).await;
            assert_eq!(view["revision"], revision);
            assert_eq!(view["tailnet"]["cliVersion"], "1.106.3");
            let update = json_reply(
                req(Method::PATCH)
                    .json(&patch(revision, host))
                    .send()
                    .await
                    .unwrap(),
                StatusCode::OK,
            )
            .await;
            revision += 1;
            assert_eq!(update["revision"], revision);
            assert_eq!(update["nearby"]["spkiSha256"], "fixture-pin");
            let same = json_reply(
                req(Method::PATCH)
                    .json(&patch(revision, host))
                    .send()
                    .await
                    .unwrap(),
                StatusCode::OK,
            )
            .await;
            assert_eq!(same["revision"], revision);
        }
        assert_eq!(f.probes.load(Ordering::SeqCst), 1);
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        let req = |name| {
            f.client
                .patch(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .json(&patch(revision, name))
                .send()
        };
        let (a, b) = tokio::join!(req("first"), req("second"));
        let mut statuses = [a.unwrap().status(), b.unwrap().status()];
        statuses.sort();
        assert_eq!(statuses, [StatusCode::OK, StatusCode::CONFLICT]);
        // 10 秒快取內同樣的 Core 監聽清單直接命中快取，不重複呼叫探測。
        json_reply(
            f.client
                .get(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::OK,
        )
        .await;
        assert_eq!(f.probes.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn guidance_rejects_missing_lan_relay_legacy_revoked_and_cross_origin_requests() {
        let f = Fixture::new();
        for entry in [None, Some(Entry::NearbyTls)] {
            let l = Listener::open(http::guidance_router(f.state.clone()), entry).await;
            let error = json_reply(
                f.client.get(l.url(SETTINGS)).send().await.unwrap(),
                StatusCode::FORBIDDEN,
            )
            .await;
            assert_eq!(error["code"], "direct_admin_required");
            let head = f.client.head(l.url(SETTINGS)).send().await.unwrap();
            assert_eq!(head.status(), StatusCode::FORBIDDEN);
            assert!(head.bytes().await.unwrap().is_empty());
            let error = json_reply(
                f.client
                    .post(l.url("/pairings"))
                    .json(&json!({"route":"tailnet"}))
                    .send()
                    .await
                    .unwrap(),
                StatusCode::FORBIDDEN,
            )
            .await;
            assert_eq!(error["code"], "direct_admin_required");
        }
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        for header in [auth_policy::RELAY_HEADER, crate::devproxy::RELAYED_ORIGIN] {
            let error = json_reply(
                f.client
                    .patch(l.url(SETTINGS))
                    .header(header, "1")
                    .bearer_auth(&f.token)
                    .json(&patch(0, "test"))
                    .send()
                    .await
                    .unwrap(),
                StatusCode::FORBIDDEN,
            )
            .await;
            assert_eq!(error["code"], "direct_admin_required");
        }
        let cred = f.state.store.authenticate(&f.token).unwrap();
        let legacy = f
            .state
            .store
            .create_device(&cred.id, "fixture 上的 Tap-Code", None)
            .unwrap();
        let error = json_reply(
            f.client
                .get(l.url(SETTINGS))
                .bearer_auth(legacy["secret"].as_str().unwrap())
                .send()
                .await
                .unwrap(),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(error["code"], "direct_admin_required");
        let error = json_reply(
            f.client
                .get(l.url(SETTINGS))
                .header(header::ORIGIN, "https://stranger.invalid")
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(error["code"], "origin_denied");
        f.state
            .store
            .revoke_device(f.device["id"].as_str().unwrap())
            .unwrap();
        let error = json_reply(
            f.client
                .get(l.url(SETTINGS))
                .bearer_auth(f.device["secret"].as_str().unwrap())
                .send()
                .await
                .unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(error["code"], "unauthorized");
        let legacy_error = json_reply(
            f.client
                .post(l.url("/pairings"))
                .json(&json!({"by":"old"}))
                .send()
                .await
                .unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert!(legacy_error["code"].is_null());
        let new_error = json_reply(
            f.client
                .post(l.url("/pairings"))
                .json(&json!({"route":"nearby"}))
                .send()
                .await
                .unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(new_error["code"], "unauthorized");
        let unsupported = f
            .client
            .post(l.url("/pairings"))
            .bearer_auth(&f.token)
            .json(&json!({"route":"nearby"}))
            .send()
            .await
            .unwrap();
        assert_eq!(unsupported.status(), StatusCode::NOT_FOUND);
        let old = json_reply(
            f.client
                .post(l.url("/pairings"))
                .bearer_auth(&f.token)
                .json(&json!({"by":"old"}))
                .send()
                .await
                .unwrap(),
            StatusCode::OK,
        )
        .await;
        assert!(old["code"].is_string());
        assert!(old["appLink"].is_null());
        assert_eq!(f.state.store.guidance_settings().unwrap().revision, 0);
        assert_eq!(f.probes.load(Ordering::SeqCst), 0);
    }

    /// 記下「重新检查」真的到達執行器的次數，其餘照 `FakeRuntime`。
    struct CountingRecheck(Arc<AtomicUsize>);
    impl Runtime for CountingRecheck {
        fn interfaces(&self) -> Vec<Interface> {
            FakeRuntime.interfaces()
        }
        fn effective(&self, settings: &Settings) -> Effective {
            FakeRuntime.effective(settings)
        }
        fn prepare(
            &self,
            old: &Settings,
            next: &mut Settings,
            patch: &NearbyPatch,
        ) -> Result<Box<dyn Prepared>, Error> {
            FakeRuntime.prepare(old, next, patch)
        }
        fn recheck(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {})
        }
    }

    #[tokio::test]
    async fn recheck_rejects_lan_relay_legacy_revoked_and_cross_origin_without_retrying() {
        let rechecks = Arc::new(AtomicUsize::new(0));
        let f = Fixture::with_runtime(Arc::new(CountingRecheck(rechecks.clone())));
        // 局域網入口與沒有入口標記的連線：即使帶著有效憑據也不能觸發重試。
        for entry in [None, Some(Entry::NearbyTls)] {
            let l = Listener::open(http::guidance_router(f.state.clone()), entry).await;
            let error = json_reply(
                f.client
                    .post(l.url(RECHECK))
                    .bearer_auth(&f.token)
                    .send()
                    .await
                    .unwrap(),
                StatusCode::FORBIDDEN,
            )
            .await;
            assert_eq!(error["code"], "direct_admin_required");
        }
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        for header in [auth_policy::RELAY_HEADER, crate::devproxy::RELAYED_ORIGIN] {
            let error = json_reply(
                f.client
                    .post(l.url(RECHECK))
                    .header(header, "1")
                    .bearer_auth(&f.token)
                    .send()
                    .await
                    .unwrap(),
                StatusCode::FORBIDDEN,
            )
            .await;
            assert_eq!(error["code"], "direct_admin_required");
        }
        // 舊的裝置憑據沒有寫入權。
        let cred = f.state.store.authenticate(&f.token).unwrap();
        let legacy = f
            .state
            .store
            .create_device(&cred.id, "fixture 上的 Tap-Code", None)
            .unwrap();
        let error = json_reply(
            f.client
                .post(l.url(RECHECK))
                .bearer_auth(legacy["secret"].as_str().unwrap())
                .send()
                .await
                .unwrap(),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(error["code"], "direct_admin_required");
        let error = json_reply(
            f.client
                .post(l.url(RECHECK))
                .header(header::ORIGIN, "https://stranger.invalid")
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(error["code"], "origin_denied");
        let error = json_reply(
            f.client.post(l.url(RECHECK)).send().await.unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(error["code"], "unauthorized");
        f.state
            .store
            .revoke_device(f.device["id"].as_str().unwrap())
            .unwrap();
        let error = json_reply(
            f.client
                .post(l.url(RECHECK))
                .bearer_auth(f.device["secret"].as_str().unwrap())
                .send()
                .await
                .unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(error["code"], "unauthorized");
        // 只用 GET 等其他方法也不算重新檢查。
        let reply = f
            .client
            .get(l.url(RECHECK))
            .bearer_auth(&f.token)
            .send()
            .await
            .unwrap();
        assert_ne!(reply.status(), StatusCode::OK);
        assert_eq!(rechecks.load(Ordering::SeqCst), 0);
        // 對照組：主要入口、有寫入權的憑據才會到達執行器，並回目前的狀態。
        let ok = json_reply(
            f.client
                .post(l.url(RECHECK))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::OK,
        )
        .await;
        assert!(ok["nearby"].is_object(), "{ok}");
        assert_eq!(rechecks.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn guidance_relay_rejects_management_without_contacting_the_remote() {
        let f = Fixture::new();
        let calls = Arc::new(AtomicUsize::new(0));
        let counter = calls.clone();
        let target = Listener::open(
            Router::new().fallback(any(move |request: Request| {
                let counter = counter.clone();
                async move {
                    counter.fetch_add(1, Ordering::SeqCst);
                    if request.method() == Method::POST {
                        body::to_bytes(request.into_body(), BODY_LIMIT)
                            .await
                            .unwrap()
                            .into_response()
                    } else {
                        request.uri().path().to_string().into_response()
                    }
                }
            })),
            None,
        )
        .await;
        f.state.store.put_server("fixture",&json!({"id":"fixture","name":"fixture","url":format!("http://{}/",target.addr),"createdAt":1}).to_string(),"fake-peer-token").unwrap();
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        let req = |method, path: &str, body: String| {
            f.client
                .request(method, l.url(&format!("/servers/fixture/api/{path}")))
                .bearer_auth(&f.token)
                .header(header::CONTENT_TYPE, "application/json")
                .body(body)
        };
        for (method, path, body) in [
            (Method::GET, "system/connection-guidance", String::new()),
            (Method::HEAD, "SYSTEM/Connection-Guidance/", String::new()),
            (
                Method::PATCH,
                "servers/nested/API/next/%252e%252e/system%5cconnection-guidance/",
                String::new(),
            ),
            (Method::POST, "PAIRINGS/", r#"{"route":"nearby"}"#.into()),
            // 「重新检查」同屬管理操作，大小寫、尾斜線、多層轉發與編碼都不能繞過。
            (
                Method::POST,
                "system/connection-guidance/recheck",
                String::new(),
            ),
            (
                Method::POST,
                "SYSTEM/Connection-Guidance/RECHECK/",
                String::new(),
            ),
            (
                Method::POST,
                "servers/nested/api/next/%2e%2e/system/connection-guidance/%2572echeck",
                "{}".into(),
            ),
            (
                Method::PATCH,
                "servers/nested/api/system/%2563onnection-guidance",
                "{}".into(),
            ),
            (
                Method::POST,
                "servers/nested/api/%2570airings",
                r#"{"r\u006fute":null}"#.into(),
            ),
            (
                Method::POST,
                "pairings",
                r#"{"by":"one","by":"two"}"#.into(),
            ),
            (Method::POST, "pairings", String::new()),
            (Method::POST, "pairings", "{broken".into()),
            (Method::POST, "pairings", " ".repeat(BODY_LIMIT + 1)),
        ] {
            let head = method == Method::HEAD;
            let reply = req(method, path, body).send().await.unwrap();
            assert_eq!(reply.status(), StatusCode::FORBIDDEN, "{path}");
            if head {
                assert!(reply.bytes().await.unwrap().is_empty());
            } else {
                let error = json_reply(reply, StatusCode::FORBIDDEN).await;
                assert_eq!(error["code"], "direct_admin_required");
            }
        }
        let error = json_reply(
            req(Method::POST, "pairings", "{}".into())
                .header(header::CONTENT_ENCODING, "gzip")
                .send()
                .await
                .unwrap(),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(error["code"], "direct_admin_required");
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        let legacy = r#"{ "by" : "fixture" }"#;
        let payload = futures_util::stream::iter([
            Ok::<_, std::io::Error>(&legacy.as_bytes()[..8]),
            Ok(&legacy.as_bytes()[8..]),
        ]);
        let reply = f
            .client
            .post(l.url("/servers/fixture/api/pairings"))
            .bearer_auth(&f.token)
            .header(header::CONTENT_TYPE, "application/json")
            .body(reqwest::Body::wrap_stream(payload))
            .send()
            .await
            .unwrap();
        assert_eq!(reply.status(), StatusCode::OK);
        assert_eq!(reply.text().await.unwrap(), legacy);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        for file in [
            "C%23.md",
            "100%25.html",
            "file%3F.txt",
            "50%25ab",
            "raw%FF.txt",
        ] {
            let path = format!("/preview/fixture/{file}");
            let reply = f
                .client
                .get(l.url(&format!("/servers/fixture/api{path}")))
                .send()
                .await
                .unwrap();
            assert_eq!(reply.status(), StatusCode::OK, "{file}");
            assert_eq!(reply.text().await.unwrap(), format!("/api/v1{path}"));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 6);
    }

    #[tokio::test]
    async fn guidance_invalid_patch_leaves_saved_settings_unchanged() {
        let f = Fixture::new();
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        let send = |body: String| {
            f.client
                .patch(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .header(header::CONTENT_TYPE, "application/json")
                .body(body)
                .send()
        };
        json_reply(
            send(patch(0, "saved").to_string()).await.unwrap(),
            StatusCode::OK,
        )
        .await;
        let saved = f.state.store.guidance_settings().unwrap();
        for (input, code) in [
            ("{broken".into(), "invalid_request"),
            (
                json!({"enabled":false,"rotateKey":true}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":false,"reselectPort":true}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"instanceName":"a".repeat(41)}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"instanceName":"名".repeat(22)}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"instanceName":"first\nsecond"}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"host":"fixture.invalid"}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"pin":"fixture"}).to_string(),
                "invalid_request",
            ),
            (
                json!({"enabled":true,"interfaceId":"unknown"}).to_string(),
                "invalid_interface",
            ),
        ] {
            let input = serde_json::from_str::<Value>(&input)
                .map(|nearby| json!({"expectedRevision":1,"nearby":nearby}).to_string())
                .unwrap_or(input);
            let error = json_reply(send(input).await.unwrap(), StatusCode::BAD_REQUEST).await;
            assert_eq!(error["code"], code);
            assert_eq!(f.state.store.guidance_settings().unwrap(), saved);
        }
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Fail {
        Prepare,
        Before,
        Store,
        Publish,
    }
    struct FailingRuntime {
        failure: Fail,
        pending: Arc<AtomicUsize>,
        publications: Arc<AtomicUsize>,
    }
    struct Staged {
        failure: Fail,
        pending: Arc<AtomicUsize>,
        publications: Arc<AtomicUsize>,
    }
    impl Drop for Staged {
        fn drop(&mut self) {
            self.pending.fetch_sub(1, Ordering::SeqCst);
        }
    }
    impl Prepared for Staged {
        fn before_save(&mut self) -> Result<(), Error> {
            if self.failure == Fail::Before {
                Err(TLS)
            } else {
                Ok(())
            }
        }
        fn publish(self: Box<Self>, _saved: &Settings) -> Result<(), Error> {
            self.publications.fetch_add(1, Ordering::SeqCst);
            Err(Error(
                StatusCode::SERVICE_UNAVAILABLE,
                "broadcast_unavailable",
                "当前网络无法发布附近服务",
            ))
        }
    }
    impl Runtime for FailingRuntime {
        fn interfaces(&self) -> Vec<Interface> {
            FakeRuntime.interfaces()
        }
        fn effective(&self, saved: &Settings) -> Effective {
            FakeRuntime.effective(saved)
        }
        fn prepare(
            &self,
            _old: &Settings,
            next: &mut Settings,
            _patch: &NearbyPatch,
        ) -> Result<Box<dyn Prepared>, Error> {
            self.pending.fetch_add(1, Ordering::SeqCst);
            let staged = Staged {
                failure: self.failure,
                pending: self.pending.clone(),
                publications: self.publications.clone(),
            };
            next.port = Some(4777);
            if self.failure == Fail::Prepare {
                return Err(TLS);
            }
            Ok(Box::new(staged))
        }
    }

    #[tokio::test]
    async fn guidance_precommit_failures_release_staging_and_publish_failure_preserves_revision() {
        for failure in [Fail::Prepare, Fail::Before, Fail::Store, Fail::Publish] {
            let pending = Arc::new(AtomicUsize::new(0));
            let publications = Arc::new(AtomicUsize::new(0));
            let f = Fixture::with_runtime(Arc::new(FailingRuntime {
                failure,
                pending: pending.clone(),
                publications: publications.clone(),
            }));
            let old = f
                .state
                .store
                .cas_guidance_settings(
                    0,
                    Settings {
                        instance_name: Some("saved".into()),
                        ..Settings::default()
                    },
                    false,
                )
                .unwrap()
                .unwrap();
            if failure == Fail::Store {
                f.state.store.0.lock().unwrap().execute_batch("CREATE TRIGGER test_guidance_fail_save BEFORE UPDATE ON settings WHEN NEW.key='connection_guidance.v1' BEGIN SELECT RAISE(ABORT, 'fixture'); END;").unwrap();
            }
            let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
            let response = f
                .client
                .patch(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .json(&patch(old.revision, "new"))
                .send()
                .await
                .unwrap();
            assert_eq!(pending.load(Ordering::SeqCst), 0);
            if failure == Fail::Publish {
                let got = json_reply(response, StatusCode::OK).await;
                assert_eq!(got["revision"], old.revision + 1);
                assert_eq!(got["nearby"]["enabled"], true);
                assert_eq!(got["nearby"]["effective"], false);
                assert_eq!(got["nearby"]["reason"], "当前网络无法发布附近服务");
                assert_eq!(got["nearby"]["reasonCode"], "broadcast_unavailable");
                assert!(got["nearby"]["spkiSha256"].is_null());
                let stored = f.state.store.guidance_settings().unwrap();
                assert!(stored.enabled);
                assert_eq!(stored.revision, old.revision + 1);
                assert_eq!(publications.load(Ordering::SeqCst), 1);
                let get = || f.client.get(l.url(SETTINGS)).bearer_auth(&f.token).send();
                let again = json_reply(get().await.unwrap(), StatusCode::OK).await;
                assert_eq!(again["nearby"], got["nearby"]);
                f.state.guidance.mark_published(stored.revision).await;
                let recovered = json_reply(get().await.unwrap(), StatusCode::OK).await;
                assert_eq!(recovered["nearby"]["effective"], true);
                assert!(recovered["nearby"]["reason"].is_null());
                assert!(recovered["nearby"]["reasonCode"].is_null());
            } else {
                let got = json_reply(response, StatusCode::SERVICE_UNAVAILABLE).await;
                assert_eq!(
                    got["code"],
                    if failure == Fail::Store {
                        "storage_unavailable"
                    } else {
                        "tls_unavailable"
                    }
                );
                assert_eq!(publications.load(Ordering::SeqCst), 0);
                assert_eq!(f.state.store.guidance_settings().unwrap(), old);
            }
        }
    }

    #[tokio::test]
    async fn guidance_explicit_rotation_and_port_reselection_do_not_become_noops() {
        let f = Fixture::new();
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        let mut update = patch(0, "saved");
        let send = |payload: &Value| {
            f.client
                .patch(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .json(payload)
                .send()
        };
        assert_eq!(
            json_reply(send(&update).await.unwrap(), StatusCode::OK).await["revision"],
            1
        );
        for (revision, flag) in [(1, "rotateKey"), (2, "reselectPort")] {
            update = patch(revision, "saved");
            update["nearby"][flag] = json!(true);
            assert_eq!(
                json_reply(send(&update).await.unwrap(), StatusCode::OK).await["revision"],
                revision + 1
            );
        }
    }

    #[tokio::test]
    async fn guidance_recovery_waits_until_patch_records_the_publish_failure() {
        let admin = Admin::with_runtime(Arc::new(FakeRuntime));
        let saved = Settings {
            revision: 3,
            enabled: true,
            ..Settings::default()
        };
        let mut patch = admin.lock_settings().await;
        // 模擬 PATCH 在 CAS 之後、失敗尚未記錄時收到背景成功通知。
        let mut recovery = Box::pin(admin.mark_published(saved.revision));
        assert!(futures_util::poll!(&mut recovery).is_pending());
        patch.0.publish_failure = Some((saved.revision, TLS.1, TLS.2));
        let eff = patch.effective(admin.runtime.as_ref(), &saved);
        assert!(!eff.effective);
        assert_eq!(eff.reason_code, Some(TLS.1));
        drop(patch);
        recovery.await;
        let mut background = admin.lock_settings().await;
        assert!(
            background
                .effective(admin.runtime.as_ref(), &saved)
                .effective
        );
        background.0.publish_failure = Some((saved.revision + 1, TLS.1, TLS.2));
        background.mark_published(saved.revision);
        assert_eq!(
            background.0.publish_failure,
            Some((saved.revision + 1, TLS.1, TLS.2))
        );
        background.mark_published(saved.revision + 1);
        assert!(background.0.publish_failure.is_none());
    }

    #[tokio::test]
    async fn guidance_revalidates_a_token_revoked_while_the_patch_waits_for_the_lock() {
        let f = Fixture::new();
        let credential = f.state.store.authenticate(&f.token).unwrap();
        let id = credential.id.clone();
        let lock = f.state.guidance.lock_settings().await;
        let mut request = Request::builder()
            .method(Method::PATCH)
            .body(Body::from(patch(0, "pending").to_string()))
            .unwrap();
        let socket: SocketAddr = "127.0.0.1:3001".parse().unwrap();
        request.extensions_mut().insert(ConnectInfo(Ingress {
            entry: Entry::Main,
            peer: socket,
            local: socket,
        }));
        request.extensions_mut().insert(credential);
        let mut pending = Box::pin(patch_settings(State(f.state.clone()), request));
        assert!(futures_util::poll!(&mut pending).is_pending());
        assert!(f.state.store.revoke(&id).unwrap());
        drop(lock);
        assert_eq!(pending.await.unwrap().status(), StatusCode::FORBIDDEN);
        assert_eq!(
            f.state.store.guidance_settings().unwrap(),
            Settings::default()
        );
        let l = Listener::open(http::guidance_router(f.state.clone()), Some(Entry::Main)).await;
        let error = json_reply(
            f.client
                .get(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::UNAUTHORIZED,
        )
        .await;
        assert_eq!(error["code"], "unauthorized");
    }

    #[tokio::test]
    async fn guidance_info_projects_mounted_management_for_each_request() {
        let f = Fixture::new();
        for (entry, expected) in [
            (Some(Entry::Main), true),
            (Some(Entry::App), true),
            (Some(Entry::Twin), true),
            (Some(Entry::NearbyTls), false),
            (None, false),
        ] {
            let l = Listener::open(http::guidance_router(f.state.clone()), entry).await;
            let info = f.client.get(l.url("/info")).bearer_auth(&f.token);
            for (key, value, wanted) in [
                ("x-test", "1", expected),
                (auth_policy::RELAY_HEADER, "1", false),
                (
                    crate::devproxy::RELAYED_ORIGIN,
                    "https://fixture.invalid",
                    false,
                ),
            ] {
                let body = json_reply(
                    info.try_clone()
                        .unwrap()
                        .header(key, value)
                        .send()
                        .await
                        .unwrap(),
                    StatusCode::OK,
                )
                .await;
                assert_eq!(body["capabilities"]["connectionGuidance"], wanted);
            }
        }
        let l = Listener::open(http::router(f.state.clone(), None), Some(Entry::Main)).await;
        let body = json_reply(
            f.client
                .get(l.url("/info"))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap(),
            StatusCode::OK,
        )
        .await;
        assert_eq!(body["capabilities"]["connectionGuidance"], PREVIEW);
    }

    #[tokio::test]
    async fn guidance_tailnet_cache_invalidates_when_core_listeners_change() {
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let admin = Admin::new(
            Arc::new(FakeRuntime),
            Arc::new(move |core| {
                count.fetch_add(1, Ordering::SeqCst);
                let url = core.first().map(|a| format!("https://fixture.ts.net:{a}"));
                Box::pin(async move {
                    TailnetGuidance {
                        state: super::super::tailnet::TailnetState::Private,
                        private_url: url,
                        reason: None,
                        cli_version: Some("1.106.3".into()),
                        serve_example: None,
                    }
                })
            }),
        );
        let a: SocketAddr = "127.0.0.1:3001".parse().unwrap();
        let b: SocketAddr = "127.0.0.1:3002".parse().unwrap();
        let first = admin.tailnet(&[a]).await;
        assert_eq!(admin.tailnet(&[a]).await, first);
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let second = admin.tailnet(&[a, b]).await;
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(admin.tailnet(&[b, a]).await, second);
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn guidance_production_router_follows_the_preview_feature() {
        let f = Fixture::new();
        let l = Listener::open(http::router(f.state.clone(), None), Some(Entry::Main)).await;
        assert_eq!(
            f.client
                .get(l.url(SETTINGS))
                .bearer_auth(&f.token)
                .send()
                .await
                .unwrap()
                .status(),
            if PREVIEW {
                StatusCode::OK
            } else {
                StatusCode::NOT_FOUND
            }
        );
    }
}
