//! 「全部更新」：使用者確認一次，依序檢查、下載、套用執行內核與網頁版。
//!
//! - 進度與結果存在資料目錄的 `update-all.json`，每次換步驟都先寫檔再動作；後端重啟後由 [`resume`] 接著做。
//! - 執行內核照舊交給部署腳本在服務外換上（`Updater::launch_apply`），同一筆最多啟動一次：只有 `step` 還在檢查或
//!   下載時才可能啟動，啟動前先把 `step` 寫成 `apply_core`。
//! - 網頁版在執行內核這一步結束之後，照正在執行的執行內核重新判斷相容才換上（`WebUpdater::selected_state`）。
//! - 執行期間 [`Gate`] 擋下手動的更新、重啟與切換頻道。

use super::web::{CoreSide, Selected, WebCandidate, WebCompat, WebView, DEPLOY_BUSY};
use super::*;
use crate::AppState;
use axum::{
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use std::{
    future::Future,
    sync::{atomic::Ordering::Relaxed, MutexGuard},
};

const FILE: &str = "update-all.json";
/// 狀態檔的格式版本；不認得的當成沒有紀錄。
const FORMAT: u32 = 1;
/// 套用執行內核之前，沒有任何進展多久就放棄（包含後端停著的時間）。
const STALE: Duration = Duration::from_secs(30 * 60);
/// 執行內核換好之後，停機多久以內仍補做網頁版。
const WEB_WINDOW: Duration = Duration::from_secs(24 * 60 * 60);
/// 等部署腳本結束最多多久（腳本等部署鎖最多 20 分鐘）。
const CORE_WAIT: Duration = Duration::from_secs(30 * 60);
/// 部署腳本已成功結束，等新版本的後端啟動最多多久。
const BOOT_WAIT: Duration = Duration::from_secs(60);
/// 部署鎖被別的部署拿著時重試多久。
const LOCK_WAIT: Duration = Duration::from_secs(120);
/// 結果保留多久。
const KEEP: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// 下載進行中多久更新一次狀態檔的時間（停機多久從它算起）。
const HEARTBEAT: Duration = Duration::from_secs(60);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|error| error.into_inner())
}

/// 手動操作與「全部更新」的互斥：手動操作拿著 `manual` 的守衛做完；「全部更新」開始時拿到守衛才設 `running`，
/// 所以不會在手動操作做到一半時開始。
#[derive(Default)]
pub(super) struct Gate {
    manual: Mutex<()>,
    running: AtomicBool,
}

impl Gate {
    pub(super) fn manual(&self) -> Result<MutexGuard<'_, ()>, String> {
        let guard = lock(&self.manual);
        if self.running() {
            return Err("正在执行全部更新".into());
        }
        Ok(guard)
    }

    pub(super) fn running(&self) -> bool {
        self.running.load(std::sync::atomic::Ordering::SeqCst)
    }

    fn set(&self, running: bool) {
        self.running
            .store(running, std::sync::atomic::Ordering::SeqCst);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum RunState {
    Running,
    Succeeded,
    Partial,
    Failed,
    Cancelled,
    Expired,
    UpToDate,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Step {
    Check,
    Download,
    ApplyCore,
    WaitCore,
    ApplyWeb,
    Done,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum ItemState {
    Pending,
    Downloading,
    Ready,
    Applying,
    Succeeded,
    Failed,
    Skipped,
}

/// 執行內核或網頁版這一項。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Item {
    state: ItemState,
    #[serde(default)]
    from: Option<String>,
    #[serde(default)]
    to: Option<String>,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    error: Option<String>,
}

impl Item {
    fn pending() -> Self {
        Self {
            state: ItemState::Pending,
            from: None,
            to: None,
            code: None,
            error: None,
        }
    }

    fn settled(&self) -> bool {
        matches!(
            self.state,
            ItemState::Succeeded | ItemState::Failed | ItemState::Skipped
        )
    }

    fn end(&mut self, state: ItemState, code: &str, error: impl Into<String>) {
        self.state = state;
        self.code = Some(code.into());
        self.error = Some(error.into()).filter(|error| !error.is_empty());
    }

    fn fail(&mut self, code: &str, error: impl Into<String>) {
        self.end(ItemState::Failed, code, error);
    }

    fn skip(&mut self, code: &str, error: impl Into<String>) {
        self.end(ItemState::Skipped, code, error);
    }

    fn succeed(&mut self) {
        self.state = ItemState::Succeeded;
        self.code = None;
        self.error = None;
    }
}

/// 套用的後果；使用者確認的與實際的都用這一份比。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Effects {
    restart: bool,
    unheld_sessions: usize,
    migrate: bool,
    channel_switch: bool,
}

impl Effects {
    /// 比使用者確認的更重：原本不會發生的事變成會發生，或會結束更多會話。
    fn exceeds(&self, confirmed: &Self) -> bool {
        (self.restart && !confirmed.restart)
            || (self.migrate && !confirmed.migrate)
            || (self.channel_switch && !confirmed.channel_switch)
            || self.unheld_sessions > confirmed.unheld_sessions
    }
}

/// 選定要換上的執行內核。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CoreTarget {
    candidate: Candidate,
    channel: String,
    channel_switch: bool,
    /// 換上時要不要重啟（真的啟動前再算一次）
    restart: bool,
}

impl CoreTarget {
    fn side(&self) -> CoreSide {
        CoreSide {
            level: self
                .candidate
                .info
                .core_api_level
                .unwrap_or(crate::compat::CORE_API_LEVEL),
            min_client: self.candidate.info.min_client_level.unwrap_or(1),
            version: Some(self.candidate.version.clone()),
        }
    }
}

/// 一次「全部更新」。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Run {
    format: u32,
    id: String,
    request_id: String,
    started_at: u64,
    updated_at: u64,
    state: RunState,
    step: Step,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    error: Option<String>,
    core: Item,
    web: Item,
    confirmed: Effects,
    /// 啟動時會因重啟而結束的會話：重啟前多出新的就停下
    sessions: Vec<String>,
    #[serde(default)]
    core_target: Option<CoreTarget>,
    #[serde(default)]
    web_target: Option<WebCandidate>,
    /// 執行內核的包帶著要換上的網頁版
    #[serde(default)]
    bundled: bool,
    /// 開始交給部署腳本的時間
    #[serde(default)]
    applied_at: Option<u64>,
    /// 部署腳本那項工作的開始時間（`Job::started_at`）
    #[serde(default)]
    job: Option<u64>,
    #[serde(default)]
    cancel: bool,
}

impl Run {
    fn running(&self) -> bool {
        self.state == RunState::Running
    }

    /// 還沒有套用任何一項。
    fn cancellable(&self) -> bool {
        self.running() && !self.cancel && self.cancellable_step()
    }

    fn cancellable_step(&self) -> bool {
        matches!(self.step, Step::Check | Step::Download)
    }

    /// 還沒有結果的項目一併結束。
    fn skip_open(&mut self, code: &str) {
        for item in [&mut self.core, &mut self.web] {
            if !item.settled() {
                item.skip(code, "");
            }
        }
    }

    /// 照兩項的結果得出整體的結果，代碼與說明用沒有成功的那一項（執行內核優先）。
    fn conclude(&mut self) {
        let failed = [&self.core, &self.web]
            .into_iter()
            .find(|item| item.state == ItemState::Failed)
            .map(|item| (item.code.clone(), item.error.clone()));
        let succeeded = [&self.core, &self.web]
            .iter()
            .any(|item| item.state == ItemState::Succeeded);
        self.state = match (&failed, succeeded) {
            (Some(_), true) => RunState::Partial,
            (Some(_), false) => RunState::Failed,
            (None, true) => RunState::Succeeded,
            (None, false) => RunState::UpToDate,
        };
        (self.code, self.error) = failed.unwrap_or_default();
    }
}

/// 請求被拒絕（還沒有開始，或不能取消）。
#[derive(Debug)]
pub struct Rejection {
    status: StatusCode,
    code: &'static str,
    error: String,
    plan: Option<Value>,
}

impl Rejection {
    fn new(status: StatusCode, code: &'static str, error: impl Into<String>) -> Self {
        Self {
            status,
            code,
            error: error.into(),
            plan: None,
        }
    }

    fn conflict(code: &'static str, error: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, error)
    }

    pub(crate) fn denied() -> Self {
        Self::new(
            StatusCode::FORBIDDEN,
            "direct_connection_required",
            "全部更新仅限直接连接操作",
        )
    }
}

impl IntoResponse for Rejection {
    fn into_response(self) -> Response {
        let mut body = json!({ "code": self.code, "error": self.error });
        if let Some(plan) = self.plan {
            body["plan"] = plan;
        }
        (
            self.status,
            [(header::CACHE_CONTROL, "no-store")],
            Json(body),
        )
            .into_response()
    }
}

/// 進度與結果（記憶體裡的一份與狀態檔一致）。
pub(super) struct Control {
    data: PathBuf,
    run: Mutex<Option<Run>>,
    /// 這個程序啟動時正在用的執行內核版本：部署腳本換過 `current` 之後，才分得出後端重啟了沒有
    booted: OnceLock<Option<String>>,
}

impl Control {
    pub(super) fn open(data: &Path) -> Self {
        let run = fs::read(data.join(FILE))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Run>(&bytes).ok())
            .filter(|run| run.format == FORMAT);
        Self {
            data: data.to_path_buf(),
            run: Mutex::new(run),
            booted: OnceLock::new(),
        }
    }

    fn current(&self) -> Option<Run> {
        lock(&self.run).clone()
    }

    fn save(&self, run: &Run) -> Result<(), String> {
        let bytes = serde_json::to_vec_pretty(run).map_err(|error| error.to_string())?;
        web::write_private_atomic(&self.data, FILE, &bytes)
            .map_err(|error| format!("无法保存更新进度：{error}"))
    }

    /// 改目前這一筆並寫檔。寫不進去時記憶體裡的照樣更新，由呼叫的人決定能不能繼續。
    fn edit(&self, change: impl FnOnce(&mut Run)) -> Result<(), String> {
        let mut slot = lock(&self.run);
        let Some(run) = slot.as_mut() else {
            return Err("更新记录不存在".into());
        };
        change(run);
        run.updated_at = now_ms();
        self.save(run)
    }

    /// 進到會改變現況的步驟：已要求取消時不進去（`Ok(false)`）；寫不進狀態檔時不進去，否則重啟後可能再做一次。
    fn enter(&self, step: Step, change: impl FnOnce(&mut Run)) -> Result<bool, String> {
        let mut slot = lock(&self.run);
        let run = slot.as_ref().ok_or("更新记录不存在")?;
        if run.cancel && run.cancellable_step() {
            return Ok(false);
        }
        let mut next = run.clone();
        next.step = step;
        next.updated_at = now_ms();
        change(&mut next);
        self.save(&next)?;
        *slot = Some(next);
        Ok(true)
    }
}

/// 網頁版這一次怎麼做。
#[derive(Debug, Clone)]
enum WebChoice {
    /// 不由後端更新（macOS、Windows，或指定了靜態網頁資料夾）
    NotManaged,
    /// 沒有更新的
    Nothing,
    Fetch {
        candidate: Box<WebCandidate>,
        channel_switch: bool,
    },
    /// 執行內核的包帶的那一份就夠新；`candidate` 是頻道上的那一份，換過執行內核後再比一次
    Bundled {
        version: String,
        candidate: Option<Box<WebCandidate>>,
    },
    /// 連換上之後的執行內核都配不上（代碼與原因）
    Unfit {
        code: &'static str,
        version: String,
        reason: String,
    },
}

/// 這一次要換上什麼。
struct Choice {
    core: Option<CoreTarget>,
    /// 執行內核不能換的原因：它要求更新的網頁版，但沒有可以一起換上的
    core_refused: Option<(CoreTarget, String)>,
    web: WebChoice,
    /// 執行內核要求更新的網頁版：網頁版下載不成功時執行內核也不換
    web_required: bool,
    view: WebView,
}

fn fit_reason(candidate: &WebCandidate, compat: WebCompat, core: Option<&CoreTarget>) -> String {
    let version = &candidate.release.version;
    if compat == WebCompat::ClientTooOld {
        let core = core.map_or("", |core| core.candidate.version.as_str());
        return format!("网页客户端 {version} 版本过旧，不能与执行内核 {core} 一起使用");
    }
    let min = candidate
        .release
        .min_core_version
        .as_deref()
        .or(candidate.release.min_core.as_deref());
    web::compat_reason(compat, version, min).unwrap_or_default()
}

/// 照換上 `core` 之後的情形（`view` 已照它判斷相容）決定網頁版怎麼做。
fn choose_web(core: Option<&CoreTarget>, view: &WebView) -> WebChoice {
    if !view.managed {
        return WebChoice::NotManaged;
    }
    // 執行內核的包帶的網頁版比正在提供的新：部署腳本會一起換上。
    let bundled = core
        .and_then(|core| core.candidate.info.web_version.as_deref())
        .filter(|bundled| web::web_newer(bundled, view.version.as_deref()));
    let from_bundle = |version: &str, candidate| WebChoice::Bundled {
        version: version.to_string(),
        candidate,
    };
    let Some((candidate, offer, compat)) = view.latest.as_ref().filter(|(_, offer, _)| offer.newer)
    else {
        return bundled.map_or(WebChoice::Nothing, |version| from_bundle(version, None));
    };
    let same_line =
        core.is_some_and(|core| core.channel == view.channel.as_str()) && !offer.channel_switch;
    if let Some(version) = bundled {
        if same_line && !web::web_newer(&candidate.release.version, Some(version)) {
            return from_bundle(version, Some(Box::new(candidate.clone())));
        }
    }
    match compat {
        WebCompat::Ok => WebChoice::Fetch {
            candidate: Box::new(candidate.clone()),
            channel_switch: offer.channel_switch,
        },
        _ if bundled.is_some() => from_bundle(bundled.unwrap_or_default(), None),
        compat => WebChoice::Unfit {
            code: if *compat == WebCompat::ClientTooOld {
                "web_required"
            } else {
                "core_too_old"
            },
            version: candidate.release.version.clone(),
            reason: fit_reason(candidate, *compat, core),
        },
    }
}

/// `view` 照給它的執行內核（None 是正在執行的）讀網頁版的現況。
fn choose(core: Option<CoreTarget>, view: impl Fn(Option<&CoreSide>) -> WebView) -> Choice {
    if let Some(core) = core {
        let side = core.side();
        let seen = view(Some(&side));
        let web = choose_web(Some(&core), &seen);
        // 新的執行內核不再支援正在提供的網頁版：一定要有可以一起換上的，否則換完之後頁面不能用。
        let needs_web = seen.managed
            && seen.version.is_some()
            && seen.client_api_level.unwrap_or(1) < side.min_client;
        let has_web = matches!(web, WebChoice::Fetch { .. } | WebChoice::Bundled { .. });
        if !needs_web || has_web {
            return Choice {
                web_required: needs_web && matches!(web, WebChoice::Fetch { .. }),
                core: Some(core),
                core_refused: None,
                web,
                view: seen,
            };
        }
        let reason = format!(
            "执行内核 {} 需要更新的网页客户端，但没有可用的版本",
            core.candidate.version
        );
        let seen = view(None);
        return Choice {
            core: None,
            core_refused: Some((core, reason)),
            web: choose_web(None, &seen),
            web_required: false,
            view: seen,
        };
    }
    let seen = view(None);
    Choice {
        core: None,
        core_refused: None,
        web: choose_web(None, &seen),
        web_required: false,
        view: seen,
    }
}

impl Choice {
    fn effects(&self, unheld: usize) -> Effects {
        let core = self.core.as_ref();
        let restart = core.is_some_and(|core| core.restart);
        Effects {
            restart,
            unheld_sessions: if restart { unheld } else { 0 },
            migrate: core.is_some() && migrates_first(),
            channel_switch: core.is_some_and(|core| core.channel_switch)
                || matches!(
                    self.web,
                    WebChoice::Fetch {
                        channel_switch: true,
                        ..
                    }
                ),
        }
    }

    /// 給確認畫面的內容；沒有可以更新的項目時是 None。
    fn plan(
        &self,
        core_from: Option<&str>,
        core_checked: Option<u64>,
        unheld: usize,
    ) -> Option<Value> {
        let core = self.core.as_ref().map(|core| {
            json!({
                "from": core_from,
                "to": core.candidate.version,
                "size": core.candidate.bundle.size,
                "channelSwitch": core.channel_switch,
            })
        });
        let web_from = self.view.version.as_deref();
        let web = match &self.web {
            WebChoice::Fetch {
                candidate,
                channel_switch,
            } => Some(json!({
                "from": web_from,
                "to": candidate.release.version,
                "size": candidate.release.bundle.size,
                "channelSwitch": channel_switch,
                "bundled": false,
            })),
            WebChoice::Bundled { version, .. } => Some(json!({
                "from": web_from,
                "to": version,
                "size": 0,
                "channelSwitch": false,
                "bundled": true,
            })),
            _ => None,
        };
        if core.is_none() && web.is_none() {
            return None;
        }
        // 兩邊各自檢查：寫較早的那一次。
        let web_checked = self.view.checked_at.filter(|_| self.view.managed);
        let checked = [core_checked, web_checked].into_iter().flatten().min();
        let effects = self.effects(unheld);
        Some(json!({
            "checkedAt": checked,
            "core": core,
            "web": web,
            "restart": effects.restart,
            "unheldSessions": effects.unheld_sessions,
            "migrate": effects.migrate,
        }))
    }
}

/// 狀態檔不需要更新說明與原生用戶端的清單。
fn slim(mut candidate: Candidate) -> Candidate {
    candidate.notes.clear();
    candidate.app_notes.clear();
    candidate.clients.clear();
    candidate.compatible_clients.clear();
    candidate
}

impl Updater {
    /// 所選頻道有沒有可以換上的執行內核（照最近一次檢查）。
    fn core_target(&self) -> Option<CoreTarget> {
        let layout = self.layout().ok()?;
        let installed = self.installed(Some(&layout));
        let channel = self.channel(Some(&layout));
        let candidate = self.latest(channel)?;
        let (installed_ch, installed_repo) = installed_channel_and_repo(&installed);
        let (offer, channel_switch) = offer_core(
            &candidate,
            &installed,
            channel,
            installed_ch,
            installed_repo,
        );
        offer.then(|| CoreTarget {
            restart: restart_to(&installed, &candidate.info),
            candidate: slim(candidate),
            channel: channel.as_str().into(),
            channel_switch,
        })
    }

    fn core_version(&self) -> Option<String> {
        self.installed(self.layout().ok().as_ref()).version
    }

    fn core_checked_at(&self) -> Option<u64> {
        let channel = self.channel(self.layout().ok().as_ref());
        self.checked_for(channel).map(|checked| checked.at)
    }

    /// 有手動的下載、套用、重啟，或停止、卸載在進行。
    fn occupied(&self) -> bool {
        self.job_running() || self.service.busy() || lock(&self.downloading).is_some()
    }

    pub(super) fn updating_all(&self) -> bool {
        self.gate.running()
    }
}

/// [`summary`] 的內容可能變了的記號：任一個更新器變了就不同，事件連線據此推送一次。網頁版的下載進度只有「全部更新」
/// 執行時才寫在摘要裡，其他時候不算，手動下載網頁版時才不會一直送相同的內容。
pub fn revision(state: &AppState) -> (u64, u64) {
    let web = &state.web_updater;
    let web = if state.updater.updating_all() {
        web.revision()
    } else {
        web.settled_revision()
    };
    (state.updater.revision(), web)
}

/// 更新摘要加上「全部更新」的內容（`all`）。`direct` 是這個連線能不能啟動（中轉只能看進度）。
pub fn summary(state: &AppState, direct: bool) -> Value {
    let mut value = state.updater.summary();
    value["all"] = view(state, direct);
    value
}

fn view(state: &AppState, direct: bool) -> Value {
    let deployed = state.updater.layout().is_ok();
    let mut value = json!({
        "supported": deployed && direct,
        "plan": if deployed { plan(state) } else { None },
        "run": public_run(state),
    });
    if !deployed {
        value["reason"] = json!("update_unsupported");
    } else if !direct {
        value["reason"] = json!("direct_connection_required");
    }
    value
}

fn plan(state: &AppState) -> Option<Value> {
    let updater = &state.updater;
    choose(updater.core_target(), |core| {
        state.web_updater.view_for(core)
    })
    .plan(
        updater.core_version().as_deref(),
        updater.core_checked_at(),
        state.sessions.restart_ends().len(),
    )
}

fn public_run(state: &AppState) -> Option<Value> {
    let run = state.updater.all.current()?;
    let age = Duration::from_millis(now_ms().saturating_sub(run.updated_at));
    if !run.running() && age > KEEP {
        return None;
    }
    let item = |item: &Item, progress: &Progress| {
        let mut value = json!({ "state": item.state, "from": item.from, "to": item.to });
        if item.state == ItemState::Downloading {
            value["received"] = json!(progress.received.load(Relaxed));
            value["total"] = json!(progress.total.load(Relaxed));
        }
        if let Some(code) = &item.code {
            value["code"] = json!(code);
        }
        if let Some(error) = &item.error {
            value["error"] = json!(error);
        }
        value
    };
    let mut value = json!({
        "id": run.id,
        "requestId": run.request_id,
        "startedAt": run.started_at,
        "updatedAt": run.updated_at,
        "state": run.state,
        "step": run.step,
        "cancellable": run.cancellable(),
        "items": {
            "core": item(&run.core, &state.updater.progress),
            "web": item(&run.web, state.web_updater.progress()),
        },
    });
    if let Some(code) = &run.code {
        value["code"] = json!(code);
    }
    if let Some(error) = &run.error {
        value["error"] = json!(error);
    }
    Some(value)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    request_id: String,
    #[serde(default)]
    confirmed: Option<Effects>,
}

const CHANGED: &str = "更新内容已变化，请重新确认";
const NEW_SESSIONS: &str = "重新启动将结束更多会话，请重新确认";

/// 開始「全部更新」。已有一筆在執行（不管是哪一台裝置啟動的），或同一個 `requestId` 已經做完：傳回那一筆。
pub fn start(state: &Arc<AppState>, body: &[u8]) -> Result<Value, Rejection> {
    let request: Request = serde_json::from_slice(body)
        .ok()
        .filter(|request: &Request| {
            !request.request_id.is_empty()
                && request.request_id.len() <= 128
                && !request.request_id.chars().any(char::is_control)
        })
        .ok_or_else(|| {
            Rejection::new(StatusCode::BAD_REQUEST, "invalid_request", "请求格式有误")
        })?;
    let (updater, web) = (&state.updater, &state.web_updater);
    if let Err(reason) = updater.layout() {
        return Err(Rejection::conflict("update_unsupported", reason));
    }
    // 拿齊三把鎖：手動操作不是已經做完、就是還沒開始。
    let _core_gate = lock(&updater.gate.manual);
    let _web_gate = lock(&web.gate.manual);
    let _guard = lock(&updater.lock);
    let reply = || Ok(json!({ "run": public_run(state) }));
    if let Some(run) = updater.all.current() {
        if run.running() || run.request_id == request.request_id {
            return reply();
        }
    }
    if updater.occupied() || web.busy() {
        return Err(Rejection::conflict(
            "update_busy",
            "正在更新，请等待当前操作完成",
        ));
    }
    let choice = choose(updater.core_target(), |core| web.view_for(core));
    let sessions = state.sessions.restart_ends();
    let effects = choice.effects(sessions.len());
    let confirmed = request
        .confirmed
        .filter(|confirmed| !effects.exceeds(confirmed))
        .ok_or_else(|| Rejection {
            plan: Some(
                choice
                    .plan(
                        updater.core_version().as_deref(),
                        updater.core_checked_at(),
                        sessions.len(),
                    )
                    .unwrap_or(Value::Null),
            ),
            ..Rejection::conflict("confirmation_required", CHANGED)
        })?;
    let now = now_ms();
    let mut run = Run {
        format: FORMAT,
        id: format!("u-{}", uuid::Uuid::new_v4().simple()),
        request_id: request.request_id,
        started_at: now,
        updated_at: now,
        state: RunState::Running,
        step: Step::Check,
        code: None,
        error: None,
        core: Item::pending(),
        web: Item::pending(),
        confirmed,
        sessions,
        core_target: None,
        web_target: None,
        bundled: false,
        applied_at: None,
        job: None,
        cancel: false,
    };
    run.core.from = updater.core_version();
    run.web.from = choice.view.version;
    updater
        .all
        .save(&run)
        .map_err(|error| Rejection::new(StatusCode::INTERNAL_SERVER_ERROR, "save_failed", error))?;
    *lock(&updater.all.run) = Some(run);
    updater.gate.set(true);
    web.gate.set(true);
    crate::log_info!("开始全部更新");
    updater.bump();
    spawn(state, Duration::ZERO);
    reply()
}

/// 取消（只在還沒有套用任何一項時）；等它停下來再回報，已經下載好的檔案留著。
pub async fn cancel(state: &Arc<AppState>, body: &[u8]) -> Result<Value, Rejection> {
    let id = serde_json::from_slice::<Value>(body)
        .ok()
        .and_then(|body| Some(body["runId"].as_str()?.to_string()))
        .ok_or_else(|| {
            Rejection::new(StatusCode::BAD_REQUEST, "invalid_request", "请求格式有误")
        })?;
    let control = &state.updater.all;
    let run = control
        .current()
        .filter(|run| run.id == id)
        .ok_or_else(|| Rejection::conflict("run_not_found", "未找到这次更新"))?;
    let refused = || Rejection::conflict("not_cancellable", "更新已开始应用，无法取消");
    if !run.running() {
        return Err(refused());
    }
    {
        // 看步驟與記下取消要在同一次鎖裡：`Control::enter` 才不會剛好在中間進到套用。
        let mut slot = lock(&control.run);
        let Some(run) = slot
            .as_mut()
            .filter(|run| run.id == id && run.running() && run.cancellable_step())
        else {
            return Err(refused());
        };
        run.cancel = true;
        run.updated_at = now_ms();
        let _ = control.save(run);
    }
    state.updater.bump();
    for _ in 0..100 {
        if !control
            .current()
            .is_some_and(|run| run.id == id && run.running())
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Ok(json!({ "run": public_run(state) }))
}

/// 後端啟動時呼叫：記下這個程序是哪一版，還沒做完的那一筆接著做。要在開始接受請求之前呼叫，手動操作才擋得住。
pub fn resume(state: &Arc<AppState>) {
    let control = &state.updater.all;
    let _ = control.booted.set(state.updater.core_version());
    let Some(run) = control.current().filter(Run::running) else {
        return;
    };
    state.updater.gate.set(true);
    state.web_updater.gate.set(true);
    let idle = Duration::from_millis(now_ms().saturating_sub(run.updated_at));
    crate::log_info!("继续未完成的全部更新");
    spawn(state, idle);
}

fn spawn(state: &Arc<AppState>, idle: Duration) {
    let state = Arc::clone(state);
    tokio::spawn(async move {
        let task = tokio::spawn(drive(Arc::clone(&state), idle));
        if task.await.is_err() {
            // 程式錯誤也要放開互斥，不讓手動更新一直被擋住。
            finish(&state, |run| {
                run.skip_open("interrupted");
                run.state = RunState::Failed;
                run.code = Some("interrupted".into());
                run.error = Some("更新过程意外中断".into());
            });
        }
    });
}

/// 記下最後的結果，放開互斥。
fn finish(state: &AppState, change: impl FnOnce(&mut Run)) {
    let result = state.updater.all.edit(|run| {
        change(run);
        run.step = Step::Done;
    });
    if let Err(error) = result {
        crate::log_warn!("{error}");
    }
    if let Some(run) = state.updater.all.current() {
        match &run.error {
            Some(error) => crate::log_warn!("全部更新已结束：{error}"),
            None => crate::log_info!("全部更新已结束"),
        }
    }
    state.updater.gate.set(false);
    state.web_updater.gate.set(false);
    state.updater.bump();
}

fn stop(state: &AppState, result: RunState, code: &str, error: &str) {
    finish(state, |run| {
        run.skip_open(code);
        run.state = result;
        run.code = Some(code.into());
        run.error = Some(error.into()).filter(|error: &String| !error.is_empty());
    });
}

/// 改目前這一筆並通知頁面；寫不進狀態檔時記一筆日誌、繼續做（重啟之後從較早的步驟接著判斷，不會重複套用）。
fn note(state: &AppState, change: impl FnOnce(&mut Run)) {
    if let Err(error) = state.updater.all.edit(change) {
        crate::log_warn!("{error}");
    }
    state.updater.bump();
}

enum Watched<T> {
    Done(T),
    Cancelled,
    Stale,
    /// 後端正在結束：什麼都不記，下次啟動接著做
    Quit,
}

/// 做一件可以隨時放棄的事，同時看著取消、服務結束與有沒有進展。
async fn watch<T>(state: &AppState, work: impl Future<Output = T>) -> Watched<T> {
    tokio::pin!(work);
    let mut shutdown = state.shutdown.subscribe();
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    let received = || {
        state
            .updater
            .progress
            .received
            .load(Relaxed)
            .wrapping_add(state.web_updater.progress().received.load(Relaxed))
    };
    let mut last = received();
    let (mut moved, mut saved) = (tokio::time::Instant::now(), tokio::time::Instant::now());
    loop {
        tokio::select! {
            out = &mut work => return Watched::Done(out),
            _ = shutdown.changed() => return Watched::Quit,
            _ = tick.tick() => {}
        }
        if state
            .updater
            .all
            .current()
            .is_some_and(|run| run.cancel && run.cancellable_step())
        {
            return Watched::Cancelled;
        }
        let now = received();
        if now != last {
            last = now;
            moved = tokio::time::Instant::now();
            if saved.elapsed() > HEARTBEAT {
                saved = moved;
                let _ = state.updater.all.edit(|_| {});
            }
        }
        if moved.elapsed() > STALE {
            return Watched::Stale;
        }
    }
}

/// 放棄下載之後：等還在解開的背景工作做完，再放開兩邊的「正在下載」。
async fn settle_downloads(state: &AppState) {
    let unpacking = || {
        state.updater.progress.unpacking.load(Relaxed) > 0
            || state.web_updater.progress().unpacking.load(Relaxed) > 0
    };
    while unpacking() {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    state.updater.end_download();
    state.web_updater.end_fetch();
}

/// [`watch`] 沒有做完時的收尾；傳回做完的結果。
async fn watched<T>(state: &AppState, work: impl Future<Output = T>) -> Option<T> {
    let outcome = watch(state, work).await;
    match outcome {
        Watched::Done(out) => return Some(out),
        Watched::Quit => return None,
        Watched::Cancelled => {
            settle_downloads(state).await;
            finish(state, |run| {
                run.skip_open("cancelled");
                run.state = RunState::Cancelled;
            });
        }
        Watched::Stale => {
            settle_downloads(state).await;
            stop(
                state,
                RunState::Expired,
                "expired",
                "更新长时间没有进展，已停止",
            );
        }
    }
    None
}

async fn blocking<T: Send + 'static>(
    state: &Arc<AppState>,
    work: impl FnOnce(&AppState) -> T + Send + 'static,
) -> T {
    let state = Arc::clone(state);
    match tokio::task::spawn_blocking(move || work(&state)).await {
        Ok(out) => out,
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

fn step(state: &AppState) -> Step {
    state
        .updater
        .all
        .current()
        .map_or(Step::Done, |run| run.step)
}

/// 從目前的步驟做到結束；`idle` 是上一次有進展之後後端停了多久（剛啟動的一筆是 0）。
async fn drive(state: Arc<AppState>, idle: Duration) {
    if matches!(step(&state), Step::Check | Step::Download) {
        if idle > STALE {
            stop(
                &state,
                RunState::Expired,
                "expired",
                "更新中断时间过长，已停止",
            );
            return;
        }
        if prepare(&state).await.is_none() || launch(&state).await.is_none() {
            return;
        }
    }
    if matches!(step(&state), Step::ApplyCore | Step::WaitCore) && wait_core(&state).await.is_none()
    {
        return;
    }
    if apply_web(&state, idle).await.is_none() {
        return;
    }
    finish(&state, Run::conclude);
}

/// 檢查兩邊、選定版本、比對確認內容，再把要換的都下載並核對好。None 是已經結束（或後端正在停止）。
async fn prepare(state: &Arc<AppState>) -> Option<()> {
    note(state, |run| run.step = Step::Check);
    let managed = state.web_updater.is_available();
    let (core_check, web_check) = watched(state, async {
        tokio::join!(state.updater.check(), async {
            if managed {
                state.web_updater.check().await
            } else {
                Ok(())
            }
        })
    })
    .await?;
    let (core_ok, web_ok) = (core_check.is_ok(), web_check.is_ok());
    let (choice, sessions, core_from) = blocking(state, move |state| {
        let core = state.updater.core_target().filter(|_| core_ok);
        let choice = choose(core, |side| {
            let mut view = state.web_updater.view_for(side);
            // 檢查失敗時不拿上一次的結果來換。
            view.latest = view.latest.filter(|_| web_ok);
            view
        });
        (
            choice,
            state.sessions.restart_ends(),
            state.updater.core_version(),
        )
    })
    .await;
    let effects = choice.effects(sessions.len());
    let run = state.updater.all.current()?;
    let changed = unconfirmed(&run, &effects, &sessions);
    let Choice {
        core,
        core_refused,
        web,
        web_required,
        view,
    } = choice;
    let (core_target, web_choice) = (core.clone(), web.clone());
    note(state, move |run| {
        run.step = Step::Download;
        run.core = Item::pending();
        run.web = Item::pending();
        run.core.from = core_from;
        run.web.from = view.version;
        run.core_target = core;
        match (core_check, &run.core_target, core_refused) {
            (Err(error), ..) => run.core.fail("check_failed", error),
            (_, Some(target), _) => run.core.to = Some(target.candidate.version.clone()),
            (_, None, Some((target, reason))) => {
                run.core.to = Some(target.candidate.version);
                run.core.fail("web_required", reason);
            }
            _ => run.core.skip("up_to_date", ""),
        }
        run.bundled = matches!(web, WebChoice::Bundled { .. });
        run.web_target = None;
        match (web_check, web) {
            (_, WebChoice::NotManaged) => run.web.skip("not_managed", ""),
            (_, WebChoice::Bundled { version, candidate }) => {
                run.web.to = Some(version);
                run.web_target = candidate.map(|candidate| *candidate);
            }
            (Err(error), _) => run.web.fail("check_failed", error),
            (_, WebChoice::Nothing) => run.web.skip("up_to_date", ""),
            (_, WebChoice::Fetch { candidate, .. }) => {
                run.web.to = Some(candidate.release.version.clone());
                run.web_target = Some(*candidate);
            }
            (
                _,
                WebChoice::Unfit {
                    code,
                    version,
                    reason,
                },
            ) => {
                run.web.to = Some(version);
                run.web.skip(code, reason);
            }
        }
        if let Some(web) = &mut run.web_target {
            web.notes.clear();
        }
    });
    if let Some(reason) = changed {
        stop(state, RunState::Failed, "confirmation_changed", reason);
        return None;
    }
    let web_side = core_target.as_ref().map(CoreTarget::side);
    watched(state, async {
        tokio::join!(download_core(state, core_target, managed), async {
            if let WebChoice::Fetch { candidate, .. } = web_choice {
                download_web(state, &candidate, web_side.as_ref()).await;
            }
        })
    })
    .await?;
    let web_failed = state
        .updater
        .all
        .current()
        .is_some_and(|run| run.web.state == ItemState::Failed);
    if web_required && web_failed {
        note(state, |run| {
            if !run.core.settled() {
                run.core.fail(
                    "web_required",
                    "新的执行内核需要更新的网页客户端，但网页客户端未能下载",
                );
            }
        });
    }
    Some(())
}

/// 後果比使用者確認的重時傳回原因：多了新的後果，或有確認之後才開始、會被重啟結束的會話。
fn unconfirmed(run: &Run, effects: &Effects, sessions: &[String]) -> Option<&'static str> {
    let new_session = effects.restart && sessions.iter().any(|id| !run.sessions.contains(id));
    let same_but_sessions = Effects {
        unheld_sessions: 0,
        ..effects.clone()
    };
    if same_but_sessions.exceeds(&run.confirmed) {
        Some(CHANGED)
    } else if new_session || effects.exceeds(&run.confirmed) {
        Some(NEW_SESSIONS)
    } else {
        None
    }
}

fn failure_code(progress: &Progress) -> &'static str {
    if progress.verifying.load(Relaxed) {
        "verify_failed"
    } else {
        "download_failed"
    }
}

async fn download_core(state: &AppState, target: Option<CoreTarget>, web_managed: bool) {
    let Some(target) = target else {
        return;
    };
    let updater = &state.updater;
    let result = async {
        let layout = updater.layout()?;
        let installed = updater.installed(Some(&layout));
        let channel = Channel::parse(&target.channel).ok_or("更新频道无效")?;
        // 網頁版不由後端單獨更新的舊版一體包：跟手動更新一樣一起下載，交給部署腳本換上。
        let web = if web_managed || updater.standalone_web(Some(&layout)) {
            None
        } else {
            match web_step_for(&target.candidate, &installed, true, target.channel_switch) {
                WebStep::Fetch(web) => Some(*web),
                _ => None,
            }
        };
        let task = CoreDownload {
            layout,
            candidate: target.candidate,
            core: true,
            web,
            installed,
            channel,
            channel_switch: target.channel_switch,
        };
        updater.begin_download(&task)?;
        note(state, |run| run.core.state = ItemState::Downloading);
        updater.run_download(task).await
    }
    .await;
    note(state, |run| match result {
        Ok(()) => run.core.state = ItemState::Ready,
        Err(error) => run.core.fail(failure_code(&updater.progress), error),
    });
}

async fn download_web(state: &AppState, candidate: &WebCandidate, core: Option<&CoreSide>) {
    note(state, |run| run.web.state = ItemState::Downloading);
    let result = state.web_updater.fetch_selected(candidate, core).await;
    note(state, |run| match result {
        Ok(()) => run.web.state = ItemState::Ready,
        Err(error) => run
            .web
            .fail(failure_code(state.web_updater.progress()), error),
    });
}

/// 啟動部署腳本之前的最後核對與結果。
enum Launch {
    Started,
    /// 這一項沒有要換上的（已失敗或沒有新版）
    Nothing,
    /// 另一項部署正在進行
    Busy,
    /// 已被別處換成相同或更新的版本
    Current,
    /// 後果比確認時重
    Changed(&'static str),
    Cancelled,
    Failed(&'static str, String),
}

/// 套用執行內核。None 是已經結束。
async fn launch(state: &Arc<AppState>) -> Option<()> {
    let deadline = tokio::time::Instant::now() + LOCK_WAIT;
    loop {
        match blocking(state, launch_core).await {
            Launch::Started | Launch::Nothing => return Some(()),
            Launch::Busy if tokio::time::Instant::now() < deadline => {
                watched(state, tokio::time::sleep(Duration::from_secs(1))).await?;
            }
            Launch::Busy => {
                note(state, |run| run.core.fail("deploy_busy", DEPLOY_BUSY));
                return Some(());
            }
            Launch::Current => {
                note(state, |run| run.core.skip("up_to_date", ""));
                return Some(());
            }
            Launch::Changed(reason) => {
                stop(state, RunState::Failed, "confirmation_changed", reason);
                return None;
            }
            Launch::Cancelled => {
                finish(state, |run| {
                    run.skip_open("cancelled");
                    run.state = RunState::Cancelled;
                });
                return None;
            }
            Launch::Failed(code, error) => {
                note(state, |run| run.core.fail(code, error));
                return Some(());
            }
        }
    }
}

fn launch_core(state: &AppState) -> Launch {
    let updater = &state.updater;
    let _guard = lock(&updater.lock);
    let Some(run) = updater.all.current() else {
        return Launch::Nothing;
    };
    let target = match &run.core_target {
        Some(target) if run.core.state == ItemState::Ready => target,
        _ => return Launch::Nothing,
    };
    let candidate = &target.candidate;
    let layout = match updater.layout() {
        Ok(layout) => layout,
        Err(error) => return Launch::Failed("core_failed", error),
    };
    // 命令列更新正在進行時等它做完，再看現在裝的是哪一版；交給腳本之前才放開（腳本自己會拿）。
    let deploy = match web::deploy_lock_of(&layout.app, Duration::from_millis(500)) {
        Ok(deploy) => deploy,
        Err(error) if error == DEPLOY_BUSY => return Launch::Busy,
        Err(error) => return Launch::Failed("core_failed", error),
    };
    let installed = updater.installed(Some(&layout));
    if !still_wanted(target, &installed, run.core.from.as_deref()) {
        return Launch::Current;
    }
    let restart = restart_to(&installed, &candidate.info);
    let sessions = state.sessions.restart_ends();
    let effects = Effects {
        restart,
        unheld_sessions: if restart { sessions.len() } else { 0 },
        migrate: migrates_first(),
        channel_switch: target.channel_switch,
    };
    if let Some(reason) = unconfirmed(&run, &effects, &sessions) {
        return Launch::Changed(reason);
    }
    let downloaded = updater
        .downloaded()
        .filter(|downloaded| downloaded.version == candidate.version);
    let web_dir = downloaded
        .as_ref()
        .and_then(|downloaded| downloaded.web.as_ref())
        .map(|web| web.dir.clone());
    let Some(dir) = downloaded
        .and_then(|downloaded| downloaded.dir)
        .filter(|dir| {
            read_info(dir).version.as_deref() == Some(candidate.version.as_str())
                && dir.join(DEPLOY_SCRIPT).is_file()
        })
    else {
        return Launch::Failed("download_failed", "下载的更新包已不存在，请重试".into());
    };
    if updater.job_running() || updater.service.busy() {
        return Launch::Busy;
    }
    // 從這裡起不再啟動第二次：先寫進狀態檔，寫不進去就不啟動。
    let entered = updater.all.enter(Step::ApplyCore, |run| {
        run.core.state = ItemState::Applying;
        run.applied_at = Some(now_ms());
        if let Some(target) = &mut run.core_target {
            target.restart = restart;
        }
    });
    match entered {
        Ok(true) => {}
        Ok(false) => return Launch::Cancelled,
        Err(error) => return Launch::Failed("core_failed", error),
    }
    drop(deploy);
    let version = candidate.version.clone();
    if let Err(error) = updater.launch_apply(&layout, version, Some(&dir), web_dir.as_deref()) {
        // 沒有啟動成功：不等它，也不再試。
        let failed = updater.all.edit(|run| run.step = Step::ApplyWeb);
        if let Err(error) = failed {
            crate::log_warn!("{error}");
        }
        return Launch::Failed("core_failed", error);
    }
    let job = updater.raw_job().map(|job| job.started_at);
    note(state, |run| {
        run.step = Step::WaitCore;
        run.job = job;
    });
    Launch::Started
}

/// 選定的執行內核還要不要換：選定之後被別處換過版本時，只換上比現在新的，不降版。
fn still_wanted(target: &CoreTarget, installed: &ReleaseInfo, from: Option<&str>) -> bool {
    let candidate = &target.candidate;
    if installed.version.as_deref() != from {
        return newer(candidate, installed);
    }
    let Some(channel) = Channel::parse(&target.channel) else {
        return false;
    };
    let (installed_ch, installed_repo) = installed_channel_and_repo(installed);
    offer_core(candidate, installed, channel, installed_ch, installed_repo).0
}

/// 部署腳本結束（或找不到）之後看到的情形。
#[derive(Debug, Clone, Copy, Default)]
struct Aftermath {
    /// 腳本的結束碼；中斷（斷電、被結束）時沒有
    exit: Option<i32>,
    /// `current` 已經是選定的版本
    switched: bool,
    /// 換上它要重啟
    restart: bool,
    /// 這個後端是以選定的版本啟動的
    booted: bool,
    /// 這次工作已把選定的版本放進 `releases/`
    published: bool,
}

#[derive(Debug, PartialEq)]
enum Verdict {
    Succeeded,
    /// 腳本成功了，但後端還是舊的程序
    NotBooted,
    RolledBack,
    Failed,
    Interrupted,
}

fn verdict(seen: Aftermath) -> Verdict {
    match seen.exit {
        _ if seen.switched && (seen.booted || !seen.restart) => Verdict::Succeeded,
        Some(0) if seen.switched => Verdict::NotBooted,
        Some(_) if !seen.switched && seen.published => Verdict::RolledBack,
        Some(_) => Verdict::Failed,
        None => Verdict::Interrupted,
    }
}

impl Updater {
    fn raw_job(&self) -> Option<Job> {
        serde_json::from_slice(&fs::read(self.job_path()).ok()?).ok()
    }

    /// 部署腳本還在跑時是 None；結束了傳回看到的情形與紀錄的最後一句。
    fn aftermath(&self, run: &Run) -> Option<(Aftermath, String)> {
        let target = run.core_target.as_ref()?;
        let version = Some(target.candidate.version.as_str());
        let since = run.applied_at.unwrap_or(run.started_at);
        let mine = self.raw_job().is_some_and(|job| match run.job {
            Some(started) => job.started_at == started,
            // 啟動之後、記下之前中斷：照時間與版本認。
            None => job.started_at >= since && job.target.as_deref() == version,
        });
        let layout = self.layout().ok()?;
        let (mut exit, mut last) = (None, String::new());
        if mine {
            let job = self.job().unwrap_or_default();
            if job["running"] == true {
                return None;
            }
            exit = job["exit"].as_i64().map(|code| code as i32);
            last = last_line(job["log"].as_str().unwrap_or_default());
        } else if web::deploy_lock_of(&layout.app, Duration::ZERO).is_err() {
            // 找不到工作的紀錄，但部署鎖還被拿著：可能就是它，等它放開。
            return None;
        }
        let published = layout.releases().iter().any(|id| {
            deployed_at(id).is_some_and(|at| at + 1000 >= since)
                && layout.info(id).version.as_deref() == version
        });
        Some((
            Aftermath {
                exit,
                switched: layout.info(&layout.current).version.as_deref() == version,
                restart: target.restart,
                booted: self.all.booted.get().and_then(Option::as_deref) == version,
                published,
            },
            last,
        ))
    }
}

/// 部署腳本紀錄的最後一句（不含結束碼與前綴）。
fn last_line(log: &str) -> String {
    log.lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with("TAP-UPDATE-EXIT"))
        .map(|line| line.trim_start_matches("tap-code: ").to_string())
        .unwrap_or_default()
}

/// 等部署腳本結束，照結果記下執行內核這一項。None 是後端正在停止（通常就是腳本在重啟它）。
async fn wait_core(state: &Arc<AppState>) -> Option<()> {
    let mut shutdown = state.shutdown.subscribe();
    let run = state.updater.all.current()?;
    let since = run.applied_at.unwrap_or(run.started_at);
    let mut not_booted: Option<tokio::time::Instant> = None;
    loop {
        let run = state.updater.all.current()?;
        let seen = blocking(state, move |state| state.updater.aftermath(&run)).await;
        if let Some((seen, last)) = seen {
            let why = |fallback: &str| {
                if last.is_empty() {
                    fallback.to_string()
                } else {
                    last.clone()
                }
            };
            let failed = match verdict(seen) {
                Verdict::Succeeded => {
                    note(state, |run| run.core.succeed());
                    return Some(());
                }
                Verdict::NotBooted => {
                    let since = *not_booted.get_or_insert_with(tokio::time::Instant::now);
                    (since.elapsed() > BOOT_WAIT)
                        .then(|| ("core_failed", "新版本尚未启动".to_string()))
                }
                Verdict::RolledBack => {
                    let from = state.updater.core_version().unwrap_or_default();
                    Some((
                        "core_rolled_back",
                        format!("新版本未能启动，已恢复到 {from}"),
                    ))
                }
                Verdict::Failed => Some(("core_failed", why("更新执行内核失败"))),
                Verdict::Interrupted => {
                    Some(("interrupted", "更新执行内核时中断，仍在使用原版本".into()))
                }
            };
            if let Some((code, error)) = failed {
                note(state, |run| run.core.fail(code, error));
                return Some(());
            }
        } else if now_ms().saturating_sub(since) > CORE_WAIT.as_millis() as u64 {
            // 不知道腳本會不會繼續做下去：網頁版也不動。
            note(state, |run| {
                run.core.fail("timeout", "等待执行内核更新超时");
                run.skip_open("core_not_updated");
            });
            return Some(());
        }
        tokio::select! {
            _ = shutdown.changed() => return None,
            _ = tokio::time::sleep(Duration::from_secs(1)) => {}
        }
    }
}

/// 套用網頁版：照正在執行的執行內核與現在提供的版本重新判斷。None 是已經結束。
async fn apply_web(state: &Arc<AppState>, idle: Duration) -> Option<()> {
    let run = state.updater.all.current()?;
    if run.web.settled() {
        return Some(());
    }
    if idle > WEB_WINDOW {
        finish(state, |run| {
            let error = "更新中断时间过长，未更新网页客户端";
            run.web.fail("expired", error);
            run.state = RunState::Expired;
            run.code = Some("expired".into());
            run.error = Some(error.into());
        });
        return None;
    }
    match state.updater.all.enter(Step::ApplyWeb, |_| {}) {
        Ok(true) => state.updater.bump(),
        Ok(false) => {
            finish(state, |run| {
                run.skip_open("cancelled");
                run.state = RunState::Cancelled;
            });
            return None;
        }
        Err(error) => {
            note(state, |run| run.web.fail("web_failed", error));
            return Some(());
        }
    }
    let core_missing = run.core_target.is_some() && run.core.state != ItemState::Succeeded;
    let Some(candidate) = run.web_target.clone() else {
        // 只隨執行內核的包提供：部署腳本換過了就算成功。
        let version = blocking(state, |state| state.web_updater.view_for(None).version).await;
        note(state, |run| {
            let to = run.web.to.clone().unwrap_or_default();
            if !web::web_newer(&to, version.as_deref()) {
                run.web.to = version;
                run.web.succeed();
            } else if core_missing {
                run.web.skip("core_not_updated", "执行内核未更新");
            } else {
                run.web.fail("web_failed", "网页客户端未随执行内核一起更新");
            }
        });
        return Some(());
    };
    let version = candidate.release.version.clone();
    let deadline = tokio::time::Instant::now() + LOCK_WAIT;
    let mut fetched = false;
    loop {
        let (seen, wanted, from) = {
            let (candidate, from) = (candidate.clone(), run.web.from.clone());
            blocking(state, move |state| {
                let seen = state
                    .web_updater
                    .selected_state(&candidate, from.as_deref());
                (seen, candidate, from)
            })
            .await
        };
        match seen {
            Selected::Current(now) => {
                note(state, |run| {
                    if run.bundled || now.as_deref() == Some(version.as_str()) {
                        run.web.to = now;
                        run.web.succeed();
                    } else {
                        run.web.skip("up_to_date", "");
                    }
                });
                return Some(());
            }
            Selected::Blocked(reason) => {
                note(state, |run| {
                    if core_missing {
                        run.web.skip("core_not_updated", reason);
                    } else {
                        run.web.fail("web_failed", reason);
                    }
                });
                return Some(());
            }
            Selected::Missing if !fetched => {
                // 隨包提供的不夠新，或重啟後找不到下載好的檔案：照正在執行的執行內核下載。
                fetched = true;
                note(state, |run| run.web.to = Some(version.clone()));
                watched(state, download_web(state, &wanted, None)).await?;
                if state.updater.all.current()?.web.settled() {
                    return Some(());
                }
            }
            Selected::Missing => {
                note(state, |run| {
                    run.web
                        .fail("web_failed", "下载的网页客户端已不存在，请重试")
                });
                return Some(());
            }
            Selected::Ready => {
                note(state, |run| run.web.state = ItemState::Applying);
                let result = blocking(state, move |state| {
                    state
                        .web_updater
                        .apply_selected(&wanted.release.version, from.as_deref())
                })
                .await;
                match result {
                    Ok(()) => {
                        note(state, |run| {
                            run.web.to = Some(version.clone());
                            run.web.succeed();
                        });
                        return Some(());
                    }
                    Err(error) if error == DEPLOY_BUSY => {
                        if tokio::time::Instant::now() >= deadline {
                            note(state, |run| run.web.fail("deploy_busy", error));
                            return Some(());
                        }
                        let mut shutdown = state.shutdown.subscribe();
                        tokio::select! {
                            _ = shutdown.changed() => return None,
                            _ = tokio::time::sleep(Duration::from_secs(1)) => {}
                        }
                    }
                    Err(error) => {
                        note(state, |run| run.web.fail("web_failed", error));
                        return Some(());
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asset() -> Value {
        json!({ "id": 1, "name": "a", "size": 10, "url": "https://example.invalid/a" })
    }

    fn core(version: &str, info: Value) -> CoreTarget {
        let mut all = json!({ "version": version, "serverTree": version, "coreApiLevel": 1 });
        for (key, value) in info.as_object().unwrap() {
            all[key] = value.clone();
        }
        let candidate = serde_json::from_value(json!({
            "version": version, "channel": "preview", "notes": "", "info": all,
            "bundle": asset(), "checksum": asset(),
        }))
        .unwrap();
        CoreTarget {
            candidate,
            channel: "preview".into(),
            channel_switch: false,
            restart: true,
        }
    }

    /// 正在提供 pre-0.2.1（用戶端等級 1）；`latest` 是頻道上的版本、需要的執行內核等級與自己的用戶端等級。
    fn view(latest: Option<(&str, u32, u32)>, core: Option<&CoreSide>) -> WebView {
        let running = CoreSide::running(Some("pre-0.2.1".into()));
        let core = core.unwrap_or(&running);
        let latest = latest.map(|(version, needs, level)| {
            let candidate: WebCandidate = serde_json::from_value(json!({
                "release": {
                    "version": version, "bundle": asset(), "checksum": asset(), "meta": asset(),
                    "minCoreLevel": needs, "minCoreVersion": "pre-0.3.1",
                },
                "channel": "preview", "clientApiLevel": level,
            }))
            .unwrap();
            let offer = web::WebOffer {
                newer: web::web_newer(version, Some("pre-0.2.1")),
                channel_switch: false,
            };
            let compat = core.compat(Some(needs), Some(level), None);
            (candidate, offer, compat)
        });
        WebView {
            managed: true,
            channel: Channel::Preview,
            checked_at: Some(5),
            latest,
            version: Some("pre-0.2.1".into()),
            client_api_level: Some(1),
        }
    }

    fn run() -> Run {
        serde_json::from_value(json!({
            "format": FORMAT, "id": "u-1", "requestId": "r", "startedAt": 1, "updatedAt": 1,
            "state": "running", "step": "download",
            "core": { "state": "ready", "from": "pre-0.2.1" }, "web": { "state": "ready" },
            "confirmed": { "restart": true, "unheldSessions": 1, "migrate": false, "channelSwitch": false },
            "sessions": ["a"],
        }))
        .unwrap()
    }

    #[test]
    fn the_web_client_is_judged_against_the_core_that_will_be_running() {
        // 需要新內核（等級比正在執行的高）的網頁版：跟著一起換；單獨時換不上。
        let next = crate::compat::CORE_API_LEVEL + 1;
        let latest = Some(("pre-0.3.1", next, 2));
        let choice = choose(
            Some(core("pre-0.3.1", json!({ "coreApiLevel": next }))),
            |side| view(latest, side),
        );
        assert!(matches!(choice.web, WebChoice::Fetch { .. }));
        assert!(!choice.web_required);
        let alone = choose(None, |side| view(latest, side));
        assert!(matches!(
            alone.web,
            WebChoice::Unfit {
                code: "core_too_old",
                ..
            }
        ));
        assert!(alone.plan(Some("pre-0.2.1"), Some(9), 3).is_none());
        // 連新內核都不夠：只換內核。
        let older = choose(Some(core("pre-0.2.2", json!({}))), |side| {
            view(latest, side)
        });
        assert!(older.core.is_some());
        assert!(matches!(older.web, WebChoice::Unfit { .. }));
        let plan = older.plan(Some("pre-0.2.1"), Some(9), 3).unwrap();
        assert_eq!(plan["web"], Value::Null);
        assert_eq!(plan["unheldSessions"], 3);
        assert_eq!(plan["checkedAt"], 5);
    }

    #[test]
    fn a_core_that_needs_a_newer_web_client_waits_for_one() {
        let needs = || Some(core("pre-0.3.1", json!({ "minClientLevel": 2 })));
        let with = choose(needs(), |side| view(Some(("pre-0.3.1", 1, 2)), side));
        assert!(with.web_required && with.core.is_some());
        // 沒有更新的網頁版、或最新的那一份仍然太舊：內核不換。
        for latest in [None, Some(("pre-0.2.2", 1, 1))] {
            let without = choose(needs(), |side| view(latest, side));
            assert!(without.core.is_none());
            assert!(without.core_refused.is_some());
        }
        // 內核的包自己帶著：不必另外下載。
        let info = json!({ "minClientLevel": 2, "webVersion": "pre-0.3.1" });
        let bundled = choose(Some(core("pre-0.3.1", info)), |side| view(None, side));
        assert!(matches!(bundled.web, WebChoice::Bundled { .. }));
        assert!(bundled.core.is_some() && !bundled.web_required);
    }

    #[test]
    fn a_bundled_web_client_is_not_downloaded_twice() {
        let target = |web: &str| Some(core("pre-0.3.1", json!({ "webVersion": web })));
        let latest = Some(("pre-0.3.1", 1, 1));
        let same = choose(target("pre-0.3.1"), |side| view(latest, side));
        assert!(matches!(
            &same.web,
            WebChoice::Bundled { version, candidate: Some(_) } if version == "pre-0.3.1"
        ));
        assert_eq!(same.plan(None, None, 0).unwrap()["web"]["bundled"], true);
        // 帶的比頻道上的舊，或兩邊的頻道不同：照常下載。
        let older = choose(target("pre-0.2.5"), |side| view(latest, side));
        assert!(matches!(older.web, WebChoice::Fetch { .. }));
        let other = choose(target("pre-0.3.1"), |side| WebView {
            channel: Channel::Stable,
            ..view(latest, side)
        });
        assert!(matches!(other.web, WebChoice::Fetch { .. }));
    }

    #[test]
    fn desktop_deployments_only_update_the_core() {
        let choice = choose(Some(core("pre-0.2.2", json!({}))), |side| WebView {
            managed: false,
            ..view(Some(("pre-0.3.1", 1, 1)), side)
        });
        assert!(matches!(choice.web, WebChoice::NotManaged));
        let plan = choice.plan(Some("pre-0.2.1"), Some(9), 0).unwrap();
        assert_eq!(plan["core"]["to"], "pre-0.2.2");
        assert_eq!(plan["web"], Value::Null);
        assert_eq!(plan["checkedAt"], 9);
    }

    #[test]
    fn only_heavier_consequences_need_another_confirmation() {
        let run = run();
        let effects = Effects {
            restart: true,
            unheld_sessions: 1,
            ..Effects::default()
        };
        let ids = |ids: &[&str]| ids.iter().map(|id| id.to_string()).collect::<Vec<_>>();
        assert_eq!(unconfirmed(&run, &effects, &ids(&["a"])), None);
        // 變輕了不必再問。
        assert_eq!(unconfirmed(&run, &Effects::default(), &ids(&["b"])), None);
        // 數量相同但換了一個：那一個沒有確認過。
        assert_eq!(
            unconfirmed(&run, &effects, &ids(&["b"])),
            Some(NEW_SESSIONS)
        );
        for heavier in [
            Effects {
                migrate: true,
                ..effects.clone()
            },
            Effects {
                channel_switch: true,
                ..effects.clone()
            },
        ] {
            assert_eq!(unconfirmed(&run, &heavier, &ids(&["a"])), Some(CHANGED));
        }
    }

    #[test]
    fn the_result_follows_what_is_actually_running() {
        let base = Aftermath {
            exit: Some(0),
            switched: true,
            restart: true,
            booted: true,
            published: true,
        };
        assert_eq!(verdict(base), Verdict::Succeeded);
        // 斷電沒有結束碼：已經以新版本執行就算成功。
        let cut = Aftermath { exit: None, ..base };
        assert_eq!(verdict(cut), Verdict::Succeeded);
        let old = Aftermath {
            booted: false,
            ..base
        };
        assert_eq!(verdict(old), Verdict::NotBooted);
        // 不需要重啟的更新，後端仍是原來的程序。
        assert_eq!(
            verdict(Aftermath {
                restart: false,
                ..old
            }),
            Verdict::Succeeded
        );
        let back = Aftermath {
            exit: Some(1),
            switched: false,
            booted: false,
            ..base
        };
        assert_eq!(verdict(back), Verdict::RolledBack);
        assert_eq!(
            verdict(Aftermath {
                published: false,
                ..back
            }),
            Verdict::Failed
        );
        assert_eq!(
            verdict(Aftermath { exit: None, ..back }),
            Verdict::Interrupted
        );
    }

    #[test]
    fn a_version_installed_meanwhile_is_never_replaced_by_an_older_one() {
        let mut target = core("pre-0.2.2", json!({}));
        let installed = |version: &str| ReleaseInfo {
            version: Some(version.into()),
            server_tree: Some("t".into()),
            ..ReleaseInfo::default()
        };
        assert!(still_wanted(
            &target,
            &installed("pre-0.2.1"),
            Some("pre-0.2.1")
        ));
        assert!(!still_wanted(
            &target,
            &installed("pre-0.2.5"),
            Some("pre-0.2.1")
        ));
        // 切換頻道可以換成較舊的版本，但只限選定時的那一版還在用。
        target.channel = "stable".into();
        target.channel_switch = true;
        let from = Some("pre-0.3.1");
        assert!(!still_wanted(&target, &installed("pre-0.4.1"), from));
    }

    #[test]
    fn cancelling_and_applying_never_both_win() {
        let root = tempfile::tempdir().unwrap();
        let control = Control::open(root.path());
        *lock(&control.run) = Some(Run {
            cancel: true,
            ..run()
        });
        assert_eq!(control.enter(Step::ApplyCore, |_| {}), Ok(false));
        assert_eq!(control.current().unwrap().step, Step::Download);
        *lock(&control.run) = Some(run());
        assert_eq!(control.enter(Step::ApplyCore, |_| {}), Ok(true));
        // 重新打開（後端重啟）讀到的是套用之後，不會再啟動一次。
        let reopened = Control::open(root.path()).current().unwrap();
        assert_eq!(reopened.step, Step::ApplyCore);
        assert!(!reopened.cancellable());
        // 寫不進狀態檔就不進到套用。
        let blocked = Control::open(root.path());
        *lock(&blocked.run) = Some(run());
        fs::remove_file(root.path().join(FILE)).unwrap();
        fs::create_dir(root.path().join(FILE)).unwrap();
        fs::write(root.path().join(FILE).join("x"), "").unwrap();
        assert!(blocked.enter(Step::ApplyCore, |_| {}).is_err());
        assert_eq!(blocked.current().unwrap().step, Step::Download);
    }

    #[test]
    fn results_combine_both_parts() {
        let done = |core: ItemState, web: ItemState| {
            let mut run = run();
            run.core.state = core;
            run.web.state = web;
            if core == ItemState::Failed {
                run.core.fail("core_failed", "x");
            }
            run.conclude();
            (run.state, run.code)
        };
        use ItemState::{Failed, Skipped, Succeeded};
        assert_eq!(done(Succeeded, Skipped), (RunState::Succeeded, None));
        assert_eq!(done(Succeeded, Failed).0, RunState::Partial);
        assert_eq!(
            done(Failed, Succeeded),
            (RunState::Partial, Some("core_failed".into()))
        );
        assert_eq!(done(Failed, Skipped).0, RunState::Failed);
        assert_eq!(done(Skipped, Skipped), (RunState::UpToDate, None));
    }

    #[test]
    fn manual_changes_and_the_run_exclude_each_other() {
        let gate = Gate::default();
        drop(gate.manual().unwrap());
        gate.set(true);
        assert_eq!(gate.manual().unwrap_err(), "正在执行全部更新");
        gate.set(false);
        assert!(gate.manual().is_ok());
    }
}
