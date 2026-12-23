//! 附近入口的名額與查庫節流只在這個入口共用，不借用正式入口的連線池。
use crate::{
    discovery::ingress::{Entry, Ingress},
    storage::{Credential, Store},
    AppState,
};
use axum::{
    extract::{ConnectInfo, Request, State},
    http::{header, uri::Authority, Method, StatusCode},
    middleware::Next,
    response::{IntoResponse, Response},
    routing::{get, post},
    Extension, Json, Router,
};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::{watch, Semaphore};

#[derive(Clone, Copy, Hash, Eq, PartialEq)]
enum Kind {
    Pending,
    Tls,
    First,
    Tcp,
    Http,
    Ws,
}
type Counts = HashMap<(Kind, String), usize>;
#[derive(Default)]
struct Pool {
    counts: Mutex<Counts>,
}
pub(crate) struct Lease(Arc<Pool>, Kind, String);
impl Drop for Lease {
    fn drop(&mut self) {
        let mut counts = self.0.counts.lock().unwrap();
        for key in [String::new(), self.2.clone()] {
            let k = (self.1, key);
            let v = counts.get_mut(&k).unwrap();
            *v -= 1;
            if *v == 0 {
                counts.remove(&k);
            }
        }
    }
}
impl Pool {
    fn take(self: &Arc<Self>, kind: Kind, key: String) -> Result<Lease, Failure> {
        let (total, per) = match kind {
            Kind::Pending => (64, 16),
            Kind::Tls => (32, 12),
            Kind::First => (24, 8),
            Kind::Tcp => (128, 24),
            Kind::Http => (64, 12),
            Kind::Ws => (64, 8),
        };
        let mut c = self.counts.lock().unwrap();
        for (k, n) in [(String::new(), total), (key.clone(), per)] {
            if c.get(&(kind, k)).copied().unwrap_or(0) >= n {
                return Err(Failure::Busy);
            }
        }
        for k in [String::new(), key.clone()] {
            *c.entry((kind, k)).or_default() += 1;
        }
        Ok(Lease(self.clone(), kind, key))
    }
}
struct Bucket {
    tokens: f64,
    at: Instant,
}
impl Bucket {
    fn full(n: u32, at: Instant) -> Self {
        Self {
            tokens: n.into(),
            at,
        }
    }
    fn ready(&mut self, now: Instant, n: u32, rate: u32) -> bool {
        self.tokens = (self.tokens
            + now.saturating_duration_since(self.at).as_secs_f64() * rate as f64)
            .min(n as f64);
        self.at = now;
        self.tokens >= 1.0
    }
}
struct Source {
    bucket: Bucket,
    fail: u8,
    retry: Instant,
}
struct Rates {
    all: Bucket,
    ips: HashMap<IpAddr, Source>,
}
const POSITIVE_TTL: Duration = Duration::from_secs(2);
// Store::touch 的 SQL 條件為 seen_at < now - 60000（嚴格小於），多留 5ms 確保滿間隔排程時必能寫入資料庫。
const TOUCH_INTERVAL: Duration = Duration::from_millis(60_005);

struct CachedCredential {
    credential: Credential,
    expires_at: Option<u64>,
    epoch: u64,
    fresh_until: Instant,
}
pub struct Limits {
    #[cfg(test)]
    scans: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    touches: std::sync::atomic::AtomicUsize,
    pool: Arc<Pool>,
    rates: Mutex<Rates>,
    positive: Mutex<HashMap<[u8; 32], CachedCredential>>,
    touched: Mutex<HashMap<String, Instant>>,
    touch_permits: Arc<Semaphore>,
    positive_ttl: Duration,
    touch_interval: Duration,
    scan: Arc<Semaphore>,
    queue: Arc<Semaphore>,
    pub(super) upload: super::nearby_upload::Capacity,
}
impl Default for Limits {
    fn default() -> Self {
        Self {
            #[cfg(test)]
            scans: Default::default(),
            #[cfg(test)]
            touches: Default::default(),
            pool: Default::default(),
            rates: Mutex::new(Rates {
                all: Bucket::full(32, Instant::now()),
                ips: Default::default(),
            }),
            positive: Default::default(),
            touched: Default::default(),
            touch_permits: Arc::new(Semaphore::new(4)),
            positive_ttl: POSITIVE_TTL,
            touch_interval: TOUCH_INTERVAL,
            scan: Arc::new(Semaphore::new(1)),
            queue: Arc::new(Semaphore::new(16)),
            upload: Default::default(),
        }
    }
}
#[derive(Clone, Copy, Debug)]
pub enum Failure {
    Busy,
    Unauthorized,
    Closed,
}
impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        match self {
            Self::Busy => (
                StatusCode::TOO_MANY_REQUESTS,
                [(header::RETRY_AFTER, "1")],
                Json(json!({"code":"busy","error":"连接繁忙，请重试"})),
            )
                .into_response(),
            Self::Unauthorized => (
                StatusCode::UNAUTHORIZED,
                Json(json!({"code":"unauthorized","error":"访问凭据无效或已被撤销"})),
            )
                .into_response(),
            Self::Closed => StatusCode::FORBIDDEN.into_response(),
        }
    }
}
fn source_key(ip: IpAddr) -> IpAddr {
    match ip.to_canonical() {
        IpAddr::V6(addr) => IpAddr::V6(std::net::Ipv6Addr::from(
            u128::from(addr) & (u128::MAX << 64),
        )),
        v => v,
    }
}
impl Limits {
    fn admit(&self, ip: IpAddr, now: Instant) -> Result<(), Failure> {
        let mut r = self.rates.lock().unwrap();
        if !r.all.ready(now, 32, 24) {
            return Err(Failure::Busy);
        }
        if r.ips.len() >= 1024 && !r.ips.contains_key(&ip) {
            r.ips.retain(|_, s| {
                now.saturating_duration_since(s.bucket.at) < Duration::from_secs(60)
            });
            if r.ips.len() >= 1024 {
                return Err(Failure::Busy);
            }
        }
        let s = r.ips.entry(ip).or_insert_with(|| Source {
            bucket: Bucket::full(16, now),
            fail: 0,
            retry: now,
        });
        if now < s.retry || !s.bucket.ready(now, 16, 8) {
            return Err(Failure::Busy);
        }
        s.bucket.tokens -= 1.;
        r.all.tokens -= 1.;
        Ok(())
    }
    fn charge_failure(&self, ip: IpAddr, now: Instant, charge_bucket: bool) {
        let mut r = self.rates.lock().unwrap();
        if charge_bucket {
            let _ = r.all.ready(now, 32, 24);
            r.all.tokens = (r.all.tokens - 1.).max(0.);
            if r.ips.len() >= 1024 && !r.ips.contains_key(&ip) {
                r.ips.retain(|_, s| {
                    now.saturating_duration_since(s.bucket.at) < Duration::from_secs(60)
                });
            }
            if r.ips.len() < 1024 || r.ips.contains_key(&ip) {
                let s = r.ips.entry(ip).or_insert_with(|| Source {
                    bucket: Bucket::full(16, now),
                    fail: 0,
                    retry: now,
                });
                let _ = s.bucket.ready(now, 16, 8);
                s.bucket.tokens = (s.bucket.tokens - 1.).max(0.);
            }
        }
        if let Some(s) = r.ips.get_mut(&ip) {
            s.retry = now + Duration::from_millis((250u64 << s.fail.min(7)).min(30000));
            s.fail = s.fail.saturating_add(1);
        }
    }
    /// 每個憑據每分鐘最多在背景執行一次 `Store::touch`，不阻塞請求、不持鎖等待。
    fn schedule_touch(
        self: &Arc<Self>,
        store: &Arc<Store>,
        credential: &Credential,
        agent: Option<&str>,
    ) {
        let now = Instant::now();
        let mut touched = self.touched.lock().unwrap();
        if touched
            .get(&credential.id)
            .is_some_and(|last| now.saturating_duration_since(*last) < self.touch_interval)
        {
            return;
        }
        if touched.len() >= 1024 && !touched.contains_key(&credential.id) {
            let interval = self.touch_interval;
            touched.retain(|_, last| now.saturating_duration_since(*last) < interval);
            if touched.len() >= 1024 {
                if let Some(k) = touched.keys().next().cloned() {
                    touched.remove(&k);
                }
            }
        }
        let Ok(permit) = self.touch_permits.clone().try_acquire_owned() else {
            return;
        };
        touched.insert(credential.id.clone(), now);
        drop(touched);
        let store = store.clone();
        let cred = credential.clone();
        let agent = agent.map(|a| a.chars().take(300).collect::<String>());
        #[cfg(test)]
        let limits = self.clone();
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            store.touch(&cred, agent.as_deref());
            #[cfg(test)]
            limits
                .touches
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        });
    }
    async fn verify(
        self: &Arc<Self>,
        ip: IpAddr,
        token: &str,
        store: &Arc<Store>,
    ) -> Result<(Credential, bool), Failure> {
        if token.len() != 64 || !token.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Failure::Unauthorized);
        }
        let hash: [u8; 32] = Sha256::digest(token.as_bytes()).into();
        let revalidating = {
            let now = Instant::now();
            let cache = self.positive.lock().unwrap();
            if let Some(entry) = cache.get(&hash) {
                if entry.epoch == store.credential_epoch()
                    && now < entry.fresh_until
                    && entry.expires_at.is_none_or(|t| crate::storage::now() < t)
                {
                    return Ok((entry.credential.clone(), true));
                }
                true
            } else {
                false
            }
        };
        // 曾驗證成功的快取項目在 2 秒存活期滿或世代變更後重新驗證，成功不扣限流額度，僅失敗才計入。
        if !revalidating {
            self.admit(ip, Instant::now())?;
        }
        let wait = self
            .queue
            .clone()
            .try_acquire_owned()
            .map_err(|_| Failure::Busy)?;
        let scan = tokio::time::timeout(
            Duration::from_millis(100),
            self.scan.clone().acquire_owned(),
        )
        .await
        .map_err(|_| Failure::Busy)?
        .map_err(|_| Failure::Closed)?;
        drop(wait);
        let store = store.clone();
        let token = token.to_owned();
        let limits = self.clone();
        tokio::task::spawn_blocking(move || {
            let _scan = scan;
            let now = Instant::now();
            if revalidating {
                let state = {
                    let cache = limits.positive.lock().unwrap();
                    match cache.get(&hash) {
                        Some(entry)
                            if entry.epoch == store.credential_epoch()
                                && now < entry.fresh_until
                                && entry.expires_at.is_none_or(|t| crate::storage::now() < t) =>
                        {
                            Some(Some(entry.credential.clone()))
                        }
                        None => Some(None),
                        _ => None,
                    }
                };
                match state {
                    Some(Some(cred)) => return Ok((cred, true)),
                    Some(None)
                        if limits
                            .rates
                            .lock()
                            .unwrap()
                            .ips
                            .get(&ip)
                            .is_some_and(|s| now < s.retry) =>
                    {
                        return Err(Failure::Busy);
                    }
                    _ => {}
                }
            } else if limits
                .rates
                .lock()
                .unwrap()
                .ips
                .get(&ip)
                .is_some_and(|s| now < s.retry)
            {
                return Err(Failure::Busy);
            }
            #[cfg(test)]
            limits
                .scans
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let result = store.authenticate_versioned(&token);
            let Some((c, expiry, epoch)) = result else {
                if revalidating {
                    limits.positive.lock().unwrap().remove(&hash);
                }
                limits.charge_failure(ip, now, revalidating);
                return Err(Failure::Unauthorized);
            };
            if let Some(s) = limits.rates.lock().unwrap().ips.get_mut(&ip) {
                s.fail = 0;
                s.retry = now;
            }
            let fresh_until = Instant::now() + limits.positive_ttl;
            let mut cache = limits.positive.lock().unwrap();
            if cache.len() >= 1024 && !cache.contains_key(&hash) {
                let wall = crate::storage::now();
                cache.retain(|_, entry| {
                    entry.epoch == epoch
                        && now < entry.fresh_until
                        && entry.expires_at.is_none_or(|t| wall < t)
                });
            }
            if cache.len() >= 1024 && !cache.contains_key(&hash) {
                if let Some(k) = cache.keys().next().copied() {
                    cache.remove(&k);
                }
            }
            cache.insert(
                hash,
                CachedCredential {
                    credential: c.clone(),
                    expires_at: expiry,
                    epoch,
                    fresh_until,
                },
            );
            Ok((c, false))
        })
        .await
        .map_err(|_| Failure::Closed)?
    }
}
/// C 在 accept 後、TLS 前建立 Link，再交入 TLS 握手 future；D 不自行啟動 listener。
/// URL authority 由該世代的生效設定提供，絕不能取自請求 Host。
pub async fn serve_socket<I, E>(
    app: Router,
    link: Link,
    handshake: impl std::future::Future<Output = Result<I, E>>,
) -> anyhow::Result<()>
where
    I: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    E: std::error::Error + Send + Sync + 'static,
{
    use hyper_util::{
        rt::{TokioIo, TokioTimer},
        service::TowerToHyperService,
    };
    let tls = link
        .tls_permit()
        .map_err(|_| anyhow::anyhow!("附近连接繁忙"))?;
    let io = tokio::select! {biased;_=link.cancelled()=>return Ok(()),r=tokio::time::timeout(Duration::from_secs(5),handshake)=>r??};
    drop(tls);
    let service = app
        .layer(Extension(ConnectInfo(link.0.ingress)))
        .layer(Extension(link.clone()));
    let mut http = hyper::server::conn::http1::Builder::new();
    http.timer(TokioTimer::new())
        .header_read_timeout(Duration::from_secs(5))
        .max_buf_size(64 * 1024);
    let timed = super::nearby_io::IdleIo::new(io, link.0.activity.clone());
    tokio::select! {biased;_=link.cancelled()=>Ok(()),r=http.serve_connection(TokioIo::new(timed),TowerToHyperService::new(service)).with_upgrades()=>Ok(r?)}
}
/// 每個實體 socket 在 accept 時取得一次；所有 keep-alive 請求與升級工作共用。
#[derive(Clone)]
pub struct Link(Arc<LinkInner>);
struct LinkInner {
    limits: Arc<Limits>,
    ingress: Ingress,
    authorities: Arc<[Authority]>,
    closed: watch::Receiver<bool>,
    activity: Arc<super::nearby_io::Activity>,
    binding: Mutex<(Option<String>, Option<Lease>)>,
}
impl Link {
    pub fn accept(
        limits: Arc<Limits>,
        ingress: Ingress,
        authorities: Arc<[Authority]>,
        closed: watch::Receiver<bool>,
    ) -> Result<Self, Failure> {
        if authorities.is_empty()
            || authorities
                .iter()
                .any(|a| a.port_u16() != Some(ingress.local.port()) || a.as_str().contains('@'))
            || ingress.entry != Entry::NearbyTls
            || *closed.borrow()
        {
            return Err(Failure::Closed);
        }
        let lease = limits
            .pool
            .take(Kind::Pending, source_key(ingress.peer.ip()).to_string())?;
        Ok(Self(Arc::new(LinkInner {
            limits,
            ingress,
            authorities,
            closed,
            activity: Default::default(),
            binding: Mutex::new((None, Some(lease))),
        })))
    }
    pub(super) fn limits(&self) -> &Limits {
        &self.0.limits
    }
    pub fn tls_permit(&self) -> Result<impl Drop, Failure> {
        self.0.limits.pool.take(Kind::Tls, self.ip().to_string())
    }
    pub(super) fn ip(&self) -> IpAddr {
        source_key(self.0.ingress.peer.ip())
    }
    pub async fn cancelled(&self) {
        let mut rx = self.0.closed.clone();
        if !*rx.borrow() {
            let _ = rx.wait_for(|done| *done).await;
        }
    }
    pub(crate) fn first(&self) -> Result<Lease, Failure> {
        self.0.limits.pool.take(Kind::First, self.ip().to_string())
    }
    pub(crate) async fn authenticate(
        &self,
        token: &str,
        store: &Arc<Store>,
        ws: bool,
    ) -> Result<(Credential, impl Drop, bool), Failure> {
        let (c, hit) = self.0.limits.verify(self.ip(), token, store).await?;
        let mut b = self.0.binding.lock().unwrap();
        if b.0.as_ref().is_some_and(|id| id != &c.id) {
            return Err(Failure::Unauthorized);
        }
        let lease = self
            .0
            .limits
            .pool
            .take(if ws { Kind::Ws } else { Kind::Http }, c.id.clone())?;
        if b.0.is_none() {
            b.1 = Some(self.0.limits.pool.take(Kind::Tcp, c.id.clone())?);
            b.0 = Some(c.id.clone())
        }
        Ok((c, lease, hit))
    }
}
async fn boundary(req: Request, next: Next) -> Response {
    let Some(link) = req.extensions().get::<Link>().cloned() else {
        return Failure::Closed.into_response();
    };
    if req
        .extensions()
        .get::<ConnectInfo<Ingress>>()
        .is_none_or(|i| i.0 != link.0.ingress)
    {
        return Failure::Closed.into_response();
    }
    let path = req.uri().path();
    let headers = req.headers();
    let eq = |name| headers.get_all(name).iter().count() == 1;
    let host = headers
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .unwrap_or("");
    if !eq(header::HOST)
        || !link
            .0
            .authorities
            .iter()
            .any(|a| host.eq_ignore_ascii_case(a.as_str()))
        || headers.contains_key(header::ORIGIN)
            && (!eq(header::ORIGIN)
                || !headers[header::ORIGIN]
                    .to_str()
                    .ok()
                    .is_some_and(|v| v.eq_ignore_ascii_case(&format!("https://{host}"))))
    {
        return Failure::Closed.into_response();
    }
    if req.method() == Method::HEAD
        || req.method() == Method::OPTIONS
        || req.uri().authority().is_some()
        || path.contains('%')
        || path.split('/').any(|p| matches!(p, "." | ".."))
        || headers.contains_key(header::UPGRADE)
            && !(path == "/api/v1/events"
                || path.starts_with("/api/v1/sessions/") && path.ends_with("/stream"))
    {
        return StatusCode::NOT_FOUND.into_response();
    }
    if matches!(
        path,
        "/api/v1/system/service/impact"
            | "/api/v1/system/service/stop"
            | "/api/v1/system/service/uninstall"
    ) {
        return crate::update::lifecycle::denied();
    }
    if path == "/api/v1/system/connection-guidance"
        && matches!(*req.method(), Method::GET | Method::PATCH)
        || path == "/api/v1/system/connection-guidance/recheck" && req.method() == Method::POST
    {
        return direct_only();
    }
    if path == "/api/v1/pairings" && req.method() == Method::POST {
        let body = tokio::time::timeout(
            Duration::from_secs(5),
            axum::body::to_bytes(req.into_body(), 8192),
        )
        .await;
        return match body {
            Ok(Ok(b))
                if serde_json::from_slice::<serde_json::Map<String, serde_json::Value>>(&b)
                    .is_ok_and(|v| !v.contains_key("route")) =>
            {
                StatusCode::NOT_FOUND.into_response()
            }
            _ => direct_only(),
        };
    }
    if link.0.binding.lock().unwrap().0.is_some() && path.starts_with("/api/v1/pair/") {
        return close(Failure::Unauthorized);
    }
    let pairing = matches!(path, "/api/v1/pair/claim" | "/api/v1/pair/collect");
    tokio::select! {biased;_=link.cancelled()=>Failure::Closed.into_response(),r=async{if pairing{tokio::time::timeout(Duration::from_secs(5),next.run(req)).await.unwrap_or_else(|_|StatusCode::REQUEST_TIMEOUT.into_response())}else{next.run(req).await}}=>r}
}
fn direct_only() -> Response {
    crate::discovery::admin::denied()
}
fn close(e: Failure) -> Response {
    let mut r = e.into_response();
    r.headers_mut()
        .insert(header::CONNECTION, "close".parse().unwrap());
    r
}
async fn auth(
    State(state): State<Arc<AppState>>,
    Extension(l): Extension<Link>,
    mut req: Request,
    next: Next,
) -> Response {
    // Router 的 route_layer 也包到同一路徑的方法 fallback；不要為被拒絕的方法驗憑據。
    let upload = req.uri().path().ends_with("/uploads");
    if req.method() != if upload { Method::POST } else { Method::GET } {
        return StatusCode::METHOD_NOT_ALLOWED.into_response();
    }
    let token = req
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    let (c, _permit, _hit) = match l.authenticate(token, &state.store, false).await {
        Ok(v) => v,
        Err(Failure::Busy) => return Failure::Busy.into_response(),
        Err(e) => return close(e),
    };
    l.0.limits.schedule_touch(
        &state.store,
        &c,
        req.headers()
            .get(header::USER_AGENT)
            .and_then(|v| v.to_str().ok()),
    );
    if c.device {
        state.pairings.seen(&c.id);
    }
    req.extensions_mut()
        .insert(crate::auth::TokenId(c.id.clone()));
    req.extensions_mut().insert(c);
    // 已讀完標頭的 GET 不等上傳內容；慢查詢期間不是閒置 socket。
    let _work = (req.method() == Method::GET).then(|| l.0.activity.begin());
    next.run(req).await
}
async fn info(State(s): State<Arc<AppState>>) -> super::ApiResult<Json<serde_json::Value>> {
    let backend = s.store.backend_id().map_err(super::ApiError::bad)?;
    let identity = crate::identity::load(&s);
    Ok(Json(
        json!({"entry":"nearby","backendId":backend,"name":identity.name,"icon":identity.icon,"protocolVersion":1,"capabilities":{"connectionGuidance":false,"nearbyTlsPairing":crate::discovery::admin::PREVIEW,"terminal":true,"transcript":true,"subagents":true,"sessionUsage":true,"takeover":true}}),
    ))
}
pub fn router(state: Arc<AppState>) -> Router {
    let protected = Router::new()
        .route("/info", get(info))
        .route("/projects", get(super::projects))
        .route("/sessions", get(super::sessions))
        .route("/sessions/{id}", get(super::session))
        .route("/sessions/{id}/transcript", get(super::transcript))
        .route(
            "/sessions/{id}/transcript/image",
            get(super::transcript_image),
        )
        .route(
            "/sessions/{id}/subagents/{agent}/transcript/image",
            get(super::transcript_image),
        )
        .route(
            "/sessions/{id}/transcript/prompts",
            get(super::transcript_outline),
        )
        .route("/sessions/{id}/search", get(super::session_search))
        .route("/sessions/{id}/subagents", get(super::subagents))
        .route(
            "/sessions/{id}/subagents/{agent}/transcript",
            get(super::subagent_transcript),
        )
        .route("/sessions/{id}/usage", get(super::session_usage))
        .route("/sessions/{id}/shells", get(crate::shells::list))
        .route("/sessions/{id}/foreground", get(crate::shells::foreground))
        .route("/sessions/{id}/uploads", post(super::nearby_upload::upload))
        .route("/sessions/{id}/file", get(super::file_open))
        .route("/credential", get(super::credential))
        // 只讀記憶體裡的清單與設定，不同步、不寫檔；來源只回主機名稱（見 models::manifest_status）。
        .route("/models/manifest", get(super::models_manifest_status))
        .route_layer(axum::middleware::from_fn_with_state(state.clone(), auth));
    let api = protected
        .route("/events", get(crate::events::upgrade))
        .route("/sessions/{id}/stream", get(crate::stream::upgrade))
        .route("/pair/claim", post(super::claim_pairing))
        .route("/pair/collect", post(super::collect_pairing));
    Router::new()
        .nest("/api/v1", api)
        .layer(axum::extract::DefaultBodyLimit::max(64 * 1024))
        .layer(axum::middleware::from_fn(boundary))
        .layer(axum::middleware::from_fn(super::log_failures))
        .with_state(state)
}

#[cfg(test)]
mod tests;
