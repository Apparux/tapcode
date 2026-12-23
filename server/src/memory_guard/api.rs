//! 伺服器層設定與事件。守護程序不接觸資料庫、連線權限與推送器。

use super::{
    incidents::{Incident, Outcome},
    policy::Thresholds,
    protocol::{EventRecord, GuardMode, ThresholdConfig},
    supervisor::{GuardSupervisor, SupervisorConfig, SupervisorStatus},
    targets::RootOffer,
};
use crate::{
    http::{ApiError, ApiResult},
    storage::{now, Credential, Store},
    AppState,
};
use anyhow::Result;
use axum::{
    extract::{rejection::JsonRejection, Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Extension, Json,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    path::PathBuf,
    sync::{Arc, OnceLock},
};
use tokio::sync::{broadcast, watch, Mutex};

pub(crate) const RELAY_HEADER: &str = "x-tap-code-relay";
pub(crate) const FORBIDDEN: &str = "仅直接连接本机并完成授权后可更改内存保护设置";
const UNSUPPORTED: &str = "此系统暂不支持内存保护";

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiThresholds {
    available_percent: u8,
    cap_mib: u32,
    psi_some_percent: f64,
    psi_full_percent: f64,
    duration_sec: u64,
    pressure_duration_sec: u64,
}

impl Default for ApiThresholds {
    fn default() -> Self {
        let t = ThresholdConfig::default();
        Self {
            available_percent: t.low_available_percent,
            cap_mib: t.low_available_cap_mib,
            psi_some_percent: t.pressure_some_avg10,
            psi_full_percent: t.pressure_full_avg10,
            duration_sec: t.low_available_duration_secs,
            pressure_duration_sec: t.pressure_duration_secs,
        }
    }
}

impl ApiThresholds {
    fn wire(self) -> ThresholdConfig {
        ThresholdConfig {
            low_available_percent: self.available_percent,
            low_available_cap_mib: self.cap_mib,
            pressure_some_avg10: self.psi_some_percent,
            pressure_full_avg10: self.psi_full_percent,
            low_available_duration_secs: self.duration_sec,
            pressure_duration_secs: self.pressure_duration_sec,
        }
    }

    fn valid(self) -> bool {
        self.pressure_duration_sec == 10 && Thresholds::from(self.wire()).validate().is_ok()
    }
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    revision: u64,
    requested_mode: GuardMode,
    thresholds: ApiThresholds,
}

impl Settings {
    pub(crate) fn validate(&self) -> bool {
        self.thresholds.valid()
    }
    pub(crate) fn next(mut self) -> Option<Self> {
        self.revision = self.revision.checked_add(1)?;
        Some(self)
    }
    pub(crate) fn revision(&self) -> u64 {
        self.revision
    }
}

#[derive(Clone, Copy, Default)]
struct Platform {
    supported: bool,
    pidfd: bool,
    host_namespaces: bool,
}

impl Platform {
    fn detect() -> Self {
        let supported = crate::system::memory_guard_supported()
            && crate::system::memory_watermark().ok().is_some();
        #[cfg(target_os = "linux")]
        if supported {
            use crate::memory_guard::targets::Processes;
            use crate::system::guard::{Linux, PidFd};
            return Self {
                supported,
                pidfd: PidFd::probe(),
                host_namespaces: Linux.own_namespaces().is_some(),
            };
        }
        Self {
            supported,
            ..Self::default()
        }
    }

    fn auto(self) -> bool {
        self.supported && self.pidfd && self.host_namespaces && plugins().next().is_some()
    }
}

fn plugins() -> impl Iterator<Item = (&'static dyn crate::harness::cli::Cli, (u32, u32, u32))> {
    crate::harness::cli::CLIS
        .iter()
        .filter_map(|&plugin| Some((plugin, plugin.memory_guard_min_version()?)))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Sample {
    total_bytes: u64,
    available_bytes: u64,
    psi_some_avg10: Option<f64>,
    psi_full_avg10: Option<f64>,
    at: u64,
}

fn sample() -> Option<Sample> {
    let (total_bytes, available_bytes) = crate::system::memory_watermark().ok()?;
    let psi = crate::system::memory_pressure().ok();
    Some(Sample {
        total_bytes,
        available_bytes,
        psi_some_avg10: psi.map(|p| p.some_avg10),
        psi_full_avg10: psi.map(|p| p.full_avg10),
        at: now(),
    })
}

pub struct MemoryGuard {
    platform: Platform,
    supervisor: OnceLock<Arc<GuardSupervisor>>,
    /// 將保存與送交監督器的順序綁在一起。GET 不取這把鎖，可讀到「已保存，尚未生效」。
    applying: Arc<Mutex<()>>,
    pub(crate) changes: watch::Sender<()>,
    pub(crate) incidents: broadcast::Sender<Arc<Incident>>,
    sample: fn() -> Option<Sample>,
    #[cfg(test)]
    fake: OnceLock<Box<dyn FakeControl + Send + Sync>>,
}

impl Default for MemoryGuard {
    fn default() -> Self {
        Self {
            platform: Platform::default(),
            supervisor: OnceLock::new(),
            applying: Arc::new(Mutex::new(())),
            changes: watch::channel(()).0,
            incidents: broadcast::channel(64).0,
            sample: || None,
            #[cfg(test)]
            fake: OnceLock::new(),
        }
    }
}

impl MemoryGuard {
    pub fn open() -> Self {
        Self {
            platform: Platform::detect(),
            sample,
            ..Self::default()
        }
    }
    pub fn supported(&self) -> bool {
        self.platform.supported
    }
    pub fn supervisor(&self) -> Option<Arc<GuardSupervisor>> {
        self.supervisor.get().cloned()
    }

    /// 只建立一個監督器；關閉時保留可接設定的控制端，但不開 guard 子程序。
    pub fn start(state: &Arc<AppState>, data_dir: PathBuf, program: PathBuf) {
        let store = Arc::clone(&state.store);
        let mut shutdown = state.shutdown.subscribe();
        tokio::spawn(async move {
            let mut daily = tokio::time::interval(std::time::Duration::from_secs(24 * 60 * 60));
            daily.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = daily.tick() => {
                        let store = Arc::clone(&store);
                        if let Ok(Err(error)) = tokio::task::spawn_blocking(move || store.prune_memory_guard(now())).await {
                            crate::log_warn!("无法清理过期的内存保护事件：{error:#}");
                        }
                    }
                }
            }
        });
        let guard = &state.memory_guard;
        if !guard.supported() {
            return;
        }
        guard.supervisor.get_or_init(|| {
            let settings = state.store.memory_guard_settings().unwrap_or_else(|error| {
                crate::log_warn!("无法读取内存保护设置，本次保持关闭：{error:#}");
                Settings::default()
            });
            let mut config = SupervisorConfig::new(data_dir, program);
            config.thresholds = settings.thresholds.wire();
            config.settings_revision = Some(settings.revision);
            if settings.requested_mode != GuardMode::Auto || guard.platform.auto() {
                config.mode = settings.requested_mode;
            }
            let sink = EventSink::new(state);
            let runtime = tokio::runtime::Handle::current();
            config.persist_event = Some(Arc::new(move |record, replay| {
                sink.persist(&runtime, record, replay)
            }));
            let changes = guard.changes.clone();
            config.on_status = Some(Arc::new(move || {
                changes.send_replace(());
            }));
            Arc::new(GuardSupervisor::start(config))
        });
    }

    fn status(&self) -> SupervisorStatus {
        #[cfg(test)]
        if let Some(fake) = self.fake.get() {
            return fake.status();
        }
        self.supervisor
            .get()
            .map(|guard| guard.status())
            .unwrap_or_default()
    }

    fn apply(&self, settings: Settings) -> Result<()> {
        #[cfg(test)]
        if let Some(fake) = self.fake.get() {
            return fake.apply(settings);
        }
        if let Some(supervisor) = self.supervisor() {
            supervisor.set_config_revision(
                settings.requested_mode,
                settings.thresholds.wire(),
                settings.revision,
            )?;
        }
        Ok(())
    }
}

#[cfg(test)]
trait FakeControl {
    fn status(&self) -> SupervisorStatus;
    fn apply(&self, settings: Settings) -> Result<()>;
}

/// 監督器回呼不持有強指標 AppState，避免在監督執行緒上釋放持有監督器的最後一個指標。
struct EventSink {
    state: std::sync::Weak<AppState>,
    store: Arc<Store>,
    push: Arc<crate::push::Push>,
    changes: watch::Sender<()>,
    incidents: broadcast::Sender<Arc<Incident>>,
    notice_delay: std::time::Duration,
}

impl EventSink {
    fn new(state: &Arc<AppState>) -> Self {
        Self {
            state: Arc::downgrade(state),
            store: state.store.clone(),
            push: state.push.clone(),
            changes: state.memory_guard.changes.clone(),
            incidents: state.memory_guard.incidents.clone(),
            notice_delay: std::time::Duration::from_secs(8),
        }
    }

    fn persist(
        &self,
        runtime: &tokio::runtime::Handle,
        record: &EventRecord,
        replay: bool,
    ) -> Result<()> {
        let (incident, new_signaled) = self.ingest(record, now())?;
        if replay || now().saturating_sub(record.at_unix_ms) > 60 * 60 * 1000 {
            return Ok(());
        }
        if let Some(incident) = incident {
            let delay = if incident.outcome == Outcome::Signaled {
                if !new_signaled {
                    return Ok(());
                }
                Some(self.notice_delay)
            } else {
                None
            };
            let store = self.store.clone();
            let push = self.push.clone();
            runtime.spawn(async move {
                if let Some(delay) = delay {
                    tokio::time::sleep(delay).await;
                }
                // 在真正傳送時判斷可見性。前景頁面仍會收到上述事故事件。
                if push.quiet(now()) {
                    return;
                }
                let claim = tokio::task::spawn_blocking(move || {
                    store.claim_memory_guard_notice(&incident, now())
                })
                .await;
                match claim {
                    Ok(Ok(Some(incident))) if !push.quiet(now()) => {
                        push.dispatch(crate::push::Message::memory_guard(&incident))
                    }
                    Ok(Err(error)) => crate::log_warn!("无法记录内存保护通知：{error:#}"),
                    _ => {}
                }
            });
        }
        Ok(())
    }

    fn ingest(&self, record: &EventRecord, at: u64) -> Result<(Option<Arc<Incident>>, bool)> {
        let title = record.session_id.as_deref().and_then(|id| {
            let info = self.store.session(id).ok()?;
            let name = self.store.session_name(id);
            let topic = self.store.session_topic(id);
            Some(crate::push::display_title(
                &info,
                name.as_deref(),
                topic.as_deref(),
            ))
        });
        if matches!(
            record.stage,
            super::protocol::EventStage::TermSent
                | super::protocol::EventStage::KillSent
                | super::protocol::EventStage::Exited
        ) {
            if let (Some(id), Some(state)) = (record.session_id.as_deref(), self.state.upgrade()) {
                if let Some(runtime) = state.sessions.live.lock().unwrap().get(id).cloned() {
                    if record.pid.is_some() && runtime.pid == record.pid {
                        let is_non_team = runtime.info.lock().unwrap().team_id.is_none();
                        if is_non_team {
                            runtime
                                .hibernating
                                .store(true, std::sync::atomic::Ordering::Relaxed);
                            let mut info = runtime.info.lock().unwrap();
                            if !info.hibernated {
                                info.hibernated = true;
                                let _ = self.store.update_session(&info);
                            }
                            drop(info);
                            state.sessions.changed.notify_waiters();
                        }
                    }
                }
            }
        }
        let stored = self.store.record_memory_guard_event(record, title, at)?;
        if stored.inserted {
            crate::log_info!("内存保护事件：event={} incident={} stage={:?} trigger={:?} threshold={} rss={:?} pid={:?} startTicks={:?}",
            record.event_id, record.incident_id, record.stage, record.trigger_path,
            record.low_watermark_bytes, record.rss_bytes, record.pid, record.start_ticks);
        }
        if let Some(incident) = stored.changed.map(Arc::new) {
            let _ = self.incidents.send(incident.clone());
            self.changes.send_replace(());
            return Ok((Some(incident), stored.new_signaled));
        }
        Ok((None, false))
    }
}

pub(crate) fn relayed(headers: &HeaderMap) -> bool {
    headers.contains_key(RELAY_HEADER) || headers.contains_key(crate::devproxy::RELAYED_ORIGIN)
}

pub(crate) fn direct_writable(state: &AppState, credential: &Credential, relayed: bool) -> bool {
    !relayed
        && state.store.credential_exists(&credential.id)
        && !crate::servers::legacy_relay_credential(&state.store, credential)
}

pub(crate) fn writable(state: &AppState, credential: &Credential, relayed: bool) -> bool {
    if !state.store.credential_exists(&credential.id) {
        return false;
    }
    if !relayed && !crate::servers::legacy_relay_credential(&state.store, credential) {
        return true;
    }
    state.store.relay_admin_enabled()
}

fn partial(offers: impl IntoIterator<Item = RootOffer>) -> bool {
    offers.into_iter().any(|offer| match offer {
        RootOffer::NotifyOnly { .. } => true,
        RootOffer::Verified(root) => root.cli_version_unverified(),
    })
}

fn view(state: &AppState, writable: bool) -> Result<Value> {
    let guard = &state.memory_guard;
    // 先取已確認版本，避免把稍後才確認的新版本配到先前讀出的 SQLite 設定。
    let status = guard.status();
    let settings = state.store.memory_guard_settings()?;
    let supported = guard.supported();
    let auto = guard.platform.auto();
    let reading = supported.then(guard.sample).flatten();
    let effective = status.effective_settings_revision.or_else(|| {
        (settings.requested_mode == GuardMode::Off
            && status.effective_mode == GuardMode::Off
            && !status.running)
            .then_some(settings.revision)
    });
    let reason = if !supported {
        Some(UNSUPPORTED)
    } else if settings.requested_mode == GuardMode::Auto && !auto {
        Some("本机暂不支持自动结束，可选择仅提醒")
    } else if status.disabled_reason.is_some() {
        Some("内存保护守护程序无法启动，请查看日志")
    } else if status.degraded_reason.as_deref() == Some(super::supervisor::EVENT_STORAGE_DEGRADED) {
        Some(super::supervisor::EVENT_STORAGE_DEGRADED)
    } else if status.degraded_reason.is_some() {
        Some("内存保护守护程序异常，正在重试，请查看日志")
    } else if settings.requested_mode != GuardMode::Off && !status.synced {
        Some("守护程序未就绪")
    } else {
        None
    };
    let plugins: Vec<_> = plugins()
        .map(
            |(plugin, (a, b, c))| json!({"plugin": plugin.id(), "version": format!("{a}.{b}.{c}")}),
        )
        .collect();
    Ok(json!({
        "supported": supported, "reason": reason,
        "requestedMode": settings.requested_mode, "effectiveMode": status.effective_mode,
        "revision": settings.revision, "effectiveRevision": effective, "thresholds": settings.thresholds,
        "capabilities": {"supported": supported, "psi": reading.as_ref().is_some_and(|s| s.psi_some_avg10.is_some()),
            "pidfd": guard.platform.pidfd, "commandClassification": {"supported": supported && !plugins.is_empty(), "plugins": if supported { plugins } else { Vec::new() }},
            "isolatedWorkloads": false, "auto": auto, "partialNotifyOnly": auto && partial(state.sessions.memory_guard_roots()), "guardReady": status.synced, "writable": writable},
        "sample": reading, "lastIncident": state.store.memory_guard_incidents(None, now(), 1)?.pop(),
    }))
}

pub(crate) async fn state_json(state: Arc<AppState>, writable: bool) -> ApiResult<Value> {
    tokio::task::spawn_blocking(move || view(&state, writable))
        .await
        .map_err(ApiError::bad)?
        .map_err(|_| {
            ApiError(
                StatusCode::INTERNAL_SERVER_ERROR,
                "无法读取内存保护状态".into(),
            )
        })
}

pub(crate) async fn get(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
) -> ApiResult<Json<Value>> {
    let writable = writable(&state, &credential, relayed(&headers));
    state_json(state, writable).await.map(Json)
}

fn error(status: StatusCode, code: &str, message: &str) -> Response {
    (status, Json(json!({"code": code, "error": message}))).into_response()
}

pub(crate) fn denied() -> Response {
    error(
        StatusCode::FORBIDDEN,
        "direct_connection_required",
        FORBIDDEN,
    )
}

fn update(state: &AppState, credential: &Credential, relayed: bool, input: Settings) -> Response {
    let guard = &state.memory_guard;
    if !writable(state, credential, relayed) {
        return denied();
    }
    if !input.validate() {
        return error(
            StatusCode::BAD_REQUEST,
            "invalid_thresholds",
            "内存保护阈值有误",
        );
    }
    if input.requested_mode == GuardMode::Auto && !guard.platform.auto() {
        return error(
            StatusCode::BAD_REQUEST,
            "auto_unsupported",
            "本机暂不支持自动结束，可选择仅提醒",
        );
    }
    if input.requested_mode == GuardMode::Notify && !guard.supported() {
        return error(StatusCode::BAD_REQUEST, "unsupported", UNSUPPORTED);
    }
    let saved = match state.store.save_memory_guard_settings(input) {
        Ok(Some(saved)) => saved,
        Ok(None) => {
            return error(
                StatusCode::CONFLICT,
                "revision_conflict",
                "设置已变化，请刷新后重试",
            )
        }
        Err(err) => {
            crate::log_warn!("保存内存保护设置失败：{err:#}");
            return error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "save_failed",
                "无法保存内存保护设置",
            );
        }
    };
    crate::log_info!(
        "内存保护设置已保存：credential={} revision={} mode={}",
        credential.id,
        saved.revision,
        saved.requested_mode.as_str()
    );
    guard.changes.send_replace(());
    if let Err(err) = guard.apply(saved) {
        crate::log_warn!("内存保护设置尚未生效：{err:#}");
    }
    guard.changes.send_replace(());
    match view(state, true) {
        Ok(value) => Json(value).into_response(),
        Err(_) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "read_failed",
            "无法读取内存保护状态",
        ),
    }
}

pub(crate) async fn patch(
    State(state): State<Arc<AppState>>,
    Extension(credential): Extension<Credential>,
    headers: HeaderMap,
    body: Result<Json<Settings>, JsonRejection>,
) -> Response {
    let via_relay = relayed(&headers);
    if !writable(&state, &credential, via_relay) {
        return denied();
    }
    let Ok(Json(input)) = body else {
        return error(
            StatusCode::BAD_REQUEST,
            "invalid_thresholds",
            "内存保护阈值有误",
        );
    };
    // 排隊等版本的要求不佔用阻塞執行緒。即使 HTTP 連線中斷，已開始的保存仍會完成。
    let transaction = state.memory_guard.applying.clone().lock_owned().await;
    tokio::task::spawn_blocking(move || {
        let _transaction = transaction;
        update(&state, &credential, via_relay, input)
    })
    .await
    .unwrap_or_else(|_| {
        error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "save_failed",
            "无法保存内存保护设置",
        )
    })
}

pub(crate) async fn for_session(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> ApiResult<Json<Value>> {
    tokio::task::spawn_blocking(move || {
        state
            .store
            .session(&id)
            .map_err(|_| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))?;
        let incidents = state
            .store
            .memory_guard_incidents(Some(&id), now(), 200)
            .map_err(|_| {
                ApiError(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "无法读取内存保护事件".into(),
                )
            })?;
        Ok(Json(json!({"incidents": incidents})))
    })
    .await
    .map_err(ApiError::bad)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory_guard::protocol::EventStage;
    use futures_util::{SinkExt, StreamExt};
    use reqwest::{Client, Method};
    use std::{
        sync::{mpsc, Mutex},
        time::Duration,
    };
    use tokio_tungstenite::{
        tungstenite::{client::IntoClientRequest, Message},
        MaybeTlsStream, WebSocketStream,
    };

    type Socket = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

    struct Fixture {
        _dir: tempfile::TempDir,
        state: Arc<AppState>,
        token: String,
        address: std::net::SocketAddr,
        task: tokio::task::JoinHandle<()>,
    }

    impl Fixture {
        async fn new(configure: impl FnOnce(&mut MemoryGuard)) -> Self {
            let dir = tempfile::tempdir().unwrap();
            let mut state = AppState::for_test(dir.path());
            configure(&mut Arc::get_mut(&mut state).unwrap().memory_guard);
            let token = state.store.create_token("Fixture").unwrap()["token"]
                .as_str()
                .unwrap()
                .to_owned();
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let app = crate::http::router(state.clone(), None);
            let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
            Self {
                _dir: dir,
                state,
                token,
                address,
                task,
            }
        }

        fn request(&self, method: Method, path: &str) -> reqwest::RequestBuilder {
            Client::new()
                .request(method, format!("http://{}/api/v1{path}", self.address))
                .bearer_auth(&self.token)
        }

        async fn ws(&self, relay: bool) -> Socket {
            let mut request = format!("ws://{}/api/v1/events", self.address)
                .into_client_request()
                .unwrap();
            if relay {
                request
                    .headers_mut()
                    .insert(RELAY_HEADER, "1".parse().unwrap());
            }
            let (mut socket, _) = tokio_tungstenite::connect_async(request).await.unwrap();
            socket
                .send(Message::Text(
                    json!({"type":"auth","token":self.token}).to_string().into(),
                ))
                .await
                .unwrap();
            socket
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            self.task.abort();
        }
    }

    async fn event(socket: &mut Socket, kind: &str) -> Value {
        tokio::time::timeout(Duration::from_secs(6), async {
            loop {
                let message = socket.next().await.unwrap().unwrap();
                if let Message::Text(text) = message {
                    let value: Value = serde_json::from_str(&text).unwrap();
                    if value["type"] == kind {
                        return value;
                    }
                }
            }
        })
        .await
        .unwrap_or_else(|_| panic!("未收到 {kind}"))
    }

    async fn json_response(request: reqwest::RequestBuilder, expected: StatusCode) -> Value {
        let response = request.send().await.unwrap();
        let status = response.status();
        let body = response.bytes().await.unwrap();
        assert_eq!(status, expected, "{}", String::from_utf8_lossy(&body));
        serde_json::from_slice(&body).unwrap()
    }

    const SETTINGS: &str = "/system/memory-guard";

    trait JsonRequest {
        fn json(self, body: &Value) -> Self;
    }
    impl JsonRequest for reqwest::RequestBuilder {
        fn json(self, body: &Value) -> Self {
            self.header("content-type", "application/json")
                .body(body.to_string())
        }
    }

    fn request(revision: u64, mode: &str) -> Value {
        json!({"revision":revision,"requestedMode":mode,"thresholds":ApiThresholds::default()})
    }

    struct FakeGuard {
        status: Arc<Mutex<SupervisorStatus>>,
        applying: mpsc::Sender<Settings>,
        ack: Mutex<mpsc::Receiver<bool>>,
    }
    impl FakeControl for FakeGuard {
        fn status(&self) -> SupervisorStatus {
            self.status.lock().unwrap().clone()
        }
        fn apply(&self, input: Settings) -> Result<()> {
            self.applying.send(input)?;
            if !self
                .ack
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(5))?
            {
                anyhow::bail!("模拟确认超时");
            }
            *self.status.lock().unwrap() = SupervisorStatus {
                synced: input.requested_mode != GuardMode::Off,
                running: input.requested_mode != GuardMode::Off,
                effective_mode: input.requested_mode,
                effective_settings_revision: Some(input.revision),
                ..Default::default()
            };
            Ok(())
        }
    }

    #[tokio::test]
    async fn settings_disclose_saved_and_acknowledged_revisions_separately() {
        let status = Arc::new(Mutex::new(SupervisorStatus::default()));
        let (applying, started) = mpsc::channel();
        let (ack, result) = mpsc::channel();
        let fixture = Fixture::new(|guard| {
            guard.platform = Platform {
                supported: true,
                pidfd: false,
                host_namespaces: true,
            };
            assert!(guard
                .fake
                .set(Box::new(FakeGuard {
                    status: status.clone(),
                    applying,
                    ack: Mutex::new(result)
                }))
                .is_ok());
        })
        .await;
        let get = || fixture.request(Method::GET, SETTINGS);
        let off = json_response(get(), StatusCode::OK).await;
        assert_eq!(off["revision"], 0);
        assert_eq!(off["effectiveRevision"], 0);
        assert_eq!(off["requestedMode"], "off");
        assert_eq!(off["capabilities"]["guardReady"], false);
        assert_eq!(off["capabilities"]["writable"], true);
        let relay = json_response(get().header(RELAY_HEADER, "1"), StatusCode::OK).await;
        assert_eq!(relay["capabilities"]["writable"], false);

        let patch = || fixture.request(Method::PATCH, SETTINGS);
        let denied = json_response(
            patch()
                .header(RELAY_HEADER, "1")
                .json(&request(0, "notify")),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(denied["error"], FORBIDDEN);
        let anonymous = Client::new()
            .patch(format!("http://{}/api/v1{SETTINGS}", fixture.address))
            .json(&request(0, "notify"));
        assert_eq!(
            json_response(anonymous, StatusCode::FORBIDDEN).await["error"],
            FORBIDDEN
        );
        assert_eq!(
            json_response(patch().json(&request(0, "auto")), StatusCode::BAD_REQUEST).await["code"],
            "auto_unsupported"
        );
        for (field, invalid) in [
            ("availablePercent", json!(1)),
            ("capMib", json!(2049)),
            ("psiFullPercent", json!(26)),
            ("psiSomePercent", json!(101)),
            ("durationSec", json!(61)),
            ("pressureDurationSec", json!(11)),
            ("capMib", json!("128")),
        ] {
            let mut input = request(0, "notify");
            input["thresholds"][field] = invalid;
            assert_eq!(
                json_response(patch().json(&input), StatusCode::BAD_REQUEST).await["code"],
                "invalid_thresholds",
                "{field}"
            );
        }

        let saving = tokio::spawn(json_response(
            patch().json(&request(0, "notify")),
            StatusCode::OK,
        ));
        let (started, saved) = tokio::task::spawn_blocking(move || {
            let saved = started.recv_timeout(Duration::from_secs(4)).unwrap();
            (started, saved)
        })
        .await
        .unwrap();
        assert_eq!(saved.revision, 1);
        let pending = json_response(get(), StatusCode::OK).await;
        assert_eq!(pending["requestedMode"], "notify");
        assert_eq!(pending["effectiveMode"], "off");
        assert_eq!(pending["effectiveRevision"], Value::Null);
        ack.send(false).unwrap();
        assert_eq!(saving.await.unwrap()["effectiveRevision"], Value::Null);
        assert_eq!(
            json_response(patch().json(&request(0, "notify")), StatusCode::CONFLICT).await["error"],
            "设置已变化，请刷新后重试"
        );

        let saving = tokio::spawn(json_response(
            patch().json(&request(1, "notify")),
            StatusCode::OK,
        ));
        let (started, saved) = tokio::task::spawn_blocking(move || {
            let saved = started.recv_timeout(Duration::from_secs(4)).unwrap();
            (started, saved)
        })
        .await
        .unwrap();
        assert_eq!(saved.revision, 2);
        ack.send(true).unwrap();
        let applied = saving.await.unwrap();
        assert_eq!(applied["effectiveRevision"], 2);
        assert_eq!(applied["effectiveMode"], "notify");
        assert_eq!(applied["capabilities"]["guardReady"], true);

        let saving = tokio::spawn(json_response(
            patch().json(&request(2, "off")),
            StatusCode::OK,
        ));
        tokio::task::spawn_blocking(move || started.recv_timeout(Duration::from_secs(4)).unwrap())
            .await
            .unwrap();
        let pending = json_response(get(), StatusCode::OK).await;
        assert_eq!(pending["requestedMode"], "off");
        assert_eq!(pending["effectiveMode"], "notify");
        assert_eq!(pending["effectiveRevision"], 2);
        ack.send(true).unwrap();
        assert_eq!(saving.await.unwrap()["effectiveRevision"], 3);
        assert_eq!(
            fixture
                .state
                .store
                .setting("memory_guard.v1")
                .unwrap()
                .map(|text| serde_json::from_str::<Value>(&text).unwrap()["revision"].clone()),
            Some(json!(3))
        );
    }

    fn record(incident: &str, key: &str, stage: EventStage, at: u64) -> EventRecord {
        EventRecord {
            event_id: key.to_owned(),
            incident_id: incident.to_owned(),
            action_id: Some("action".into()),
            stage,
            boot_id: "boot-fixture".into(),
            at_boottime_ms: 45,
            at_unix_ms: at,
            trigger_path: Some("criticalLowAvailable".into()),
            total_bytes: 2000,
            available_bytes: 50,
            low_watermark_bytes: 200,
            session_id: Some("owner".into()),
            pid: Some(500),
            start_ticks: Some(42),
            process_name: Some("py\nthon3".into()),
            rss_bytes: Some(1 << 30),
            after_kill: Some(false),
            detail: None,
        }
    }

    #[tokio::test]
    async fn incidents_are_committed_before_streaming_and_replayed_without_more_notices() {
        let fixture = Fixture::new(|guard| guard.platform.supported = true).await;
        let store = &fixture.state.store;
        let project = store
            .add_project("Fixture", fixture._dir.path().to_str().unwrap())
            .unwrap();
        let info = serde_json::from_value(json!({"id":"owner","projectId":project.id,"title":"Fixture","agent":"shell","executable":"/bin/sh","args":[],"createdAt":1,"status":"stopped"})).unwrap();
        store.save_session(&info).unwrap();
        let mut direct = fixture.ws(false).await;
        let mut relay = fixture.ws(true).await;
        assert_eq!(
            event(&mut direct, "memory-guard-incidents").await["incidents"],
            json!([])
        );
        assert_eq!(
            event(&mut relay, "memory-guard-incidents").await["incidents"],
            json!([])
        );
        for (socket, writable) in [(&mut direct, true), (&mut relay, false)] {
            assert_eq!(
                event(socket, "memory-guard-state").await["state"]["capabilities"]["writable"],
                writable
            );
        }
        let at = now();
        let sink = EventSink::new(&fixture.state);
        let intent = record("fixture", "intent", EventStage::Intent, at - 10);
        assert!(sink.ingest(&intent, at).unwrap().0.is_none());
        let signaled = record("fixture", "term", EventStage::TermSent, at - 5);
        assert!(sink.ingest(&signaled, at).unwrap().0.is_some());
        assert!(sink.ingest(&signaled, at).unwrap().0.is_none());
        assert_eq!(
            event(&mut direct, "memory-guard").await["incident"]["outcome"],
            "signaled"
        );
        let session = || fixture.request(Method::GET, "/sessions/owner/memory-guard");
        assert_eq!(
            json_response(session(), StatusCode::OK).await["incidents"][0]["at"],
            at - 10
        );
        let exited = record("fixture", "exit", EventStage::Exited, at);
        assert!(sink.ingest(&exited, at).unwrap().0.is_some());
        let late = record("fixture", "late", EventStage::TermSent, at + 1);
        assert!(sink.ingest(&late, at + 1).unwrap().0.is_none());
        let update = event(&mut direct, "memory-guard").await;
        assert_eq!(update["incident"]["outcome"], "killed");
        assert_eq!(update["incident"]["processName"], "python3");
        assert_eq!(update["incident"]["triggerReason"], "critical_low");
        assert_eq!(update["incident"]["updatedAt"], at);
        let last = json_response(fixture.request(Method::GET, SETTINGS), StatusCode::OK).await;
        assert_eq!(last["lastIncident"], update["incident"]);
        assert_eq!(
            json_response(session(), StatusCode::OK).await["incidents"],
            json!([update["incident"]])
        );
        assert_eq!(
            event(&mut fixture.ws(false).await, "memory-guard-incidents").await["incidents"],
            json!([update["incident"]])
        );
        assert_eq!(
            fixture
                .request(Method::GET, "/sessions/missing/memory-guard")
                .send()
                .await
                .unwrap()
                .status(),
            StatusCode::NOT_FOUND
        );
        let reopened = crate::storage::Store::open(&fixture._dir.path().join("data")).unwrap();
        let notice = reopened
            .record_memory_guard_event(&exited, None, at)
            .unwrap();
        assert!(!notice.inserted);
    }

    #[tokio::test]
    async fn push_stream_receives_one_notice_per_incident() {
        let fixture = Fixture::new(|_| {}).await;
        let mut response = fixture
            .request(Method::GET, "/push/stream")
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let mut buffer = Vec::new();
        async fn next(response: &mut reqwest::Response, buffer: &mut Vec<u8>) -> Value {
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
                        let line = String::from_utf8_lossy(&buffer[..end]).into_owned();
                        buffer.drain(..=end);
                        if let Some(data) = line.strip_prefix("data:") {
                            return serde_json::from_str::<Value>(data.trim()).unwrap();
                        }
                    }
                    buffer.extend_from_slice(&response.chunk().await.unwrap().unwrap());
                }
            })
            .await
            .unwrap()
        }
        let runtime = tokio::runtime::Handle::current();
        let mut sink = EventSink::new(&fixture.state);
        let at = now();
        let first = record("first", "term", EventStage::TermSent, at);
        sink.persist(&runtime, &first, false).unwrap();
        let finished = record("first", "exit", EventStage::Exited, at + 1);
        sink.persist(&runtime, &finished, false).unwrap();
        let notice = next(&mut response, &mut buffer).await;
        assert_eq!(notice["tag"], "memory-guard-first");
        assert!(notice["body"].as_str().unwrap().contains("已结束 python3"));
        sink.persist(&runtime, &finished, false).unwrap();
        sink.persist(
            &runtime,
            &record("replayed", "replayed", EventStage::Exited, at),
            true,
        )
        .unwrap();
        assert!(fixture
            .state
            .store
            .memory_guard_incidents(None, at, 200)
            .unwrap()
            .iter()
            .any(|item| item.incident_id == "replayed"));

        // 沒有終態才在等待後通知，之後的終態只更新卡片。
        sink.notice_delay = Duration::ZERO;
        sink.persist(
            &runtime,
            &record("pending", "pending", EventStage::TermSent, at),
            false,
        )
        .unwrap();
        let notice = next(&mut response, &mut buffer).await;
        assert_eq!(notice["tag"], "memory-guard-pending");
        assert_eq!(notice["body"], "已请求结束 python3，尚未确认退出。");
        sink.persist(
            &runtime,
            &record("pending", "pending-exit", EventStage::Exited, at + 1),
            false,
        )
        .unwrap();

        // 無候選是機器提醒；稍後真的結束程序時，以同一通知識別補上結果。
        let mut machine = record("upgrade", "none", EventStage::NoCandidate, at);
        machine.session_id = None;
        sink.persist(&runtime, &machine, false).unwrap();
        let initial = next(&mut response, &mut buffer).await;
        assert_eq!(initial["tag"], "memory-guard-upgrade");
        assert_eq!(initial["url"], "/");
        sink.persist(
            &runtime,
            &record("upgrade", "confirmed", EventStage::Exited, at + 1),
            false,
        )
        .unwrap();
        let upgraded = next(&mut response, &mut buffer).await;
        assert_eq!(upgraded["tag"], initial["tag"]);
        assert_eq!(upgraded["url"], "/#/s/owner");
        assert!(upgraded["body"]
            .as_str()
            .unwrap()
            .contains("已结束 python3"));
        let rows: u32 = fixture
            .state
            .store
            .0
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM memory_guard_notices", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(rows, 3);

        let mut budget = record("budget", "budget-notice", EventStage::NotifyOnly, at);
        budget.detail = Some("actionBudgetExhausted".into());
        sink.persist(&runtime, &budget, false).unwrap();
        assert_eq!(
            next(&mut response, &mut buffer).await["body"],
            "本机内存不足，十分钟内已达到自动结束上限，本次仅提醒。"
        );
    }

    #[test]
    fn partial_only_counts_missing_proof_or_unsupported_cli_versions() {
        use crate::memory_guard::targets::{Identity, Root, RootKind, StartupRoot};
        let root = |kind, version: Option<&str>| {
            RootOffer::Verified(Root {
                startup: StartupRoot {
                    session_id: "fixture".into(),
                    boot_id: uuid::Uuid::nil(),
                    run_generation: uuid::Uuid::nil(),
                    identity: Identity {
                        pid: 5,
                        ppid: 4,
                        start_ticks: 2,
                        uids: [1; 4],
                        namespaces: [(1, 2); 7],
                        cgroup: String::new(),
                        exe: "fixture".into(),
                        exe_path: None,
                        image: (3, 4),
                        exec_layout: (5, 6),
                    },
                },
                owner_session_id: "fixture".into(),
                kind,
                agent: version.map(|_| "codex".into()),
                version: version.map(str::to_owned),
            })
        };
        assert!(!partial([
            root(RootKind::Terminal, None),
            root(RootKind::Protected, None),
            root(RootKind::Cli, Some("0.170.0"))
        ]));
        assert!(partial([root(RootKind::Cli, Some("0.169.0"))]));
        assert!(partial([RootOffer::NotifyOnly {
            session_id: "fixture".into()
        }]));
    }

    #[tokio::test]
    async fn origin_and_legacy_server_pairing_are_read_only() {
        let fixture = Fixture::new(|_| {}).await;
        let relayed = json_response(
            fixture
                .request(Method::GET, SETTINGS)
                .header(crate::devproxy::RELAYED_ORIGIN, "https://example.test"),
            StatusCode::OK,
        )
        .await;
        assert_eq!(relayed["capabilities"]["writable"], false);
        let store = &fixture.state.store;
        let credential = store.authenticate(&fixture.token).unwrap();
        let legacy = store
            .create_device(&credential.id, "旧服务器 上的 Tap-Code", None)
            .unwrap();
        let token = legacy["secret"].as_str().unwrap();
        let relayed = json_response(
            Client::new()
                .get(format!("http://{}/api/v1{SETTINGS}", fixture.address))
                .bearer_auth(token),
            StatusCode::OK,
        )
        .await;
        assert_eq!(relayed["capabilities"]["writable"], false);
        let update = Client::new()
            .patch(format!("http://{}/api/v1{SETTINGS}", fixture.address))
            .bearer_auth(token)
            .json(&request(0, "off"));
        assert_eq!(
            json_response(update, StatusCode::FORBIDDEN).await["error"],
            FORBIDDEN
        );
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn startup_keeps_off_and_saved_unsupported_auto_from_spawning_a_child() {
        for auto in [false, true] {
            let fixture = Fixture::new(|guard| guard.platform.supported = true).await;
            if auto {
                let settings = serde_json::from_value(request(0, "auto")).unwrap();
                assert!(fixture
                    .state
                    .store
                    .save_memory_guard_settings(settings)
                    .unwrap()
                    .is_some());
            }
            let path = fixture._dir.path();
            MemoryGuard::start(
                &fixture.state,
                path.join("data"),
                path.join("must-not-execute"),
            );
            let supervisor = fixture.state.memory_guard.supervisor().unwrap();
            // 同步命令排在初始啟動判斷之後，作為無需 sleep 的屏障。
            supervisor.replace_roots(Vec::new()).unwrap();
            let status = supervisor.status();
            supervisor.shutdown();
            assert!(!status.running);
            assert!(status.disabled_reason.is_none());
            assert!(!super::super::store::guard_dir(&path.join("data"))
                .join("guard.lock")
                .exists());
        }
    }

    #[test]
    fn event_and_incident_retention_uses_both_age_and_count() {
        let directory = tempfile::tempdir().unwrap();
        let store = crate::storage::Store::open(directory.path()).unwrap();
        let month = 30 * 24 * 60 * 60 * 1000;
        let at = month * 2;
        let old = record("old", "old", EventStage::NoCandidate, at - month - 1);
        assert!(
            store
                .record_memory_guard_event(&old, None, at - 2)
                .unwrap()
                .inserted
        );
        store.prune_memory_guard(at).unwrap();
        assert!(store
            .memory_guard_incidents(None, at, 200)
            .unwrap()
            .is_empty());
        assert!(
            !store
                .record_memory_guard_event(&old, None, at)
                .unwrap()
                .inserted
        );
        for n in 0..205 {
            let key = format!("new-{n}");
            let record = record(&key, &key, EventStage::NotifyOnly, at + n);
            assert!(
                store
                    .record_memory_guard_event(&record, None, at + n)
                    .unwrap()
                    .inserted
            );
        }
        let items = store.memory_guard_incidents(None, at + 205, 300).unwrap();
        assert_eq!(items.len(), 200);
        assert_eq!(items.first().unwrap().incident_id, "new-204");
        assert_eq!(items.last().unwrap().incident_id, "new-5");
        let conn = store.0.lock().unwrap();
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM memory_guard_events", [], |r| r
                .get::<_, u32>(0))
                .unwrap(),
            200
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM memory_guard_incidents", [], |r| r
                .get::<_, u32>(0))
                .unwrap(),
            200
        );
    }

    #[tokio::test]
    async fn unsupported_platform_advertises_interface_and_rejects_auto() {
        let fixture = Fixture::new(|_| {}).await;
        let info = json_response(fixture.request(Method::GET, "/info"), StatusCode::OK).await;
        assert_eq!(info["capabilities"]["memoryGuard"], true);
        let status = json_response(fixture.request(Method::GET, SETTINGS), StatusCode::OK).await;
        assert_eq!(status["supported"], false);
        assert_eq!(status["reason"], UNSUPPORTED);
        assert_eq!(status["sample"], Value::Null);
        assert_eq!(
            json_response(
                fixture
                    .request(Method::PATCH, SETTINGS)
                    .json(&request(0, "auto")),
                StatusCode::BAD_REQUEST
            )
            .await["code"],
            "auto_unsupported"
        );
    }
}
