//! 定時任務：照排好的時間（每天、每週幾天、每隔幾小時，照你所在的時區）自動開一個新會話做一件事
//! （有提交的倉庫多半在自己的 worktree 裡），做出來的會話記著是哪個定時任務開的（`SessionInfo::
//! automation`），頁面的收件匣照它列出。
//!
//! - 沒發現什麼的自動歸檔：交給它的那句話後面請它沒事只回「无需处理」，做完了看到這句就隱藏那個會話；
//!   歸檔了、worktree 裡什麼都沒改的，順手刪掉 worktree 與分支。
//! - 上一次還在做時這次跳過（記下原因），不疊著跑。後端不在時錯過的，起來後補跑一次。
//! - 做完了、你看過了 30 分鐘沒動靜的結束 CLI（會話留著，可以恢復接著問）；沒看的留著等你，最多 12
//!   小時。每天跑的不會積一堆閒著的 CLI。

use crate::{
    http::ApiError,
    queue::CliState,
    sessions::Launch,
    storage::{now, SessionInfo},
    AppState,
};
use anyhow::{bail, Context, Result};
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use uuid::Uuid;

/// 讀出來、改、寫回去一次只做一個：兩台裝置同時改、改的同時排的時間到了，都不會蓋掉對方。
static WRITE: Mutex<()> = Mutex::new(());
fn write_lock() -> std::sync::MutexGuard<'static, ()> {
    WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 最多幾個定時任務；名稱、那句話最多幾個字；每隔幾小時的範圍。
const LIMIT: usize = 30;
const NAME_CHARS: usize = 60;
const PROMPT_CHARS: usize = 20_000;
const MAX_HOURS: u32 = 24 * 7;
/// 多久看一次有沒有該跑的、做完沒事的、閒太久的。
const TICK_SECONDS: u64 = 20;
/// 做完了、你看過了，這麼久沒動靜就結束 CLI。
const IDLE_END_MS: u64 = 30 * 60 * 1000;
/// 做完了還沒人看：留著等你（收件箱照它寫「没看」），但最多留這麼久。
const UNSEEN_END_MS: u64 = 12 * 60 * 60 * 1000;
/// 沒事時請它回的那句話。
pub const QUIET: &str = "无需处理";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Schedule {
    /// 每天幾點（"09:00"）。
    Daily { time: String },
    /// 每週哪幾天（1＝週一…7＝週日）幾點。
    Weekly { days: Vec<u8>, time: String },
    /// 每隔幾小時，從建立（或改了間隔）的時候算起。
    Interval { hours: u32 },
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Automation {
    pub id: String,
    pub name: String,
    pub project_id: String,
    pub agent: String,
    pub prompt: String,
    /// 啟動參數（頁面照選的審批模式、模型、思考強度組好的）。
    #[serde(default)]
    pub args: Vec<String>,
    /// 頁面選的審批模式、模型、思考強度：編輯時帶回去，後端不看。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<Value>,
    /// 設定 → Agent 的哪一組配置；沒有時用預設的。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    pub schedule: Schedule,
    /// IANA 時區（建立時頁面所在的，例如 Asia/Taipei）：「每天 9 點」照它算。
    pub time_zone: String,
    /// 在自己的 worktree 裡做（倉庫有提交才行）。
    #[serde(default)]
    pub worktree: bool,
    /// 沒發現什麼（只回「无需处理」）就自動歸檔。
    #[serde(default = "yes")]
    pub quiet: bool,
    pub enabled: bool,
    pub created_at: u64,
    pub updated_at: u64,
    /// 每隔幾小時從這個時間算起（建立、改了間隔、重新打開時）。
    #[serde(default)]
    pub anchor_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_run_at: Option<u64>,
    /// 最近一次開的會話。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_session: Option<String>,
    /// 最近一次沒開成、或跳過的原因（開成了就清掉）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    /// 下一次（停用時沒有）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_run_at: Option<u64>,
}

fn yes() -> bool {
    true
}

/// 頁面送來的：新增時都要有（`args`、`start`、`profile`、`worktree`、`quiet`、`enabled` 可以省略），
/// 修改時只送改了的。
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Input {
    pub name: Option<String>,
    pub project_id: Option<String>,
    pub agent: Option<String>,
    pub prompt: Option<String>,
    pub args: Option<Vec<String>>,
    pub start: Option<Value>,
    /// 空字串是用預設的配置。
    pub profile: Option<String>,
    pub schedule: Option<Schedule>,
    pub time_zone: Option<String>,
    pub worktree: Option<bool>,
    pub quiet: Option<bool>,
    pub enabled: Option<bool>,
}

/// 「09:00」→（9, 0）。
fn clock(time: &str) -> Option<(i8, i8)> {
    let (hour, minute) = time.split_once(':')?;
    if hour.len() != 2 || minute.len() != 2 {
        return None;
    }
    let (hour, minute) = (hour.parse::<i8>().ok()?, minute.parse::<i8>().ok()?);
    ((0..24).contains(&hour) && (0..60).contains(&minute)).then_some((hour, minute))
}

fn zone(name: &str) -> Result<jiff::tz::TimeZone> {
    jiff::tz::TimeZone::get(name).with_context(|| format!("认不得这个时区：{name}"))
}

impl Schedule {
    fn check(&self) -> Result<()> {
        match self {
            Self::Daily { time } => {
                clock(time).context("时间要写成 09:00 这样")?;
            }
            Self::Weekly { days, time } => {
                clock(time).context("时间要写成 09:00 这样")?;
                if days.is_empty() || days.iter().any(|day| !(1..=7).contains(day)) {
                    bail!("每周至少选一天");
                }
            }
            Self::Interval { hours } => {
                if !(1..=MAX_HOURS).contains(hours) {
                    bail!("每隔 1 到 {MAX_HOURS} 小时");
                }
            }
        }
        Ok(())
    }
}

/// `after` 之後的下一次（毫秒）：每天、每週照 `time_zone` 的當地時間（夏令時跳過的時刻往後挪），
/// 每隔幾小時從 `anchor` 算起。
pub fn next_run(schedule: &Schedule, time_zone: &str, anchor: u64, after: u64) -> Option<u64> {
    let (days, time) = match schedule {
        Schedule::Interval { hours } => {
            let period = u64::from(*hours) * 3_600_000;
            if period == 0 {
                return None;
            }
            let anchor = anchor.min(after);
            return Some(anchor + ((after - anchor) / period + 1) * period);
        }
        Schedule::Daily { time } => (None, time),
        Schedule::Weekly { days, time } => (Some(days), time),
    };
    let (hour, minute) = clock(time)?;
    let tz = zone(time_zone).ok()?;
    let start = jiff::Timestamp::from_millisecond(i64::try_from(after).ok()?).ok()?;
    let mut date = start.to_zoned(tz.clone()).date();
    for _ in 0..9 {
        let weekday = date.weekday().to_monday_one_offset() as u8;
        if days.is_none_or(|days| days.contains(&weekday)) {
            let at = date.at(hour, minute, 0, 0).to_zoned(tz.clone()).ok()?;
            let millis = u64::try_from(at.timestamp().as_millisecond()).ok()?;
            if millis > after {
                return Some(millis);
            }
        }
        date = date.tomorrow().ok()?;
    }
    None
}

impl Automation {
    fn check(&self) -> Result<()> {
        let name = self.name.trim();
        if name.is_empty() {
            bail!("填写名称");
        }
        if name.chars().count() > NAME_CHARS {
            bail!("名称最多 {NAME_CHARS} 个字");
        }
        if self.prompt.trim().is_empty() {
            bail!("填写要它做什么");
        }
        if self.prompt.chars().count() > PROMPT_CHARS {
            bail!("要它做什么最多 {PROMPT_CHARS} 个字");
        }
        // 看得出忙閒、接得回對話的 CLI 才行（harness/ 的 `CLIS`）。
        if crate::harness::cli::of(&self.agent).is_none() {
            let names: Vec<_> = crate::harness::cli::CLIS
                .iter()
                .map(|cli| cli.name())
                .collect();
            bail!("定时任务只能用 {}", names.join(" 或 "));
        }
        if self.args.len() > 64
            || self
                .args
                .iter()
                .any(|arg| arg.len() > 4096 || arg.contains('\0'))
        {
            bail!("CLI 参数超过上限");
        }
        self.schedule.check()?;
        zone(&self.time_zone)?;
        Ok(())
    }

    /// 照現在的設定重算下一次：停用時沒有。
    fn reschedule(&mut self, at: u64) {
        self.next_run_at = self
            .enabled
            .then(|| next_run(&self.schedule, &self.time_zone, self.anchor_at, at))
            .flatten();
    }

    /// 交給 CLI 的那句話：沒事時請它只回「无需处理」，好自動歸檔。
    pub fn message(&self) -> String {
        if !self.quiet {
            return self.prompt.trim().to_string();
        }
        format!(
            "{}\n\n（这是定时任务「{}」自动开的会话。做完后如果没有需要我处理或知道的事，只回一行「{QUIET}」。）",
            self.prompt.trim(),
            self.name.trim()
        )
    }

    fn apply(&mut self, input: Input, at: u64) {
        let mut moved = false;
        if let Some(name) = input.name {
            self.name = name.trim().to_string();
        }
        if let Some(project) = input.project_id {
            self.project_id = project;
        }
        if let Some(agent) = input.agent {
            self.agent = agent;
        }
        if let Some(prompt) = input.prompt {
            self.prompt = prompt;
        }
        if let Some(args) = input.args {
            self.args = args;
        }
        if input.start.is_some() {
            self.start = input.start;
        }
        if let Some(profile) = input.profile {
            self.profile = (!profile.is_empty()).then_some(profile);
        }
        if let Some(schedule) = input.schedule {
            moved |= schedule != self.schedule;
            self.schedule = schedule;
        }
        if let Some(time_zone) = input.time_zone {
            self.time_zone = time_zone;
        }
        if let Some(worktree) = input.worktree {
            self.worktree = worktree;
        }
        if let Some(quiet) = input.quiet {
            self.quiet = quiet;
        }
        if let Some(enabled) = input.enabled {
            moved |= enabled && !self.enabled;
            self.enabled = enabled;
        }
        // 每隔幾小時：改了間隔、重新打開時從現在算起。
        if moved {
            self.anchor_at = at;
        }
        self.updated_at = at;
    }
}

/// 新增：照頁面送來的建一個，算好下一次。
pub fn create(state: &AppState, input: Input) -> Result<Automation> {
    let _write = write_lock();
    let at = now();
    if state.store.automations()?.len() >= LIMIT {
        bail!("定时任务最多 {LIMIT} 个");
    }
    let mut automation = Automation {
        id: Uuid::new_v4().to_string(),
        name: String::new(),
        project_id: String::new(),
        agent: String::new(),
        prompt: String::new(),
        args: Vec::new(),
        start: None,
        profile: None,
        schedule: Schedule::Daily {
            time: "09:00".into(),
        },
        time_zone: "UTC".into(),
        worktree: false,
        quiet: true,
        enabled: true,
        created_at: at,
        updated_at: at,
        anchor_at: at,
        last_run_at: None,
        last_session: None,
        last_error: None,
        next_run_at: None,
    };
    if input.schedule.is_none() || input.time_zone.is_none() || input.project_id.is_none() {
        bail!("缺少时间、时区或项目");
    }
    automation.apply(input, at);
    automation.anchor_at = at;
    check_project(state, &automation)?;
    automation.check()?;
    automation.reschedule(at);
    state.store.save_automation(&automation)?;
    Ok(automation)
}

fn check_project(state: &AppState, automation: &Automation) -> Result<()> {
    state
        .store
        .projects()?
        .iter()
        .any(|project| project.id == automation.project_id)
        .then_some(())
        .context("项目不存在")
}

/// 修改：只改送來的，重算下一次。
pub fn update(state: &AppState, id: &str, input: Input) -> Result<Option<Automation>> {
    let _write = write_lock();
    let Some(mut automation) = find(state, id)? else {
        return Ok(None);
    };
    let at = now();
    automation.apply(input, at);
    check_project(state, &automation)?;
    automation.check()?;
    automation.reschedule(at);
    state.store.save_automation(&automation)?;
    Ok(Some(automation))
}

fn find(state: &AppState, id: &str) -> Result<Option<Automation>> {
    Ok(state
        .store
        .automations()?
        .into_iter()
        .find(|item| item.id == id))
}

/// worktree 的名稱：auto-月日-時分-四個字（照定時任務的時區）。
fn run_name(automation: &Automation, at: u64) -> String {
    let local = jiff::Timestamp::from_millisecond(at as i64)
        .ok()
        .zip(zone(&automation.time_zone).ok())
        .map(|(time, tz)| time.to_zoned(tz).strftime("%m%d-%H%M").to_string())
        .unwrap_or_else(|| "run".into());
    let tail = Uuid::new_v4().simple().to_string()[..4].to_string();
    format!("auto-{local}-{tail}")
}

/// 跑一次：開新會話、把那句話排進去。上一次還在做時不疊著跑（`due` 是照時間跑的，這時記下跳過；
/// 你按的「立即运行」照樣開）。傳回開的會話，或沒開成的原因（也記在定時任務上）。
pub fn run(state: &AppState, automation: Automation, due: bool) -> Result<SessionInfo> {
    let at = now();
    let busy = due
        && automation
            .last_session
            .as_deref()
            .and_then(|id| state.sessions.live.lock().unwrap().get(id).cloned())
            .is_some_and(|runtime| {
                let running = runtime.info.lock().unwrap().status == "running";
                let idle = matches!(*runtime.cli.lock().unwrap(), Some((CliState::Idle, _)));
                running && !idle
            });
    let outcome = if busy {
        Err(anyhow::anyhow!("上一次还没做完，这次跳过了"))
    } else {
        launch(state, &automation, at)
    };
    // 開會話要一點時間：這中間可能改過、刪掉了，照現在存著的那份只改跑的結果（刪掉了就不寫回去）。
    let _write = write_lock();
    if let Some(mut current) = find(state, &automation.id)? {
        current.last_run_at = Some(at);
        match &outcome {
            Ok(info) => {
                current.last_session = Some(info.id.clone());
                current.last_error = None;
            }
            Err(error) => current.last_error = Some(format!("{error:#}")),
        }
        if due {
            current.reschedule(at);
        }
        state.store.save_automation(&current)?;
    }
    outcome
}

fn launch(state: &AppState, automation: &Automation, at: u64) -> Result<SessionInfo> {
    check_project(state, automation)?;
    let request = Launch {
        project_id: automation.project_id.clone(),
        agent: automation.agent.clone(),
        args: automation.args.clone(),
        title: None,
        cols: None,
        rows: None,
        initial_prompt: None,
        replaces: None,
        worktree: automation.worktree.then(|| crate::worktree::Request {
            name: run_name(automation, at),
            base: None,
        }),
        fork_of: None,
        parent: None,
        compare: None,
        profile: automation.profile.clone(),
        origin: None,
        review_of: None,
        automation: Some(automation.id.clone()),
        aside: false,
        ..Default::default()
    };
    let info = state.sessions.create(request)?;
    let runtime = state
        .sessions
        .live
        .lock()
        .unwrap()
        .get(&info.id)
        .cloned()
        .context("会话没有开起来")?;
    runtime
        .queue
        .lock()
        .unwrap()
        .push(&automation.message(), now())?;
    runtime.touch();
    state.sessions.changed.notify_waiters();
    Ok(info)
}

/// 每 20 秒：該跑的跑；做完了沒事的歸檔；歸檔了、沒改東西的 worktree 刪掉；做完閒太久的結束 CLI。
pub fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut stop = state.shutdown.subscribe();
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(TICK_SECONDS));
        loop {
            tokio::select! {
                _ = tick.tick() => {}
                _ = stop.wait_for(|stopped| *stopped) => return,
            }
            let state = Arc::clone(&state);
            let _ = tokio::task::spawn_blocking(move || sweep(&state)).await;
        }
    });
}

fn sweep(state: &AppState) {
    let at = now();
    let Ok(list) = state.store.automations() else {
        return;
    };
    for automation in list {
        if automation.enabled && automation.next_run_at.is_some_and(|next| next <= at) {
            if let Err(error) = run(state, automation, true) {
                crate::log_error!("定时任务没能开始：{error:#}");
            }
        }
    }
    let quiet: std::collections::HashSet<String> = state
        .store
        .automations()
        .unwrap_or_default()
        .into_iter()
        .filter(|item| item.quiet)
        .map(|item| item.id)
        .collect();
    for runtime in state.sessions.live_runtimes() {
        let info = runtime.info.lock().unwrap().clone();
        let Some(automation) = info.automation.as_deref() else {
            continue;
        };
        if info.status != "running" || runtime.hidden.lock().unwrap().is_some() {
            continue;
        }
        let Some((CliState::Idle, since)) = *runtime.cli.lock().unwrap() else {
            continue;
        };
        let waiting = runtime.queue.lock().unwrap().waiting();
        if waiting {
            continue;
        }
        let said = runtime
            .step
            .lock()
            .unwrap()
            .step
            .as_ref()
            .filter(|step| step.tool.is_none())
            .map(|step| step.text.clone());
        let idle = at.saturating_sub(since);
        let viewed = runtime
            .seen
            .lock()
            .unwrap()
            .is_some_and(|seen| seen >= since);
        if quiet.contains(automation) && said.as_deref().is_some_and(nothing_to_report) {
            let _ = state.sessions.hide(&info.id, true);
        } else if said.is_some() && ((viewed && idle > IDLE_END_MS) || idle > UNSEEN_END_MS) {
            let _ = state.sessions.terminate(&info.id);
        }
    }
    clean_worktrees(state);
}

/// 「无需处理」（前後的標點、引號不算）。
pub fn nothing_to_report(text: &str) -> bool {
    let core = text.trim_matches(|c: char| c.is_whitespace() || "。.!！「」\"'`*".contains(c));
    core == QUIET
}

/// 看過還有改動、留著的 worktree：這麼久之內不再看（每 20 秒對每個都跑一次 git 太浪費）。
const RECHECK_MS: u64 = 10 * 60 * 1000;
static CHECKED: Mutex<Option<std::collections::HashMap<String, u64>>> = Mutex::new(None);

/// 歸檔了（隱藏、已結束）的定時任務會話：worktree 裡沒有改動、也沒有新提交的，刪掉 worktree 與分支。
fn clean_worktrees(state: &AppState) {
    let Ok(hidden) = state.store.session_hidden() else {
        return;
    };
    let Ok(sessions) = state.store.sessions() else {
        return;
    };
    let projects = state.store.projects().unwrap_or_default();
    for info in sessions {
        if info.automation.is_none() || info.status == "running" || !hidden.contains_key(&info.id) {
            continue;
        }
        let Some(worktree) = info.worktree.as_ref().filter(|worktree| worktree.live()) else {
            continue;
        };
        let Some(project) = projects
            .iter()
            .find(|project| project.id == info.project_id)
        else {
            continue;
        };
        let project = std::path::Path::new(&project.path);
        // 同一個 worktree 還有在跑的（例如恢復出來的新執行）就先不動。
        let in_use = state.sessions.live_runtimes().iter().any(|runtime| {
            let other = runtime.info.lock().unwrap();
            other.status == "running"
                && other
                    .worktree
                    .as_ref()
                    .is_some_and(|other| other.path == worktree.path)
        });
        if in_use {
            continue;
        }
        if worktree.exists() {
            let at = now();
            let recent = CHECKED
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .get_or_insert_with(Default::default)
                .get(&worktree.path)
                .is_some_and(|checked| at.saturating_sub(*checked) < RECHECK_MS);
            if recent {
                continue;
            }
            let status = crate::worktree::status(project, worktree);
            if status.changes > 0 || status.ahead.unwrap_or(1) > 0 {
                CHECKED
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .get_or_insert_with(Default::default)
                    .insert(worktree.path.clone(), at);
                continue;
            }
            let options = crate::worktree::Removal {
                force: false,
                delete_branch: true,
                force_branch: false,
            };
            if crate::worktree::remove(project, worktree, options).is_err() {
                continue;
            }
        }
        let _ = crate::worktree_api::mark_removed(state, &worktree.path);
    }
}

// ---------- API ----------

fn bad(error: impl std::fmt::Display) -> ApiError {
    ApiError(StatusCode::BAD_REQUEST, error.to_string())
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(bad)?
        .map_err(bad)
}

pub async fn list(State(state): State<Arc<AppState>>) -> Result<Json<Value>, ApiError> {
    let list = blocking(move || state.store.automations()).await?;
    Ok(Json(json!({ "automations": list })))
}

pub async fn add(
    State(state): State<Arc<AppState>>,
    Json(input): Json<Input>,
) -> Result<(StatusCode, Json<Automation>), ApiError> {
    let created = blocking(move || create(&state, input)).await?;
    Ok((StatusCode::CREATED, Json(created)))
}

pub async fn edit(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(input): Json<Input>,
) -> Result<Json<Automation>, ApiError> {
    blocking(move || update(&state, &id, input))
        .await?
        .map(Json)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "定时任务不存在".into()))
}

pub async fn remove(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let deleted = blocking(move || state.store.delete_automation(&id)).await?;
    if !deleted {
        return Err(ApiError(StatusCode::NOT_FOUND, "定时任务不存在".into()));
    }
    Ok(Json(json!({ "deleted": true })))
}

/// 立即运行：不管排的時間，現在就開一次（下一次照舊）。
pub async fn run_now(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<(StatusCode, Json<SessionInfo>), ApiError> {
    let info = blocking(move || {
        let automation = find(&state, &id)?.context("定时任务不存在")?;
        run(&state, automation, false)
    })
    .await?;
    Ok((StatusCode::CREATED, Json(info)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAY: u64 = 86_400_000;
    // 2026-10-26T00:00:00Z（週一）。
    const MONDAY: u64 = 1_792_972_800_000;

    #[test]
    fn daily_and_weekly_follow_the_local_clock() {
        let daily = Schedule::Daily {
            time: "09:00".into(),
        };
        // 台北 09:00 是 UTC 01:00：週一 00:00 UTC 之後的下一次是週一 01:00 UTC。
        assert_eq!(
            next_run(&daily, "Asia/Taipei", 0, MONDAY),
            Some(MONDAY + 3_600_000)
        );
        // 剛好在那一刻之後：換到隔天。
        assert_eq!(
            next_run(&daily, "Asia/Taipei", 0, MONDAY + 3_600_000),
            Some(MONDAY + DAY + 3_600_000)
        );
        let weekly = Schedule::Weekly {
            days: vec![3, 5],
            time: "21:30".into(),
        };
        // 週三、週五 21:30 UTC。
        assert_eq!(
            next_run(&weekly, "UTC", 0, MONDAY),
            Some(MONDAY + 2 * DAY + 21 * 3_600_000 + 30 * 60_000)
        );
        assert_eq!(
            next_run(&weekly, "UTC", 0, MONDAY + 3 * DAY),
            Some(MONDAY + 4 * DAY + 21 * 3_600_000 + 30 * 60_000)
        );
        // 夏令時結束日：紐約當地 01:30 出現兩次，照第一次（夏令時）算。
        let early = Schedule::Daily {
            time: "01:30".into(),
        };
        let october_31 = MONDAY + 5 * DAY + 12 * 3_600_000;
        assert_eq!(
            next_run(&early, "America/New_York", 0, october_31),
            Some(MONDAY + 6 * DAY + 5 * 3_600_000 + 30 * 60_000)
        );
    }

    #[test]
    fn intervals_count_from_their_anchor() {
        let every = Schedule::Interval { hours: 6 };
        let anchor = MONDAY + 7 * 60_000;
        assert_eq!(
            next_run(&every, "UTC", anchor, anchor),
            Some(anchor + 6 * 3_600_000)
        );
        assert_eq!(
            next_run(&every, "UTC", anchor, anchor + 13 * 3_600_000),
            Some(anchor + 18 * 3_600_000)
        );
    }

    #[test]
    fn schedules_and_fields_are_checked() {
        for time in ["9:00", "24:00", "09:60", "0900", "ab:cd"] {
            assert!(
                Schedule::Daily { time: time.into() }.check().is_err(),
                "{time}"
            );
        }
        assert!(Schedule::Weekly {
            days: vec![],
            time: "09:00".into()
        }
        .check()
        .is_err());
        assert!(Schedule::Weekly {
            days: vec![0],
            time: "09:00".into()
        }
        .check()
        .is_err());
        assert!(Schedule::Interval { hours: 0 }.check().is_err());
        assert!(Schedule::Interval { hours: 169 }.check().is_err());
        assert!(zone("Mars/Base").is_err());
        assert!(zone("Asia/Taipei").is_ok());
    }

    #[test]
    fn quiet_runs_are_asked_to_say_so() {
        let automation = Automation {
            id: "a".into(),
            name: " 每日巡检 ".into(),
            project_id: "p".into(),
            agent: "claude".into(),
            prompt: "看看昨天的提交有没有问题\n".into(),
            args: vec![],
            start: None,
            profile: None,
            schedule: Schedule::Interval { hours: 1 },
            time_zone: "UTC".into(),
            worktree: true,
            quiet: true,
            enabled: true,
            created_at: 0,
            updated_at: 0,
            anchor_at: 0,
            last_run_at: None,
            last_session: None,
            last_error: None,
            next_run_at: None,
        };
        assert_eq!(
            automation.message(),
            "看看昨天的提交有没有问题\n\n（这是定时任务「每日巡检」自动开的会话。做完后如果没有需要我处理或知道的事，只回一行「无需处理」。）"
        );
        let plain = Automation {
            quiet: false,
            ..automation
        };
        assert_eq!(plain.message(), "看看昨天的提交有没有问题");
        for said in ["无需处理", "「无需处理」", "无需处理。", " **无需处理** "]
        {
            assert!(nothing_to_report(said), "{said}");
        }
        for said in ["无需处理：但是有一个问题", "发现了问题", ""] {
            assert!(!nothing_to_report(said), "{said}");
        }
    }
}
