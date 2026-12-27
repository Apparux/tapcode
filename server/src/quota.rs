//! 方案額度的用量速度與提醒。
//!
//! Claude Code 的 statusLine（每個 Tap-Code 會話各存一份，見 statusline.rs）與 Codex 紀錄裡的
//! `rate_limits` 都是整個帳號共用的額度：收到來源檔案寫入事件後取各時間窗最新的一份，算出最近的速度
//! （「照這個速度約 1 小時 40 分後用完」），用到 80%、95% 與時間窗重置時推送通知到訂閱的裝置，也送到通知渠道。
//! 某個模型自己的額度（Opus、Fable…）statusLine 不回報，用完時紀錄裡那一句也記下來
//! （limit_message.rs）。各時間窗最新的數字存在資料目錄，重新啟動、會話都結束了也照樣顯示，
//! 有變動時推給開著的頁面（events.rs）。
//! 只讀 CLI 自己寫下的數字，不呼叫任何額度的介面；推送只是通知，不會替你送出任何東西。

use crate::{push::Message, storage::now, AppState};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};

const FOLLOW_KEY: &str = "quota:sources";
/// 樣本留多久、最多幾筆（每週額度也只看最近的速度）。
const KEEP_MS: u64 = 6 * 3_600_000;
const KEEP_SAMPLES: usize = 600;
/// 沒變也每隔這麼久記一筆（速度的時間軸才連得起來）。
const RESAMPLE_MS: u64 = 5 * 60_000;
/// 「最近的速度」看多長的一段，至少要隔多久才算得出來。
const RECENT_MS: u64 = 90 * 60_000;
const MIN_SPAN_MS: u64 = 10 * 60_000;
/// 兩次讀到的重設時間差這麼多以內算同一個時間窗（CLI 回報的秒數可能有一點出入）。
const SAME_WINDOW_S: u64 = 120;
/// 百分比差不到這麼多算同一個數字（存檔再讀回來，小數的最後一位可能不同）。
const SAME_USED: f64 = 1e-6;
/// 同一個來源的數字掉這麼多點以上才算額度重置：同一個會話的平行請求（子代理）回應順序顛倒時會差一兩點，
/// 當成重置的話提醒過的級別會被清掉、重複推送。
const RESET_DROP: f64 = 3.0;
/// 別的來源剛回報的數字比記著的少這麼多，就是額度重置了（重置之後才開的新會話）；少得不多時可能只是回應
/// 晚到，等記著的數字 [`LAG_MS`] 沒有新的回報再認。
const RESET_GAP: f64 = 20.0;
/// 請求送出到數字寫進來源，最多落後這麼久：重置或換時間窗之後這段時間內還可能收到舊的回應。
const LAG_MS: u64 = 10 * 60_000;
/// 不是 statusLine 的來源，名稱的開頭：CLI 的紀錄檔、紀錄裡「用完額度」那一句。它們的時間是 CLI 寫下那一行的
/// 時間；statusLine 的是檔案寫入的時間，畫面重畫也會更新。
const LOG_SOURCE: &str = "log:";
const HIT_SOURCE: &str = "hit:";
/// 太舊的數字（CLI 很久沒回報）不拿來提醒。
const STALE_MS: u64 = 3 * 3_600_000;
const LEVELS: [u8; 2] = [95, 80];
/// 各時間窗最新的數字留多久：這麼久都沒有新的（不再用這個 CLI）就不再顯示。
const KEEP_LATEST_MS: u64 = 14 * 86_400_000;
/// 「约可花」只看這台機器一直看著的那幾段：相鄰兩筆隔不到這麼久才算接得上。隔太久的那一段
/// 這台機器沒在看，額度可能是別的機器、別的裝置、網頁版用掉的，這台的紀錄裡沒有，整段不算。
const OBSERVE_GAP_MS: u64 = 10 * 60_000;

#[derive(Debug, Clone, Copy, PartialEq)]
struct Sample {
    at: u64,
    used: f64,
    resets_at: Option<u64>,
}

/// 這台機器看著的那幾段裡，額度漲了幾個百分點、同一段時間這台機器上花了多少（依 API 標價）。
/// 「约可花」= 花費 ÷ 百分點 × 100：不拿時間窗開始以來的總花費去除，換了機器（以前的紀錄不在了）、
/// 先在別處用過都不會算偏。存在資料目錄，重新啟動後接著算；新的時間窗重新算。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Observed {
    /// 哪一個時間窗（重設時間，Unix 秒）
    resets_at: Option<u64>,
    /// 上一筆：下一段從這裡接
    last_at: u64,
    last_used: f64,
    /// 接得上的那幾段加起來
    points: f64,
    usd: f64,
}

/// 接得上的一段（`from` 之後到 `to` 為止，額度漲了 `points`）：花費等一下在鎖外面算。
#[derive(Debug, Clone, PartialEq)]
struct Segment {
    key: String,
    agent: String,
    kind: String,
    from: u64,
    to: u64,
    points: f64,
}

/// 一個 CLI 一個時間窗最新的數字。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Reading {
    pub agent: String,
    pub kind: String,
    pub used: f64,
    /// 重設時間（Unix 秒）。
    pub resets_at: Option<u64>,
    pub window_minutes: Option<u64>,
    /// CLI 回報這個數字的時間（毫秒）。
    pub at: u64,
}

/// 團隊用的已用完時間窗；重設時間統一為毫秒，不讓團隊重新解析各 CLI 的來源。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Exhaustion {
    pub agent: String,
    pub kind: String,
    pub label: String,
    pub resets_at: Option<u64>,
    pub observed_at: u64,
}

impl Exhaustion {
    pub fn same_window(&self, other: &Self) -> bool {
        self.agent == other.agent
            && self.kind == other.kind
            && (self.resets_at.is_none()
                || other.resets_at.is_none()
                || same_window(
                    self.resets_at.map(|at| at / 1000),
                    other.resets_at.map(|at| at / 1000),
                ))
    }
}

/// 給網頁的：目前用了多少、最近的速度、照這個速度什麼時候用完。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Window {
    pub agent: String,
    pub kind: String,
    pub used_percent: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
    /// 時間窗的長度（Codex 有給；Claude Code 照種類推）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window_minutes: Option<u64>,
    /// 每小時用掉幾個百分點（算不出來時省略）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub per_hour: Option<f64>,
    /// 照這個速度用完的時間（Unix 秒）；重置前用不完時省略、`lasts` 為真。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runs_out_at: Option<u64>,
    pub lasts: bool,
    /// 速度是看最近一段（recent）還是整個時間窗的平均（average）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub basis: Option<&'static str>,
    pub at: u64,
    /// 時間窗開始的時間（Unix 秒）：重置時間減去時間窗的長度。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub starts_at: Option<u64>,
    /// 時間窗開始以來，這台機器上的用量依 API 標價估算的花費（美元）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spent_usd: Option<f64>,
    /// 有查不到價格的紀錄（花費偏低）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub spent_partial: bool,
    /// 推算整個時間窗大約能花多少：這台機器看著的那幾段裡，同一段時間的花費 ÷ 額度漲的百分點
    /// （見 [`Observed`]）；看到的還太少時推不準，省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub budget_usd: Option<f64>,
    /// 這個時間窗裡這台機器看著的百分點（推算「约可花」根據的；不到 5 點時還在估算）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub budget_points: Option<f64>,
}

/// 推算整個時間窗能花多少，至少要看著額度漲這麼多點（%）：CLI 回報的是整數，太少時比例誤差太大。
const BUDGET_MIN_PERCENT: f64 = 5.0;

impl Window {
    /// 填上時間窗開始以來這台機器上的花費（`spent` 是 `starts_at` 以來的）。
    ///
    /// 這台機器花的一定算在已用的百分比裡，所以整個時間窗至少能花「花費 ÷ 已用比例」：看著的那幾段
    /// 推算出來的比這個少（同時在別處用會讓它偏低），就用這個。已用不到 5% 時比例誤差太大，不拿來比。
    pub fn with_spent(mut self, spent: crate::usage::Spent) -> Self {
        if self.kind.starts_with("gemini-") || self.kind.starts_with("3p-") {
            return self;
        }
        self.spent_usd = Some((spent.usd * 100.0).round() / 100.0);
        self.spent_partial = spent.partial;
        self.at_least_spent();
        self
    }

    /// 「约可花」不少於這台機器的花費 ÷ 已用比例（見 `with_spent`；跟 `with_observed` 誰先誰後都一樣）。
    fn at_least_spent(&mut self) {
        let (Some(budget), Some(spent)) = (self.budget_usd, self.spent_usd) else {
            return;
        };
        if self.used_percent >= BUDGET_MIN_PERCENT && spent > 0.0 {
            let floor = (spent / self.used_percent * 100.0).round();
            self.budget_usd = Some(budget.max(floor));
        }
    }

    /// 只算這個模型的時間窗（例如每週的 Opus 額度）：`seven_day_opus` 的 `opus`。
    pub fn family(&self) -> Option<&str> {
        family(&self.kind)
    }

    /// 照這台機器看著的那幾段推算整個時間窗能花多少。
    fn with_observed(mut self, observed: Option<&Observed>) -> Self {
        let Some(observed) =
            observed.filter(|observed| same_window(observed.resets_at, self.resets_at))
        else {
            return self;
        };
        self.budget_points = Some((observed.points * 10.0).round() / 10.0);
        self.budget_usd = (observed.points >= BUDGET_MIN_PERCENT && observed.usd > 0.0)
            .then(|| (observed.usd / observed.points * 100.0).round());
        self.at_least_spent();
        self
    }
}

fn family(kind: &str) -> Option<&str> {
    kind.strip_prefix("seven_day_")
}

/// 每個時間窗提醒到哪了（存在資料目錄，重新啟動不會再提醒一次）。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
struct Alerted {
    resets_at: u64,
    /// 已經提醒過的最高一級（0、80、95）。
    level: u8,
    /// 這個時間窗用到的最高百分比。
    peak: f64,
    /// 重置的通知送過了。
    reset_sent: bool,
}

/// 紀錄檔看過時的大小與修改時間：沒變就不再讀一次。
type Mark = (u64, Option<SystemTime>);

/// 各支援帳號切換的 CLI 最近一次觀測到的作用中帳號、世代，以及無標記升級前會話所歸屬的世代。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountSlot {
    active_account_id: Option<String>,
    generation: u64,
    #[serde(default)]
    unmarked_generation: u64,
}

#[derive(Default)]
struct State {
    samples: HashMap<(String, String), VecDeque<Sample>>,
    latest: HashMap<(String, String), Reading>,
    alerts: HashMap<String, Alerted>,
    /// 「CLI/時間窗」→ 這台機器看著的那幾段（推算「约可花」）。
    observed: HashMap<String, Observed>,
    /// 執行中的 Claude Code 會話紀錄檔裡「用完額度」那一句（檔案沒變就用上次的）。
    hits: HashMap<PathBuf, (Mark, Vec<Reading>)>,
    /// 每個來源上次回報的內容與各時間窗現在這一段（見 `settle`）。
    sources: Sources,
    /// 各支援帳號切換 CLI 目前已採計讀數對應的帳號與世代。
    account_slots: HashMap<String, AccountSlot>,
    loaded: bool,
}

/// 決定各時間窗現在是多少要記得的東西，存在資料目錄：重新啟動後，還帶著重置前數字的會話重畫時認得出來。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
struct Sources {
    /// 來源 →「CLI/時間窗」→ 上次回報的內容。
    seen: BTreeMap<String, BTreeMap<String, Source>>,
    /// 「CLI/時間窗」→ 現在這一段。
    tracks: BTreeMap<String, Track>,
    /// 啟動之後看過一輪：之後才出現的會話，第一次回報的一定是新的數字；啟動時就在的可能只是重畫。
    #[serde(skip)]
    ready: bool,
}

/// 一個來源上次回報的一個時間窗。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Source {
    resets_at: Option<u64>,
    used: f64,
    /// 內容（百分比或時間窗）最後一次變動的時間：CLI 重畫畫面會重寫同一份數字，那不算新的回報。
    since: u64,
}

/// 一個時間窗現在這一段：從換了時間窗、或額度被重置開始。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Track {
    resets_at: Option<u64>,
    window_minutes: Option<u64>,
    used: f64,
    /// 這一段從何時開始：內容在這之前就沒變過的來源還帶著上一段的數字，不採信。
    start: u64,
    /// 採用的來源最後一次有新內容的時間。
    last: u64,
    /// `used` 最後一次有來源回報的時間。
    peak: u64,
    /// 上一段的時間窗：剛換過來時，晚到的舊回應不算又換回去。
    left: Option<u64>,
}

impl Sources {
    /// 切換帳號：這個 CLI 記得的都是上一個帳號的。
    fn clear(&mut self, agent: &str) {
        let prefix = format!("{agent}/");
        self.tracks.retain(|key, _| !key.starts_with(&prefix));
        for windows in self.seen.values_mut() {
            windows.retain(|key, _| !key.starts_with(&prefix));
        }
        self.seen.retain(|_, windows| !windows.is_empty());
    }
}

#[derive(Default)]
pub struct Quota {
    state: Mutex<State>,
    changed: tokio::sync::watch::Sender<()>,
}

/// 要推出去的提醒。
#[derive(Debug, Clone, PartialEq)]
struct Alert {
    tag: String,
    title: String,
    body: String,
}

pub fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut shutdown = state.shutdown.subscribe();
        let mut changes = state.follows.subscribe();
        state.follows.follow(FOLLOW_KEY, Default::default());
        let mut reload = true;
        'worker: loop {
            let worker = Arc::clone(&state);
            let Ok(deadline) = tokio::task::spawn_blocking(move || check(&worker, reload)).await
            else {
                break;
            };
            let expiry = async {
                if let Some(at) = deadline {
                    tokio::time::sleep(Duration::from_millis(at.saturating_sub(now()))).await;
                } else {
                    std::future::pending::<()>().await;
                }
            };
            tokio::pin!(expiry);
            reload = loop {
                tokio::select! {
                    _ = shutdown.changed() => break 'worker,
                    _ = &mut expiry => break false,
                    event = changes.recv() => match event {
                        Ok(key) if key != FOLLOW_KEY => continue,
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => break 'worker,
                        _ => break true,
                    }
                }
            };
            if reload {
                // 只合併已發生的寫入；訂閱點先移至現在，讀取期間的新事件留給下一輪。
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = tokio::time::sleep(Duration::from_millis(750)) => {}
                }
                changes = state.follows.subscribe();
            }
        }
        state.follows.unfollow(FOLLOW_KEY);
    });
}

fn alerts_file(state: &AppState) -> Option<PathBuf> {
    Some(
        state
            .sessions
            .statusline_dir()?
            .parent()?
            .join("quota-alerts.json"),
    )
}

/// 各時間窗最新的數字存在哪（跟提醒的紀錄放在一起）。
fn latest_file(state: &AppState) -> Option<PathBuf> {
    Some(alerts_file(state)?.with_file_name("quota-latest.json"))
}

/// 這台機器看著的那幾段（推算「约可花」）存在哪。
fn observed_file(state: &AppState) -> Option<PathBuf> {
    Some(alerts_file(state)?.with_file_name("quota-observed.json"))
}

/// 各來源上次回報的內容與各時間窗現在這一段（重新啟動後不跳回重置前的數字）存在哪。
fn sources_file(state: &AppState) -> Option<PathBuf> {
    Some(alerts_file(state)?.with_file_name("quota-sources.json"))
}

/// 各支援帳號切換的 CLI 上次存檔時的作用中帳號（避免重啟後把上個帳號的額度載回）。
fn accounts_file(state: &AppState) -> Option<PathBuf> {
    Some(alerts_file(state)?.with_file_name("quota-accounts.json"))
}

fn active_account_slots(state: &AppState) -> HashMap<String, AccountSlot> {
    let mut slots = HashMap::new();
    for cli in crate::harness::cli::CLIS {
        if cli.profile_accounts().is_none() {
            continue;
        }
        let unmarked_generation = crate::accounts::unmarked_generation(&state.store, cli.id());
        let slot = state
            .store
            .agent_account_slot(cli.id())
            .ok()
            .flatten()
            .map(|row| AccountSlot {
                active_account_id: row.active_account_id,
                generation: row.generation,
                unmarked_generation,
            })
            .unwrap_or(AccountSlot {
                active_account_id: None,
                generation: 0,
                unmarked_generation,
            });
        slots.insert(cli.id().to_string(), slot);
    }
    slots
}

/// 判斷某份 statusLine 讀數是否屬於目前作用中帳號（以世代為主比對，`"default"` 與 `None` 視為相同）：
/// - 未設定任何帳號（`active_account_id: None, generation: 0`）：接受未帶帳號標記或標記 `"default"` 且世代為 0 的讀數；
/// - 剛收錄預設帳號但尚未切換（`active_account_id: Some(id), generation: 0`）：保留收錄前無標記會話與同帳號世代 0 讀數；
/// - 升級時仍在執行的舊會話（完全無 `account_id`／`account_generation`）：歸到遷移時記下的 `unmarked_generation`，
///   當前世代仍等於 `unmarked_generation` 時照常採計，升級後切換帳號（`generation != unmarked_generation`）自動濾除。
fn reading_matches_slot(
    account_id: Option<&str>,
    account_generation: Option<u64>,
    current: &AccountSlot,
) -> bool {
    let effective_gen = account_generation.unwrap_or(current.unmarked_generation);
    if effective_gen != current.generation {
        return false;
    }
    let normalized_id = account_id.filter(|id| !id.is_empty() && *id != "default");
    match (normalized_id, current.active_account_id.as_deref()) {
        (Some(id), Some(active)) => id == active,
        (Some(_), None) => false,
        (None, _) => true,
    }
}

/// 判斷槽位是否屬於實質切換（需要清除上一個帳號的額度快取）。
/// 收錄預設帳號（`active_account_id: None -> Some(id)` 且 `generation` 未變）或自舊版遷移後首次啟動
/// （`previous` 為 `None` 且 `generation == unmarked_generation`）屬於同一個本機帳號，不清空既有額度。
fn slot_switched(previous: Option<&AccountSlot>, current: &AccountSlot) -> bool {
    match previous {
        Some(prev) => {
            if prev.generation != current.generation {
                return true;
            }
            matches!(
                (&prev.active_account_id, &current.active_account_id),
                (Some(a), Some(b)) if a != b
            )
        }
        None => current.generation != current.unmarked_generation,
    }
}

fn clear_agent_state(quota: &mut State, agent: &str) -> bool {
    let before_latest = quota.latest.len();
    quota.latest.retain(|(id, _), _| id != agent);
    let before_samples = quota.samples.len();
    quota.samples.retain(|(id, _), _| id != agent);
    let observed_prefix = format!("{agent}/");
    let before_observed = quota.observed.len();
    quota
        .observed
        .retain(|key, _| !key.starts_with(&observed_prefix));
    quota.sources.clear(agent);
    let alert_prefix = format!("{agent}:");
    let before_alerts = quota.alerts.len();
    quota
        .alerts
        .retain(|key, _| !key.starts_with(&alert_prefix));
    quota.latest.len() != before_latest
        || quota.samples.len() != before_samples
        || quota.observed.len() != before_observed
        || quota.alerts.len() != before_alerts
}

/// 帳號切換成功後立即清除該 CLI 的舊帳號額度快取，並喚醒額度監看重讀。
pub fn notify_account_changed(state: &AppState, agent: &str) {
    let slots = active_account_slots(state);
    let file = alerts_file(state);
    let saved = latest_file(state);
    let observed_path = observed_file(state);
    let accounts_path = accounts_file(state);
    let sources_path = sources_file(state);
    let cleared = {
        let mut quota = state.quota.state.lock().unwrap();
        let cleared = clear_agent_state(&mut quota, agent);
        if let Some(slot) = slots.get(agent) {
            quota.account_slots.insert(agent.to_string(), slot.clone());
        }
        if quota.loaded {
            if let (Some(path), Ok(text)) = (&sources_path, serde_json::to_vec(&quota.sources)) {
                let _ = write_atomic(path, &text);
            }
            if cleared {
                let mut latest: Vec<&Reading> = quota.latest.values().collect();
                latest.sort_by(|a, b| (&a.agent, &a.kind).cmp(&(&b.agent, &b.kind)));
                if let (Some(path), Ok(text)) = (&saved, serde_json::to_vec(&latest)) {
                    let _ = write_atomic(path, &text);
                }
                if let (Some(path), Ok(text)) =
                    (&observed_path, serde_json::to_vec(&quota.observed))
                {
                    let _ = write_atomic(path, &text);
                }
                if let (Some(path), Ok(text)) = (&file, serde_json::to_vec(&quota.alerts)) {
                    let _ = write_atomic(path, &text);
                }
            }
            if let (Some(path), Ok(text)) =
                (&accounts_path, serde_json::to_vec(&quota.account_slots))
            {
                let _ = write_atomic(path, &text);
            }
        }
        cleared
    };
    if cleared {
        state.quota.changed.send_replace(());
    }
    state.follows.notify_key(FOLLOW_KEY);
}

fn check(state: &AppState, reload: bool) -> Option<u64> {
    let current_slots = active_account_slots(state);
    let sources = if reload {
        let mut hits = std::mem::take(&mut state.quota.state.lock().unwrap().hits);
        let mut targets = crate::follow::Targets::default();
        let result = readings(state, &mut hits, &mut targets, &current_slots);
        targets.files.sort();
        targets.files.dedup();
        state.follows.retarget(FOLLOW_KEY, targets);
        state.quota.state.lock().unwrap().hits = hits;
        result
    } else {
        Default::default()
    };
    let at = now();
    let file = alerts_file(state);
    let saved = latest_file(state);
    let observed_path = observed_file(state);
    let accounts_path = accounts_file(state);
    let sources_path = sources_file(state);
    let (alerts, segments, mut observed_changed, latest_changed) = {
        let mut quota = state.quota.state.lock().unwrap();
        let mut changed = false;
        let mut remembered = quota.sources.clone();
        if !quota.loaded {
            quota.loaded = true;
            quota.alerts = file
                .as_deref()
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            quota.observed = observed_path
                .as_deref()
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            quota.account_slots = accounts_path
                .as_deref()
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            quota.sources = sources_path
                .as_deref()
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            remembered = quota.sources.clone();
            // 上次記下的：重新啟動後、會話都結束了也照樣有。
            let previous: Vec<Reading> = saved
                .as_deref()
                .and_then(|path| std::fs::read(path).ok())
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default();
            for reading in &previous {
                changed |= record(&mut quota, reading);
            }
        }
        // 若支援帳號切換的 CLI 作用中帳號已實質切換，清除上一個帳號的讀數、速度樣本與提醒，不讓舊帳號數字殘留。
        let mut slots_changed = false;
        for (agent, slot) in &current_slots {
            let prev = quota.account_slots.get(agent).cloned();
            if slot_switched(prev.as_ref(), slot) {
                if clear_agent_state(&mut quota, agent) {
                    changed = true;
                }
            }
            if prev.as_ref() != Some(slot) {
                quota.account_slots.insert(agent.clone(), slot.clone());
                slots_changed = true;
            }
        }
        if slots_changed {
            if let (Some(path), Ok(text)) =
                (&accounts_path, serde_json::to_vec(&quota.account_slots))
            {
                let _ = write_atomic(path, &text);
            }
        }
        let mut readings = Vec::new();
        if reload {
            let (picked, adopted) = adopt(&mut quota, &sources);
            readings = picked;
            changed |= adopted;
        }
        let before = quota.latest.len();
        quota
            .latest
            .retain(|_, reading| at.saturating_sub(reading.at) <= KEEP_LATEST_MS);
        changed |= quota.latest.len() != before;
        let State {
            latest, sources, ..
        } = &mut *quota;
        sources.tracks.retain(|key, _| {
            latest
                .values()
                .any(|reading| reading_key(reading) == key.as_str())
        });
        if (&sources.seen, &sources.tracks) != (&remembered.seen, &remembered.tracks) {
            if let (Some(path), Ok(text)) = (&sources_path, serde_json::to_vec(sources)) {
                let _ = write_atomic(path, &text);
            }
        }
        if changed {
            let mut latest: Vec<&Reading> = quota.latest.values().collect();
            latest.sort_by(|a, b| (&a.agent, &a.kind).cmp(&(&b.agent, &b.kind)));
            if let (Some(path), Ok(text)) = (&saved, serde_json::to_vec(&latest)) {
                let _ = write_atomic(path, &text);
            }
        }
        // 照時間先後接上這台機器看著的那幾段。
        let observed = quota.observed.clone();
        let mut ordered: Vec<&Reading> = readings.iter().collect();
        ordered.sort_by_key(|reading| reading.at);
        let segments: Vec<Segment> = ordered
            .into_iter()
            .filter_map(|reading| observe(&mut quota.observed, reading))
            .collect();
        quota
            .observed
            .retain(|_, observed| at.saturating_sub(observed.last_at) <= KEEP_LATEST_MS);
        let observed_changed = quota.observed != observed;
        let quota = &mut *quota;
        let before = quota.alerts.clone();
        let alerts = decide(&mut quota.alerts, &quota.latest, at);
        if quota.alerts != before {
            if let (Some(path), Ok(text)) = (&file, serde_json::to_vec(&quota.alerts)) {
                let _ = write_atomic(path, &text);
            }
        }
        (alerts, segments, observed_changed, changed)
    };
    // 每一段這台機器上花了多少：要讀用量紀錄，在鎖外面算。同一份 statusLine 的幾個時間窗
    // （5 小時、每週）是同一段時間，算一次就好。
    let mut prices: HashMap<(String, Option<String>, u64, u64), f64> = HashMap::new();
    let mut priced: Vec<(String, f64, f64)> = Vec::new();
    for segment in &segments {
        let native = &state.sessions.native;
        let Some(agent) = native.harness(&segment.agent).map(|harness| harness.id()) else {
            continue;
        };
        let family = family(&segment.kind);
        let usd = *prices
            .entry((
                segment.agent.clone(),
                family.map(String::from),
                segment.from,
                segment.to,
            ))
            .or_insert_with(|| {
                crate::usage::spend_since(
                    &native.harnesses,
                    agent,
                    segment.from + 1,
                    family,
                    segment.to,
                    &state.usage,
                )
                .usd
            });
        priced.push((segment.key.clone(), segment.points, usd));
    }
    {
        let mut quota = state.quota.state.lock().unwrap();
        for (key, points, usd) in priced {
            if let Some(observed) = quota.observed.get_mut(&key) {
                observed.points += points;
                observed.usd += usd;
                observed_changed = true;
            }
        }
        if observed_changed {
            if let (Some(path), Ok(text)) = (&observed_path, serde_json::to_vec(&quota.observed)) {
                let _ = write_atomic(path, &text);
            }
        }
    }
    if latest_changed || observed_changed {
        state.quota.changed.send_replace(());
    }
    // 推給訂閱的裝置，也交給連著通知串流的本機 App（見 push::stream）與通知渠道（Bark、Webhook，見 channels.rs）。
    // 跟系統推送一樣，不看頁面在不在眼前（sw.js 每一則都顯示）。
    for alert in alerts {
        state
            .push
            .dispatch(Message::quota(alert.title, alert.body, alert.tag, at));
    }
    let quota = state.quota.state.lock().unwrap();
    quota
        .latest
        .values()
        .flat_map(|r| {
            let reset = quota
                .alerts
                .get(&format!("{}:{}", r.agent, r.kind))
                .filter(|a| a.level > 0 && !a.reset_sent)
                .map(|a| a.resets_at * 1000 + 30_000);
            std::iter::once(r.at.saturating_add(KEEP_LATEST_MS + 1)).chain(reset)
        })
        .min()
}

fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let temporary = path.with_extension(format!("json.{}", std::process::id()));
    std::fs::write(&temporary, bytes)?;
    std::fs::rename(&temporary, path)
}

/// 採用這一輪各來源回報的數字：認出重置與換時間窗，記進 `latest`。傳回採用的那幾筆，與最新的數字有沒有變。
fn adopt(quota: &mut State, sources: &[(String, Reading)]) -> (Vec<Reading>, bool) {
    let mut resets = Vec::new();
    if !quota.sources.ready {
        if quota.sources.seen.is_empty() {
            // 沒有上次記得的來源（剛升級）：存下的數字是不是重置前的，只能照現在各會話的 statusLine 看。
            resets = unsupported(&quota.latest, sources);
        }
        for saved in quota.latest.values() {
            let key = reading_key(saved);
            let reset = resets.iter().find(|reading| reading_key(reading) == key);
            let reading = reset.unwrap_or(saved);
            quota.sources.tracks.entry(key).or_insert(Track {
                start: reset.map_or(0, |reading| reading.at),
                ..Track::new(reading, reading.at)
            });
        }
    }
    let (mut picked, found) = settle(&mut quota.sources, sources);
    resets.extend(found);
    // 採用的來源換了一個時，它寫入的時間可能比上一個早一點：畫面上「什麼時候的數字」不倒退。
    let forward = |reading: &mut Reading, latest: &HashMap<(String, String), Reading>| {
        if let Some(latest) = latest.get(&(reading.agent.clone(), reading.kind.clone())) {
            reading.at = reading.at.max(latest.at);
        }
    };
    let mut changed = !resets.is_empty();
    for reading in &mut resets {
        forward(reading, &quota.latest);
        restart(quota, reading);
    }
    for reading in &mut picked {
        forward(reading, &quota.latest);
        changed |= record(quota, reading);
    }
    (picked, changed)
}

impl Track {
    fn new(reading: &Reading, since: u64) -> Self {
        Self {
            resets_at: reading.resets_at,
            window_minutes: reading.window_minutes,
            used: reading.used,
            start: 0,
            last: since,
            peak: since,
            left: None,
        }
    }

    /// 換了時間窗或額度被重置：從這一筆開始新的一段。
    fn next(&self, reading: &Reading, since: u64) -> Self {
        Self {
            start: since,
            left: self.resets_at,
            ..Self::new(reading, since)
        }
    }

    /// 是不是現在這個時間窗的；沒寫重設時間的（算不出時刻的「用完額度」、還沒開始用的時間窗）在時間窗
    /// 結束前都算。
    fn covers(&self, resets_at: Option<u64>, at: u64) -> bool {
        same_window(self.resets_at, resets_at)
            || (self.resets_at.is_none() || resets_at.is_none()) && !passed(self.resets_at, at)
    }
}

/// 重設時間已經過了。
fn passed(resets_at: Option<u64>, at: u64) -> bool {
    resets_at.is_some_and(|resets_at| resets_at.saturating_mul(1000) <= at)
}

/// 一個來源的內容變了。
struct Change<'a> {
    key: String,
    reading: &'a Reading,
    before: Option<Source>,
    /// 確定是 CLI 剛收到的數字（剛啟動時第一次看到的 statusLine 可能只是重畫）。
    fresh: bool,
}

/// 各來源這一次回報的數字（`sources`：來源、讀數）裡，每個時間窗要採信的那一筆，與被重置的時間窗。
///
/// 額度是整個帳號共用的，但每個會話只帶著自己上一次請求時的數字，畫面一重畫就再寫一次。所以只看內容真的
/// 變動了的來源，照變動的時間依序處理；光是重畫不影響數字：
/// - 同一個時間窗裡額度只會漲。明顯變少只可能是重置（手動重置不一定換重設時間），見 [`RESET_DROP`]、
///   [`RESET_GAP`]。
/// - 來源換到另一個時間窗：自然重置、連重設時間一起換的重置，或換了帳號（可能比較早）。已經過了重設時間的、
///   剛離開的那個時間窗晚到的回應不採用。一直待在另一個時間窗的來源（還登入著別的帳號）也不採用，
///   不然兩邊會輪流換；現在這個時間窗 [`LAG_MS`] 沒有新的回報之後才換過去。
/// - 換了一段之後，內容在那之前就沒變過的來源一律不採信，直到它有新的內容。
fn settle(known: &mut Sources, sources: &[(String, Reading)]) -> (Vec<Reading>, Vec<Reading>) {
    let ready = std::mem::replace(&mut known.ready, true);
    // 沒有上次記得的來源：分不出誰的內容比較新，每個時間窗只看最晚寫的那一份。
    let bare = !ready && known.seen.is_empty();
    let mut changes: Vec<Change> = Vec::new();
    for (name, reading) in sources {
        let key = reading_key(reading);
        let hit = name.starts_with(HIT_SOURCE);
        let windows = known.seen.entry(name.clone()).or_default();
        let before = windows.get(&key).cloned();
        let kept = before
            .as_ref()
            .filter(|before| same_window(before.resets_at, reading.resets_at));
        let repaint = kept.is_some_and(|before| {
            // 「用完額度」每一句都是 100%：看時間才知道是不是又用完一次。
            (before.used - reading.used).abs() < SAME_USED && (!hit || before.since == reading.at)
        });
        if repaint {
            continue;
        }
        // 剛重置時才收到的舊回應：還在同一個時間窗、比它自己上次的多，也遠多於現在的。
        let late = !hit
            && kept
                .zip(known.tracks.get(&key))
                .is_some_and(|(before, track)| {
                    before.since < track.start
                        && reading.at < track.start + LAG_MS
                        && reading.used >= before.used
                        && reading.used >= track.used + RESET_DROP
                });
        let since = match kept {
            Some(before) if late => before.since,
            _ => reading.at,
        };
        windows.insert(
            key.clone(),
            Source {
                resets_at: reading.resets_at,
                used: reading.used,
                since,
            },
        );
        if !late {
            let dated = hit || name.starts_with(LOG_SOURCE);
            changes.push(Change {
                key,
                reading,
                fresh: ready || dated || before.is_some(),
                before,
            });
        }
    }
    if bare {
        let rank = |change: &Change| {
            let reading = change.reading;
            (!passed(reading.resets_at, reading.at), reading.at)
        };
        let mut newest: BTreeMap<(String, bool), Change> = BTreeMap::new();
        for change in changes {
            let slot = (change.key.clone(), change.fresh);
            if newest
                .get(&slot)
                .is_none_or(|found| rank(&change) > rank(found))
            {
                newest.insert(slot, change);
            }
        }
        changes = newest.into_values().collect();
    }
    changes.sort_by_key(|change| change.reading.at);
    let mut resets = BTreeMap::new();
    for change in changes {
        let reading = change.reading;
        match known.tracks.get_mut(&change.key) {
            Some(track) => {
                if follow(track, &change) {
                    resets.insert(change.key, reading.clone());
                }
            }
            None => {
                let track = Track::new(reading, reading.at);
                known.tracks.insert(change.key, track);
            }
        }
    }
    // 來源暫時讀不到（換了最近的紀錄檔、會話剛結束）時照樣記得，回來時才認得是不是重畫；很久沒有的才忘掉。
    let latest = sources.iter().map(|(_, reading)| reading.at).max();
    known.seen.retain(|name, windows| {
        sources.iter().any(|(source, _)| source == name)
            || windows
                .values()
                .any(|source| latest.unwrap_or(0).saturating_sub(source.since) <= KEEP_LATEST_MS)
    });
    // 時間用採信的來源裡最晚寫的：重畫也表示這台機器還在看（速度與「约可花」照這個接起來）。
    let mut picked: BTreeMap<String, Reading> = BTreeMap::new();
    for (name, reading) in sources {
        let key = reading_key(reading);
        let (Some(track), Some(source)) = (
            known.tracks.get(&key),
            known.seen.get(name).and_then(|windows| windows.get(&key)),
        ) else {
            continue;
        };
        if source.since < track.start || !track.covers(reading.resets_at, reading.at) {
            continue;
        }
        let at = picked
            .get(&key)
            .map_or(reading.at, |found| found.at.max(reading.at));
        picked.insert(
            key,
            Reading {
                used: track.used,
                resets_at: track.resets_at,
                window_minutes: track.window_minutes,
                at,
                ..reading.clone()
            },
        );
    }
    (
        picked.into_values().collect(),
        resets.into_values().collect(),
    )
}

/// 照一個來源的新內容更新現在這一段；傳回是不是額度重置了（規則見 [`settle`]）。
fn follow(track: &mut Track, change: &Change) -> bool {
    let reading = change.reading;
    let at = reading.at;
    let newer = at > track.last;
    // 第一次看到的來源比已經採用的還早：不知道它的數字是哪一段的。
    if at < track.start || (change.before.is_none() && !newer) {
        return false;
    }
    if track.covers(reading.resets_at, at) {
        let drop = track.used - reading.used;
        let own = change.before.as_ref().is_some_and(|before| {
            // 還帶著上一段數字的來源變少，只是跟上了，不算又一次重置。
            before.since >= track.start
                && track.covers(before.resets_at, at)
                && before.used - reading.used >= RESET_DROP
        });
        let other =
            change.fresh && newer && (drop >= RESET_GAP || at.saturating_sub(track.peak) >= LAG_MS);
        if drop >= RESET_DROP && (own || other) {
            *track = track.next(reading, at);
            return true;
        }
        if drop <= 0.0 {
            track.used = reading.used;
            track.peak = track.peak.max(at);
        }
        track.resets_at = reading.resets_at.or(track.resets_at);
        track.window_minutes = reading.window_minutes.or(track.window_minutes);
        track.last = track.last.max(at);
        return false;
    }
    let over = passed(track.resets_at, at);
    let later = reading.resets_at > track.resets_at;
    if !newer || (passed(reading.resets_at, at) && !(over && later)) {
        return false;
    }
    let moved = match &change.before {
        Some(before) => !same_window(before.resets_at, reading.resets_at),
        None => change.fresh || later,
    };
    let back = track.left.is_some()
        && same_window(track.left, reading.resets_at)
        && at < track.start + LAG_MS;
    if over || at - track.last >= LAG_MS || (moved && !back) {
        *track = track.next(reading, at);
    }
    false
}

/// 剛升級、還沒有 `Sources` 的存檔時，上次存下的數字沒有任何一個會話的 statusLine 支持（同一個時間窗裡每一份都比它少）的時間窗：
/// 存下的是重置前的數字（重啟之後不知道各會話之前回報過什麼，`settle` 認不出來），照最新的一份重新開始。
/// 只是別的會話帶著舊數字時，回報過那個數字的會話的 statusLine 還在，不會被當成重置。
fn unsupported(
    latest: &HashMap<(String, String), Reading>,
    sources: &[(String, Reading)],
) -> Vec<Reading> {
    let mut out: Vec<Reading> = Vec::new();
    for ((agent, kind), saved) in latest {
        let same: Vec<&Reading> = sources
            .iter()
            .map(|(_, reading)| reading)
            .filter(|reading| {
                &reading.agent == agent
                    && &reading.kind == kind
                    && same_window(saved.resets_at, reading.resets_at)
            })
            .collect();
        if same.is_empty() || same.iter().any(|reading| reading.used >= saved.used) {
            continue;
        }
        if let Some(newest) = same.into_iter().max_by_key(|reading| reading.at) {
            out.push(newest.clone());
        }
    }
    out.sort_by(|a, b| a.kind.cmp(&b.kind));
    out
}

/// 「CLI/時間窗」：`Sources` 與 `observed` 的鍵。
fn reading_key(reading: &Reading) -> String {
    format!("{}/{}", reading.agent, reading.kind)
}

/// 額度被重置了：這個時間窗從這一筆重新開始（速度的樣本、「约可花」看著的那幾段、提醒過的級別都不留）。
fn restart(state: &mut State, reading: &Reading) {
    let key = (reading.agent.clone(), reading.kind.clone());
    state.samples.remove(&key);
    state
        .observed
        .remove(&format!("{}/{}", reading.agent, reading.kind));
    state
        .alerts
        .remove(&format!("{}:{}", reading.agent, reading.kind));
    state.latest.insert(key, reading.clone());
}

/// 記一筆：數字比上一筆新，而且變了或隔了一陣子才記。傳回這個時間窗最新的數字有沒有變。
/// 同一個時間窗裡額度只會漲：比記著的少的是別的會話帶著的舊數字（見 `observe`），照記著的算
/// （該採用哪個來源、有沒有重置由 `settle` 先認出來，重置的由 `restart` 重新開始）。
fn record(state: &mut State, reading: &Reading) -> bool {
    let key = (reading.agent.clone(), reading.kind.clone());
    let reading = &match state.latest.get(&key) {
        Some(latest)
            if same_window(latest.resets_at, reading.resets_at) && reading.used < latest.used =>
        {
            Reading {
                used: latest.used,
                ..reading.clone()
            }
        }
        _ => reading.clone(),
    };
    let samples = state.samples.entry(key.clone()).or_default();
    let sample = Sample {
        at: reading.at,
        used: reading.used,
        resets_at: reading.resets_at,
    };
    let fresh = match samples.back() {
        None => true,
        Some(last) => {
            sample.at > last.at
                && (sample.used != last.used
                    || sample.resets_at != last.resets_at
                    || sample.at - last.at >= RESAMPLE_MS)
        }
    };
    if fresh {
        samples.push_back(sample);
    }
    while samples
        .front()
        .is_some_and(|first| sample.at.saturating_sub(first.at) > KEEP_MS)
        || samples.len() > KEEP_SAMPLES
    {
        samples.pop_front();
    }
    let newer = state
        .latest
        .get(&key)
        .is_none_or(|latest| reading.at >= latest.at && latest != reading);
    if newer {
        state.latest.insert(key, reading.clone());
    }
    newer
}

/// 接上這一筆：跟上一筆隔不久、在同一個時間窗，就傳回這一段（漲了幾點、從何時到何時，花費在鎖外面
/// 算）。百分點沒變的那幾段也要算花費：CLI 回報的是整數，花掉的錢要累積到下一點才看得出來。隔太久、
/// 換了時間窗時不算這一段，從這一筆重新接。
///
/// 同一個時間窗裡額度只會漲（重設會換時間窗）。幾個會話同時在跑時，各自的 statusLine 帶著自己上一次
/// 請求時的數字，最新寫的那一份可能比較舊、比較少：不算倒退，也不從它重新接，只有超過看過的最高點才
/// 算漲。以前從它重新接，數字在 40、41 之間來回時同一點一再重算，「约可花」被算少（正式環境看著漲了
/// 50 點，時間窗才用了 48%）。
fn observe(observed: &mut HashMap<String, Observed>, reading: &Reading) -> Option<Segment> {
    // 模型群組的訂閱額度不是 API 費用比例，不能用整個會話的標價推算「约可花」。
    if reading.kind.starts_with("gemini-") || reading.kind.starts_with("3p-") {
        return None;
    }
    let key = format!("{}/{}", reading.agent, reading.kind);
    let restart = Observed {
        resets_at: reading.resets_at,
        last_at: reading.at,
        last_used: reading.used,
        points: 0.0,
        usd: 0.0,
    };
    let Some(entry) = observed.get_mut(&key) else {
        observed.insert(key, restart);
        return None;
    };
    if reading.at <= entry.last_at {
        return None;
    }
    if !same_window(entry.resets_at, reading.resets_at) {
        *entry = restart;
        return None;
    }
    let from = entry.last_at;
    let points = (reading.used - entry.last_used).max(0.0);
    entry.last_at = reading.at;
    entry.last_used = entry.last_used.max(reading.used);
    if reading.at - from > OBSERVE_GAP_MS {
        return None;
    }
    Some(Segment {
        key,
        agent: reading.agent.clone(),
        kind: reading.kind.clone(),
        from,
        to: reading.at,
        points,
    })
}

fn same_window(a: Option<u64>, b: Option<u64>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => a.abs_diff(b) <= SAME_WINDOW_S,
        (None, None) => true,
        _ => false,
    }
}

/// 時間窗的長度（毫秒）：CLI 有給就用，否則照種類推。
fn window_ms(kind: &str, minutes: Option<u64>) -> Option<u64> {
    let minutes = minutes.or(match kind {
        "five_hour" => Some(300),
        "seven_day" => Some(10_080),
        kind if kind.starts_with("seven_day_") => Some(10_080),
        _ => None,
    })?;
    Some(minutes * 60_000)
}

/// 照最近的速度（至少隔 10 分鐘的兩筆）或整個時間窗的平均，推算什麼時候用完。
fn pace(samples: &VecDeque<Sample>, latest: &Reading, at: u64) -> Window {
    let mut window = Window {
        agent: latest.agent.clone(),
        kind: latest.kind.clone(),
        used_percent: latest.used,
        resets_at: latest.resets_at,
        window_minutes: latest.window_minutes,
        per_hour: None,
        runs_out_at: None,
        lasts: false,
        basis: None,
        at: latest.at,
        starts_at: latest.resets_at.and_then(|resets| {
            resets.checked_sub(window_ms(&latest.kind, latest.window_minutes)? / 1000)
        }),
        spent_usd: None,
        spent_partial: false,
        budget_usd: None,
        budget_points: None,
    };
    let current: Vec<&Sample> = samples
        .iter()
        .filter(|sample| same_window(sample.resets_at, latest.resets_at))
        .filter(|sample| latest.at.saturating_sub(sample.at) <= RECENT_MS)
        .collect();
    let recent = match (current.first(), current.last()) {
        (Some(first), Some(last)) if last.at.saturating_sub(first.at) >= MIN_SPAN_MS => {
            Some((last.used - first.used).max(0.0) / (last.at - first.at) as f64)
        }
        _ => None,
    };
    let average = || {
        let resets = latest.resets_at? * 1000;
        let start = resets.checked_sub(window_ms(&latest.kind, latest.window_minutes)?)?;
        let elapsed = at
            .checked_sub(start)
            .filter(|elapsed| *elapsed >= 15 * 60_000)?;
        Some(latest.used / elapsed as f64)
    };
    let (rate, basis) = match recent {
        Some(rate) => (Some(rate), "recent"),
        None => (average(), "average"),
    };
    let Some(rate) = rate else {
        return window;
    };
    window.basis = Some(basis);
    window.per_hour = Some((rate * 3_600_000.0 * 10.0).round() / 10.0);
    if rate <= 0.0 {
        window.lasts = latest.used < 100.0;
        return window;
    }
    let left = (100.0 - latest.used).max(0.0);
    let runs_out = at + (left / rate) as u64;
    match latest.resets_at {
        Some(resets) if runs_out >= resets * 1000 => window.lasts = true,
        _ => window.runs_out_at = Some(runs_out / 1000),
    }
    window
}

fn label(agent: &str, kind: &str) -> String {
    format!(
        "{} {}",
        crate::agents::defs::name_of(agent, &[]),
        window_label(agent, kind)
    )
}

fn window_label(agent: &str, kind: &str) -> String {
    if let Some(label) = crate::harness::cli::of(agent).and_then(|cli| cli.limit_label(kind)) {
        return label.to_string();
    }
    let kind = match kind {
        "five_hour" => "5 小时".to_string(),
        "seven_day" | "secondary" => "每周".to_string(),
        "primary" => "短期".to_string(),
        "spend_limit" => "花费上限".to_string(),
        other => match other.strip_prefix("seven_day_") {
            Some(model) => {
                let mut chars = model.chars();
                let first = chars.next().map(|c| c.to_uppercase().to_string());
                format!("每周 {}{}", first.unwrap_or_default(), chars.as_str())
            }
            None => other.to_string(),
        },
    };
    kind
}

/// 「3 小时 20 分」「40 分钟」。
fn span(ms: u64) -> String {
    let minutes = (ms / 60_000).max(1);
    if minutes < 60 {
        return format!("{minutes} 分钟");
    }
    let hours = minutes / 60;
    if hours >= 24 {
        return format!("{} 天 {} 小时", hours / 24, hours % 24);
    }
    match minutes % 60 {
        0 => format!("{hours} 小时"),
        rest => format!("{hours} 小时 {rest} 分"),
    }
}

/// 看每個時間窗要不要提醒：用到 80%、95% 各一次；重置後（有提醒過的時間窗）說一聲。
fn decide(
    alerts: &mut HashMap<String, Alerted>,
    latest: &HashMap<(String, String), Reading>,
    at: u64,
) -> Vec<Alert> {
    let mut out = Vec::new();
    for ((agent, kind), reading) in latest {
        let key = format!("{agent}:{kind}");
        let tag = format!("quota:{key}");
        let entry = alerts.entry(key).or_default();
        // 時間到了就算重置（不必等 CLI 回報新的數字）。
        if entry.level > 0 && !entry.reset_sent && at >= entry.resets_at * 1000 + 30_000 {
            entry.reset_sent = true;
            out.push(Alert {
                tag: tag.clone(),
                title: format!("{}额度已重置", label(agent, kind)),
                body: format!(
                    "上一个时间窗用到了 {}%，现在可以接着用了",
                    entry.peak.round()
                ),
            });
        }
        let Some(resets_at) = reading.resets_at else {
            continue;
        };
        // 太舊或已經過了重設時間的數字不拿來提醒。
        if at.saturating_sub(reading.at) > STALE_MS || at >= resets_at * 1000 {
            continue;
        }
        if !same_window(Some(entry.resets_at), Some(resets_at)) {
            *entry = Alerted {
                resets_at,
                ..Alerted::default()
            };
        }
        entry.peak = entry.peak.max(reading.used);
        let Some(level) = LEVELS
            .into_iter()
            .find(|level| reading.used >= *level as f64)
        else {
            continue;
        };
        if entry.level >= level {
            continue;
        }
        entry.level = level;
        out.push(Alert {
            tag: tag.clone(),
            title: format!("{}额度已用 {}%", label(agent, kind), reading.used.round()),
            body: format!("{}后重置", span((resets_at * 1000).saturating_sub(at))),
        });
    }
    out
}

/// 各 CLI 各時間窗最新的額度：先由外掛讀取 statusLine，再加上各 CLI 紀錄裡寫的（照紀錄外掛：
/// Codex 的 rate_limits 看執行中會話與最近寫過的紀錄檔尾巴，Claude Code 看執行中會話紀錄裡「用完額度」那一句）。
fn readings(
    state: &AppState,
    hits: &mut HashMap<PathBuf, (Mark, Vec<Reading>)>,
    targets: &mut crate::follow::Targets,
    account_slots: &HashMap<String, AccountSlot>,
) -> Vec<(String, Reading)> {
    // 每個來源各自交回去：要照它自己的數字看有沒有變動、有沒有被重置（`settle`）。
    // 支援帳號切換的 CLI 只採計符合目前作用中帳號的 statusLine。
    let mut out = state
        .sessions
        .statusline_dir()
        .map(|directory| {
            watch_source_dir(targets, &directory, false);
            statusline_sources(&directory, &state.sessions.native.harnesses, account_slots)
        })
        .unwrap_or_default();
    // 執行中會話現在對上的紀錄。
    let mut records: Vec<(&'static str, PathBuf)> = Vec::new();
    for runtime in state.sessions.live_runtimes() {
        let (running, session) = {
            let info = runtime.info.lock().unwrap();
            (info.status == "running", info.id.clone())
        };
        if !running {
            continue;
        }
        if let Some((harness, path)) = state.sessions.record(&session) {
            records.push((harness.id(), path));
        }
    }
    for harness in state.sessions.native.harnesses.all() {
        let Some(root) = harness.quota_record_root() else {
            continue;
        };
        watch_source_dir(targets, &root, true);
        let agent = harness.id();
        let live: Vec<&PathBuf> = records
            .iter()
            .filter(|(id, _)| *id == agent)
            .map(|(_, path)| path)
            .collect();
        // 寫著額度的紀錄：執行中會話的，加上最近寫過的（不是從 Tap-Code 開的、已經結束的）。
        let mut files: Vec<PathBuf> = live.iter().map(|path| (*path).clone()).collect();
        files.extend(harness.recent());
        files.sort();
        files.dedup();
        for path in &files {
            targets.file(path.clone());
            let Some((at, limits)) = harness.limits(path) else {
                continue;
            };
            let source = source_name(LOG_SOURCE, path);
            out.extend(limits.into_iter().map(|limit| {
                (
                    source.clone(),
                    Reading {
                        agent: agent.into(),
                        kind: limit.kind,
                        used: limit.used_percent,
                        resets_at: limit.resets_at,
                        window_minutes: limit.window_minutes,
                        at,
                    },
                )
            }));
        }
        // 用完額度的那一句：執行中會話的紀錄（記著上次讀的，檔案沒變就不再讀）。
        for path in live {
            let source = source_name(HIT_SOURCE, path);
            out.extend(
                limit_hits(harness, path, hits)
                    .into_iter()
                    .map(|hit| (source.clone(), hit)),
            );
        }
    }
    hits.retain(|path, _| records.iter().any(|(_, record)| record == path));
    out
}

/// 紀錄檔這個來源的名稱：只取檔名，存檔裡不留使用者目錄的路徑。
fn source_name(prefix: &str, path: &Path) -> String {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    format!("{prefix}{name}")
}

fn watch_source_dir(targets: &mut crate::follow::Targets, path: &Path, recursive: bool) {
    if path.is_dir() {
        if recursive {
            targets.tree(path.to_owned());
        } else {
            targets.folder(path.to_owned());
        }
    } else if let Some(missing) = path
        .ancestors()
        .find(|p| p.parent().is_some_and(Path::is_dir))
    {
        // 只關心下一層來源目錄的建立，不因同目錄寫入自己的額度快取而喚醒。
        targets.file(missing.to_owned());
    }
}

/// statusLine 存下的每個會話各時間窗的數字（會話的 ID、讀數）：部分 CLI 會拿掉已經重設的時間窗，
/// 一份不一定每個時間窗都有。支援帳號切換的 CLI 僅採計與目前作用中帳號相符的讀數。
fn statusline_sources(
    directory: &Path,
    harnesses: &crate::harness::Harnesses,
    account_slots: &HashMap<String, AccountSlot>,
) -> Vec<(String, Reading)> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(directory).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("json") {
            continue;
        }
        let Some(source) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        // 很久沒更新的會話不用讀（各時間窗最新的數字另外存著）。
        let old = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|modified| modified.elapsed().ok())
            .is_some_and(|age| age.as_millis() as u64 > KEEP_LATEST_MS);
        if old {
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else {
            continue;
        };
        let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
            continue;
        };
        let Some(at) = value["at"].as_u64() else {
            continue;
        };
        let account_id = value["account_id"].as_str();
        let account_generation = value["account_generation"].as_u64();
        for harness in harnesses.all() {
            if let Some(slot) = account_slots.get(harness.id()) {
                if !reading_matches_slot(account_id, account_generation, slot) {
                    continue;
                }
            }
            for limit in harness.statusline_limits(&value) {
                out.push((
                    source.to_string(),
                    Reading {
                        agent: harness.id().into(),
                        kind: limit.kind,
                        used: limit.used_percent,
                        resets_at: limit.resets_at,
                        window_minutes: limit.window_minutes,
                        at,
                    },
                ));
            }
        }
    }
    out
}

/// 各時間窗最新的一份（不看有沒有被重置；測試用）。
#[cfg(test)]
fn claude_readings(directory: &Path) -> Vec<Reading> {
    settle(
        &mut Sources::default(),
        &statusline_sources(
            directory,
            &crate::harness::Harnesses::new(Path::new(""), Path::new("")),
            &HashMap::new(),
        ),
    )
    .0
}

/// 紀錄檔尾「用完額度」的那一句（見 `Harness::limit_hits`）：檔案沒變就沿用上次的。
fn limit_hits(
    harness: &dyn crate::harness::Harness,
    path: &Path,
    cache: &mut HashMap<PathBuf, (Mark, Vec<Reading>)>,
) -> Vec<Reading> {
    let Ok(meta) = std::fs::metadata(path) else {
        return Vec::new();
    };
    let mark = (meta.len(), meta.modified().ok());
    if let Some((seen, readings)) = cache.get(path) {
        if *seen == mark {
            return readings.clone();
        }
    }
    let readings: Vec<Reading> = harness
        .limit_hits(path, meta.len())
        .into_iter()
        .map(|hit| Reading {
            agent: harness.id().into(),
            kind: hit.kind,
            used: 100.0,
            resets_at: hit.resets_at,
            window_minutes: None,
            at: hit.at,
        })
        .collect();
    cache.insert(path.to_path_buf(), (mark, readings.clone()));
    readings
}

impl Quota {
    pub(crate) fn loaded(&self) -> bool {
        self.state.lock().unwrap().loaded
    }

    /// 只讀已整合的讀數（含 Harness::limit_hits 認出的錯誤），不做檔案掃描。
    pub(crate) fn exhausted(&self, at: u64) -> Vec<Exhaustion> {
        let mut windows: Vec<_> = self
            .state
            .lock()
            .unwrap()
            .latest
            .values()
            .filter(|reading| reading.used.is_finite() && reading.used >= 100.0)
            .filter(|reading| {
                reading
                    .resets_at
                    .is_none_or(|reset| reset.saturating_mul(1000) > at)
            })
            .map(|reading| Exhaustion {
                agent: reading.agent.clone(),
                kind: reading.kind.clone(),
                label: window_label(&reading.agent, &reading.kind),
                resets_at: reading.resets_at.map(|reset| reset.saturating_mul(1000)),
                observed_at: reading.at,
            })
            .collect();
        windows.sort_by(|a, b| (&a.agent, &a.kind).cmp(&(&b.agent, &b.kind)));
        windows
    }

    /// 已到原生重設時刻，或較新的讀數確認重新可用／換到下一個時間窗。
    pub(crate) fn has_reset(&self, exhausted: &Exhaustion, at: u64) -> bool {
        let state = self.state.lock().unwrap();
        if let Some(reading) = state
            .latest
            .get(&(exhausted.agent.clone(), exhausted.kind.clone()))
            .filter(|reading| reading.at >= exhausted.observed_at && reading.used.is_finite())
        {
            if reading.used < 100.0
                || (reading.resets_at.is_some()
                    && exhausted.resets_at.is_some()
                    && !same_window(
                        reading.resets_at,
                        exhausted.resets_at.map(|reset| reset / 1000),
                    ))
            {
                return true;
            }
            // 原生回報的時刻可能有少許調整；依同一時間窗最新的重設時間，不用第一筆提早通知。
            if let Some(reset) = reading.resets_at {
                return reset.saturating_mul(1000) <= at;
            }
        }
        exhausted.resets_at.is_some_and(|reset| reset <= at)
    }

    #[cfg(test)]
    pub(crate) fn set_reading_for_test(&self, reading: Reading) {
        let mut state = self.state.lock().unwrap();
        state.loaded = true;
        state
            .latest
            .insert((reading.agent.clone(), reading.kind.clone()), reading);
    }

    #[cfg(test)]
    pub(crate) fn notify_for_nearby_test(&self) {
        self.changed.send_replace(());
    }

    pub fn subscribe(&self) -> tokio::sync::watch::Receiver<()> {
        self.changed.subscribe()
    }

    /// 網頁的額度小框用：每個 CLI 每個時間窗的數字、速度與推算能花多少。
    pub fn report(&self) -> Vec<Window> {
        let state = self.state.lock().unwrap();
        let at = now();
        let mut windows: Vec<Window> = state
            .latest
            .iter()
            .map(|(key, reading)| {
                let empty = VecDeque::new();
                let samples = state.samples.get(key).unwrap_or(&empty);
                let observed = state.observed.get(&format!("{}/{}", key.0, key.1));
                pace(samples, reading, at).with_observed(observed)
            })
            .collect();
        windows.sort_by(|a, b| (&a.agent, &a.kind).cmp(&(&b.agent, &b.kind)));
        windows
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOUR: u64 = 3_600_000;

    #[test]
    fn team_exhaustion_uses_one_hundred_percent_and_native_reset_deadlines() {
        let quota = Quota::default();
        quota.set_reading_for_test(Reading {
            agent: "agy".into(),
            kind: "gemini-5h".into(),
            used: 99.9,
            resets_at: Some(5000),
            window_minutes: Some(300),
            at: 1000,
        });
        assert!(quota.exhausted(1000).is_empty());
        let previous = quota
            .state
            .lock()
            .unwrap()
            .latest
            .values()
            .next()
            .unwrap()
            .clone();
        quota.set_reading_for_test(Reading {
            used: 100.0,
            ..previous
        });
        let window = quota.exhausted(1000).pop().unwrap();
        assert_eq!(window.label, "Gemini 5 小时");
        assert_eq!(window.resets_at, Some(5_000_000));
        assert!(!quota.has_reset(&window, 4_999_999));
        assert!(quota.has_reset(&window, 5_000_000));
        assert!(quota.exhausted(5_000_000).is_empty());
        quota.set_reading_for_test(Reading {
            agent: "agy".into(),
            kind: "gemini-5h".into(),
            used: 100.0,
            resets_at: Some(5060),
            window_minutes: Some(300),
            at: 1001,
        });
        assert!(!quota.has_reset(&window, 5_000_000));
        assert!(!quota.exhausted(5_000_000).is_empty());
    }

    #[test]
    fn team_exhaustion_includes_limit_message_hits_with_unknown_reset_time() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("record.jsonl");
        let harness = crate::harness::claude::Claude::new(directory.path());
        std::fs::write(&path, format!("{}\n", serde_json::json!({"type":"assistant","isApiErrorMessage":true,"error":"rate_limit",
            "timestamp":"2026-12-02T10:47:00Z", "message":{"content":"You've hit your session limit"}}))).unwrap();
        let readings = limit_hits(&harness, &path, &mut HashMap::new());
        assert_eq!(readings.len(), 1);
        let quota = Quota::default();
        quota.set_reading_for_test(readings[0].clone());
        let window = quota.exhausted(readings[0].at).pop().unwrap();
        assert_eq!(window.kind, "five_hour");
        assert_eq!(window.resets_at, None);
        assert!(!quota.has_reset(&window, readings[0].at + HOUR));
        quota.set_reading_for_test(Reading {
            used: 0.0,
            at: readings[0].at + 1,
            ..readings[0].clone()
        });
        assert!(quota.has_reset(&window, readings[0].at + 1));
        assert!(quota.exhausted(readings[0].at + 1).is_empty());
    }

    fn reading(used: f64, at: u64, resets_at: u64) -> Reading {
        Reading {
            agent: "claude".into(),
            kind: "five_hour".into(),
            used,
            resets_at: Some(resets_at),
            window_minutes: None,
            at,
        }
    }

    #[test]
    fn statusline_quota_is_attributed_by_its_harness_including_legacy_native_data() {
        let directory = tempfile::tempdir().unwrap();
        let harnesses = crate::harness::Harnesses::new(Path::new(""), Path::new(""));
        std::fs::write(
            directory.path().join("claude.json"),
            serde_json::json!({"at":1000,"rate_limits":{"five_hour":{"used_percentage":42}}})
                .to_string(),
        )
        .unwrap();
        let raw: Value =
            serde_json::from_str(include_str!("harness/agy/testdata/1.5.17-quota.json")).unwrap();
        std::fs::write(directory.path().join("native-agy.json"), raw.to_string()).unwrap();
        let readings = statusline_sources(directory.path(), &harnesses, &HashMap::new());
        assert_eq!(readings.len(), 5);
        assert_eq!(
            readings.iter().filter(|(_, r)| r.agent == "claude").count(),
            1
        );
        assert_eq!(readings.iter().filter(|(_, r)| r.agent == "agy").count(), 4);
        let mut state = State::default();
        let (picked, _) = settle(&mut state.sources, &readings);
        for reading in &picked {
            record(&mut state, reading);
        }
        assert!(state
            .latest
            .contains_key(&("agy".into(), "gemini-weekly".into())));
        assert!(!state
            .latest
            .contains_key(&("claude".into(), "gemini-weekly".into())));
        assert_eq!(label("agy", "gemini-weekly"), "Antigravity Gemini 每周");
        assert_eq!(label("agy", "3p-5h"), "Antigravity Claude and GPT 5 小时");
        assert_eq!(label("agy", "3p-weekly"), "Antigravity Claude and GPT 每周");
        let latest = state
            .latest
            .get(&("agy".into(), "gemini-weekly".into()))
            .unwrap();
        let window = pace(&VecDeque::new(), latest, latest.at).with_spent(crate::usage::Spent {
            usd: 10.0,
            ..Default::default()
        });
        assert_eq!(window.spent_usd, None);
        assert_eq!(window.budget_usd, None);
    }

    #[test]
    fn recent_pace_projects_when_it_runs_out() {
        let mut state = State::default();
        let start = 1_000 * HOUR;
        let resets = (start + 4 * HOUR) / 1000;
        // 半小時內從 40% 用到 55%：每小時 30 點，剩 45 點要一個半小時，重置前就用完。
        for (minutes, used) in [(0, 40.0), (10, 45.0), (20, 50.0), (30, 55.0)] {
            record(&mut state, &reading(used, start + minutes * 60_000, resets));
        }
        let key = ("claude".to_string(), "five_hour".to_string());
        let window = pace(
            &state.samples[&key],
            &state.latest[&key],
            start + 30 * 60_000,
        );
        assert_eq!(window.basis, Some("recent"));
        assert_eq!(window.per_hour, Some(30.0));
        assert!(!window.lasts);
        assert_eq!(
            window.runs_out_at,
            Some((start + 30 * 60_000 + 90 * 60_000) / 1000)
        );
    }

    #[test]
    fn slow_use_lasts_until_the_reset() {
        let mut state = State::default();
        let start = 1_000 * HOUR;
        let resets = (start + HOUR) / 1000;
        record(&mut state, &reading(10.0, start, resets));
        record(&mut state, &reading(11.0, start + 20 * 60_000, resets));
        let key = ("claude".to_string(), "five_hour".to_string());
        let window = pace(
            &state.samples[&key],
            &state.latest[&key],
            start + 20 * 60_000,
        );
        assert!(window.lasts);
        assert_eq!(window.runs_out_at, None);
    }

    #[test]
    fn falls_back_to_the_window_average() {
        let mut state = State::default();
        let start = 1_000 * HOUR;
        // 5 小時的時間窗過了 2 小時、用了 40%：平均每小時 20 點，剩 60 點要 3 小時，比重置晚。
        let resets = (start + 3 * HOUR) / 1000;
        record(&mut state, &reading(40.0, start, resets));
        let key = ("claude".to_string(), "five_hour".to_string());
        let window = pace(&state.samples[&key], &state.latest[&key], start);
        assert_eq!(window.basis, Some("average"));
        assert_eq!(window.per_hour, Some(20.0));
        assert!(window.lasts);
    }

    #[test]
    fn alerts_once_per_level_and_once_on_reset() {
        let mut alerts = HashMap::new();
        let mut latest = HashMap::new();
        let key = ("claude".to_string(), "five_hour".to_string());
        let at = 1_000 * HOUR;
        let resets = (at + 2 * HOUR) / 1000;
        latest.insert(key.clone(), reading(70.0, at, resets));
        assert!(decide(&mut alerts, &latest, at).is_empty());
        latest.insert(key.clone(), reading(82.0, at + 60_000, resets));
        let first = decide(&mut alerts, &latest, at + 60_000);
        assert_eq!(first.len(), 1);
        assert_eq!(first[0].title, "Claude Code 5 小时额度已用 82%");
        assert_eq!(first[0].body, "1 小时 59 分后重置");
        assert_eq!(first[0].tag, "quota:claude:five_hour");
        assert!(decide(&mut alerts, &latest, at + 120_000).is_empty());
        latest.insert(key.clone(), reading(96.0, at + 180_000, resets));
        assert_eq!(
            decide(&mut alerts, &latest, at + 180_000)[0].title,
            "Claude Code 5 小时额度已用 96%"
        );
        // 重置時間過了：說一聲，只說一次。
        let after = resets * 1000 + 60_000;
        let reset = decide(&mut alerts, &latest, after);
        assert_eq!(reset.len(), 1);
        assert_eq!(reset[0].title, "Claude Code 5 小时额度已重置");
        assert_eq!(reset[0].body, "上一个时间窗用到了 96%，现在可以接着用了");
        assert!(decide(&mut alerts, &latest, after + 60_000).is_empty());
        // 新的時間窗重新算。
        let next = resets + 5 * 3600;
        latest.insert(key.clone(), reading(85.0, after + 120_000, next));
        assert_eq!(decide(&mut alerts, &latest, after + 120_000).len(), 1);
    }

    #[test]
    fn reads_claude_limits_from_the_statusline_shape() {
        let value: Value = serde_json::from_str(
            r#"{"five_hour":{"used_percentage":23.5,"resets_at":1738425600},"seven_day_opus":{"used_percentage":41.2,"resets_at":1738857600000}}"#,
        )
        .unwrap();
        let mut readings = crate::statusline::limits(&value);
        readings.sort_by(|a, b| a.kind.cmp(&b.kind));
        assert_eq!(readings[0].kind, "five_hour");
        assert_eq!(readings[0].resets_at, Some(1738425600));
        assert_eq!(readings[1].resets_at, Some(1738857600));
        assert_eq!(label("claude", "seven_day_opus"), "Claude Code 每周 Opus");
    }

    #[test]
    fn each_window_comes_from_the_newest_status_line_that_has_it() {
        let directory = tempfile::tempdir().unwrap();
        let write = |name: &str, value: serde_json::Value| {
            std::fs::write(directory.path().join(name), value.to_string()).unwrap();
        };
        // 舊的會話兩個時間窗都有；新的會話 5 小時的已經重設、被 Claude Code 拿掉了
        write(
            "old.json",
            serde_json::json!({"at": 1_000, "rate_limits": {
                "five_hour": {"used_percentage": 97, "resets_at": 1_800},
                "seven_day": {"used_percentage": 40, "resets_at": 9_000}}}),
        );
        write(
            "new.json",
            serde_json::json!({"at": 2_000, "rate_limits": {
                "seven_day": {"used_percentage": 42, "resets_at": 9_000}}}),
        );
        write("api.json", serde_json::json!({"at": 3_000}));
        let readings = claude_readings(directory.path());
        assert_eq!(readings.len(), 2);
        assert_eq!(
            (readings[0].kind.as_str(), readings[0].used, readings[0].at),
            ("five_hour", 97.0, 1_000)
        );
        assert_eq!(
            (readings[1].kind.as_str(), readings[1].used, readings[1].at),
            ("seven_day", 42.0, 2_000)
        );
    }

    #[test]
    fn a_used_up_limit_in_the_transcript_counts_as_full() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.jsonl");
        let lines = [
            serde_json::json!({"type": "user", "timestamp": "2026-08-12T04:10:00.000Z", "message": {"content": "hit your limit please"}}),
            serde_json::json!({"type": "assistant", "error": "rate_limit", "isApiErrorMessage": true,
                "timestamp": "2026-08-12T04:15:42.658Z",
                "message": {"model": "<synthetic>", "content": [{"type": "text", "text": "You've hit your Fable limit · resets 10:40pm (Nowhere/Else)"}]}}),
        ];
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(&path, text).unwrap();
        let mut cache = HashMap::new();
        let claude = crate::harness::claude::Claude::new(Path::new("/nonexistent"));
        let found = limit_hits(&claude, &path, &mut cache);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].kind, "seven_day_fable");
        assert_eq!(found[0].used, 100.0);
        assert_eq!(found[0].at, 1_786_508_142_658);
        // 別的時區算不出重設的時刻
        assert_eq!(found[0].resets_at, None);
        // 檔案沒變：用上次的結果
        assert_eq!(limit_hits(&claude, &path, &mut cache), found);
    }

    #[test]
    fn segments_link_close_readings_and_skip_the_gaps() {
        let mut observed = HashMap::new();
        let start = 1_000 * HOUR;
        let resets = (start + 4 * HOUR) / 1000;
        let at = |minutes: u64| start + minutes * 60_000;
        let link = |observed: &mut HashMap<String, Observed>, minutes: u64, used: f64| {
            observe(observed, &reading(used, at(minutes), resets))
                .map(|segment| (segment.from, segment.to, segment.points))
        };
        // 第一筆只是起點。
        assert_eq!(link(&mut observed, 0, 40.0), None);
        // 百分點沒變的那段也算（花掉的錢要累積到下一點才看得出來）。
        assert_eq!(link(&mut observed, 2, 40.0), Some((at(0), at(2), 0.0)));
        assert_eq!(link(&mut observed, 4, 41.0), Some((at(2), at(4), 1.0)));
        // 同一筆不再算一次。
        assert_eq!(link(&mut observed, 4, 41.0), None);
        // 隔了 26 分鐘：這台機器沒在看，那段可能是在別處用的，不算；從這一筆重新接。
        assert_eq!(link(&mut observed, 30, 45.0), None);
        assert_eq!(link(&mut observed, 32, 46.0), Some((at(30), at(32), 1.0)));
        // 比看過的少：別的會話帶著的舊數字，這段照樣算花費、不算漲，也不從它重新接；回到 46 不再算一次，
        // 超過 46 才算漲。
        assert_eq!(link(&mut observed, 34, 45.0), Some((at(32), at(34), 0.0)));
        assert_eq!(link(&mut observed, 35, 46.0), Some((at(34), at(35), 0.0)));
        assert_eq!(link(&mut observed, 36, 45.0), Some((at(35), at(36), 0.0)));
        assert_eq!(link(&mut observed, 37, 47.0), Some((at(36), at(37), 1.0)));
        // 新的時間窗重新算。
        observed.get_mut("claude/five_hour").unwrap().points = 7.0;
        let next = observe(&mut observed, &reading(3.0, at(38), resets + 5 * 3600));
        assert_eq!(next, None);
        assert_eq!(observed["claude/five_hour"].points, 0.0);
        assert_eq!(
            observed["claude/five_hour"].resets_at,
            Some(resets + 5 * 3600)
        );
    }

    #[test]
    fn the_budget_only_counts_what_this_machine_saw() {
        let start = 1_000 * HOUR;
        let resets = (start + 3 * HOUR) / 1000;
        // 換到這台機器時時間窗已經用了 40%（以前的紀錄不在這台），之後這台看著它漲到 50%、花了
        // $5：每點 $0.5，整個時間窗約 $50。以前拿時間窗開始以來的花費除以 50% 會算成 $10。
        let latest = reading(50.0, start, resets);
        let window = |observed: Observed| {
            pace(&VecDeque::new(), &latest, start)
                .with_spent(crate::usage::Spent {
                    usd: 5.0,
                    ..Default::default()
                })
                .with_observed(Some(&observed))
        };
        let seen = |points: f64, usd: f64| Observed {
            resets_at: Some(resets),
            last_at: start,
            last_used: 50.0,
            points,
            usd,
        };
        let enough = window(seen(10.0, 5.0));
        assert_eq!(enough.spent_usd, Some(5.0));
        assert_eq!(enough.budget_usd, Some(50.0));
        assert_eq!(enough.budget_points, Some(10.0));
        // 看到的還不到 5 點：還在估算，不給數字。
        let few = window(seen(4.0, 2.0));
        assert_eq!(few.budget_usd, None);
        assert_eq!(few.budget_points, Some(4.0));
        // 別的時間窗看到的不算。
        let other = window(Observed {
            resets_at: Some(resets + 5 * 3600),
            ..seen(10.0, 5.0)
        });
        assert_eq!((other.budget_usd, other.budget_points), (None, None));
        // 只有時間窗開始以來的花費、沒看著它漲：不推算。
        let none = pace(&VecDeque::new(), &latest, start)
            .with_spent(crate::usage::Spent {
                usd: 5.0,
                ..Default::default()
            })
            .with_observed(None);
        assert_eq!(none.budget_usd, None);
    }

    #[test]
    fn the_budget_is_at_least_what_this_machine_spent_over_the_share_used() {
        // 正式環境：時間窗用了 48%，這台機器花了 $800；看著的那幾段算成 50 點 $666（每點 $13.3，整個
        // 時間窗 $1333）。這台花的 $800 一定在那 48% 裡，整個時間窗至少 $1667。
        let start = 1_000 * HOUR;
        let resets = (start + 3 * HOUR) / 1000;
        let latest = reading(48.0, start, resets);
        let seen = Observed {
            resets_at: Some(resets),
            last_at: start,
            last_used: 48.0,
            points: 50.0,
            usd: 666.47,
        };
        let spent = |usd: f64| crate::usage::Spent {
            usd,
            ..Default::default()
        };
        // 先算看著的、再加花費（後端是這個順序），或反過來，都一樣。
        let window = pace(&VecDeque::new(), &latest, start)
            .with_observed(Some(&seen))
            .with_spent(spent(800.0));
        assert_eq!(window.budget_usd, Some(1667.0));
        let window = pace(&VecDeque::new(), &latest, start)
            .with_spent(spent(800.0))
            .with_observed(Some(&seen));
        assert_eq!(window.budget_usd, Some(1667.0));
        // 看著的推得比下限多：照看著的。
        let window = pace(&VecDeque::new(), &latest, start)
            .with_observed(Some(&seen))
            .with_spent(spent(400.0));
        assert_eq!(window.budget_usd, Some(1333.0));
        // 才用了 3%：比例誤差太大，不拿來比。
        let early = pace(&VecDeque::new(), &reading(3.0, start, resets), start)
            .with_observed(Some(&seen))
            .with_spent(spent(800.0));
        assert_eq!(early.budget_usd, Some(1333.0));
        // 看著的還不夠（還在估算）：不因為有花費就給數字。
        let few = pace(&VecDeque::new(), &latest, start)
            .with_observed(Some(&Observed {
                points: 4.0,
                ..seen.clone()
            }))
            .with_spent(spent(800.0));
        assert_eq!(few.budget_usd, None);
    }

    #[test]
    fn a_stale_reading_from_another_session_does_not_pull_the_usage_back() {
        // 兩個會話同時在跑：最新寫的那一份帶著較舊的 40%，記著的照樣是 41%；新的時間窗照新的數字。
        let mut state = State::default();
        let start = 1_000 * HOUR;
        let resets = (start + 4 * HOUR) / 1000;
        assert!(record(&mut state, &reading(41.0, start, resets)));
        record(&mut state, &reading(40.0, start + 60_000, resets));
        let key = ("claude".to_string(), "five_hour".to_string());
        assert_eq!(state.latest[&key].used, 41.0);
        assert_eq!(state.latest[&key].at, start + 60_000);
        assert!(state.samples[&key].iter().all(|sample| sample.used == 41.0));
        record(&mut state, &reading(42.0, start + 120_000, resets));
        assert_eq!(state.latest[&key].used, 42.0);
        record(
            &mut state,
            &reading(3.0, start + 180_000, resets + 5 * 3600),
        );
        assert_eq!(state.latest[&key].used, 3.0);
    }

    #[test]
    fn only_a_newer_different_reading_counts_as_a_change() {
        let mut state = State::default();
        let first = reading(10.0, HOUR, 5 * HOUR / 1000);
        assert!(record(&mut state, &first));
        assert!(!record(&mut state, &first));
        assert!(!record(
            &mut state,
            &Reading {
                at: HOUR / 2,
                ..first.clone()
            }
        ));
        assert!(record(
            &mut state,
            &Reading {
                used: 11.0,
                at: 2 * HOUR,
                ..first
            }
        ));
    }
    #[test]
    fn a_manual_reset_drops_the_number_within_the_same_window() {
        // 每週額度用完（100%）之後手動重置，重設時間照舊，CLI 回報 9%，頁面卻一直寫 100%。
        let mut state = State::default();
        let resets = 2_000_000;
        let weekly = |used: f64, at: u64| Reading {
            kind: "seven_day".into(),
            ..reading(used, at, resets)
        };
        let mut tick = |state: &mut State, sources: &[(String, Reading)]| {
            let (picked, restarts) = settle(&mut state.sources, sources);
            for reading in &restarts {
                restart(state, reading);
            }
            for reading in &picked {
                record(state, reading);
            }
        };
        let key = ("claude".to_string(), "seven_day".to_string());
        // 兩個會話：甲用到 100%，乙停在 97%（它上一次請求時的數字）。
        tick(
            &mut state,
            &[
                ("a".into(), weekly(100.0, 1_000)),
                ("b".into(), weekly(97.0, 900)),
            ],
        );
        assert_eq!(state.latest[&key].used, 100.0);
        // 乙晚一點又寫了一次、數字還是舊的：不算倒退。
        tick(
            &mut state,
            &[
                ("a".into(), weekly(100.0, 1_000)),
                ("b".into(), weekly(97.0, 1_100)),
            ],
        );
        assert_eq!(state.latest[&key].used, 100.0);
        // 重置之後甲回報 9%（同一個會話的數字變小）：照 9% 記，速度的樣本重新開始。
        tick(
            &mut state,
            &[
                ("a".into(), weekly(9.0, 2_000)),
                ("b".into(), weekly(97.0, 1_100)),
            ],
        );
        assert_eq!(state.latest[&key].used, 9.0);
        assert_eq!(state.samples[&key].len(), 1);
        // 乙還帶著重置前的 97%，再寫一次也不採信；甲接著漲照常記。
        tick(
            &mut state,
            &[
                ("a".into(), weekly(10.0, 3_000)),
                ("b".into(), weekly(97.0, 3_500)),
            ],
        );
        assert_eq!(state.latest[&key].used, 10.0);
        // 甲漲到 12%；之後乙發了新的請求、數字變了：恢復採信（它比較新、比較少時照舊不算倒退，也不算又一次重置）。
        tick(
            &mut state,
            &[
                ("a".into(), weekly(12.0, 4_000)),
                ("b".into(), weekly(97.0, 3_500)),
            ],
        );
        tick(
            &mut state,
            &[
                ("a".into(), weekly(12.0, 4_000)),
                ("b".into(), weekly(11.0, 4_500)),
            ],
        );
        assert_eq!(state.latest[&key].used, 12.0);
        tick(
            &mut state,
            &[
                ("a".into(), weekly(12.0, 4_000)),
                ("b".into(), weekly(14.0, 5_000)),
            ],
        );
        assert_eq!(state.latest[&key].used, 14.0);
    }

    #[test]
    fn a_reset_clears_what_was_alerted_and_observed() {
        let mut state = State::default();
        let at = 1_000 * HOUR;
        let resets = (at + 4 * HOUR) / 1000;
        record(&mut state, &reading(96.0, at, resets));
        decide(&mut state.alerts, &state.latest, at);
        observe(&mut state.observed, &reading(96.0, at, resets));
        assert_eq!(state.alerts["claude:five_hour"].level, 95);
        restart(&mut state, &reading(3.0, at + 60_000, resets));
        assert!(state.alerts.is_empty() && state.observed.is_empty());
        // 重置之後再用到 80% 照常提醒。
        record(&mut state, &reading(81.0, at + 120_000, resets));
        let alerts = decide(&mut state.alerts, &state.latest, at + 120_000);
        assert_eq!(alerts.len(), 1);
    }
    #[test]
    fn a_saved_number_no_session_backs_is_from_before_a_reset() {
        let resets = 2_000_000;
        let key = ("claude".to_string(), "five_hour".to_string());
        let saved = HashMap::from([(key, reading(100.0, 1_000, resets))]);
        // 每個會話都比存下的少：存下的是重置前的，照最新的一份。
        let found = unsupported(
            &saved,
            &[
                ("a".into(), reading(9.0, 3_000, resets)),
                ("b".into(), reading(7.0, 2_000, resets)),
            ],
        );
        assert_eq!(found, vec![reading(9.0, 3_000, resets)]);
        // 有會話回報過那個數字（別的會話只是帶著舊數字）、換了時間窗、沒有 statusLine：都不算重置。
        let backed = [
            ("a".into(), reading(100.0, 900, resets)),
            ("b".into(), reading(97.0, 3_000, resets)),
        ];
        assert!(unsupported(&saved, &backed).is_empty());
        let next = [("a".into(), reading(2.0, 3_000, resets + 18_000))];
        assert!(unsupported(&saved, &next).is_empty());
        assert!(unsupported(&saved, &[]).is_empty());
    }

    #[test]
    fn statusline_sources_only_accepts_current_account_readings() {
        let dir = tempfile::tempdir().unwrap();
        let write = |name: &str, used: f64, account_id: Option<&str>, gen: Option<u64>| {
            let mut doc = serde_json::json!({
                "product": "antigravity",
                "at": 5_000_000_u64,
                "quota": {
                    "gemini-5h": {
                        "remaining_fraction": (100.0 - used) / 100.0,
                        "reset_in_seconds": 3600
                    }
                }
            });
            if let Some(id) = account_id {
                doc["account_id"] = serde_json::json!(id);
            }
            if let Some(g) = gen {
                doc["account_generation"] = serde_json::json!(g);
            }
            std::fs::write(dir.path().join(format!("{name}.json")), doc.to_string()).unwrap();
        };
        write("old-acct", 88.0, Some("acct-old"), Some(1));
        write("untagged", 77.0, None, None);
        write("cur-acct", 12.0, Some("acct-cur"), Some(2));
        write("wrong-gen", 55.0, Some("acct-cur"), Some(1));

        let harnesses = crate::harness::Harnesses::new(Path::new(""), Path::new(""));
        let slots = HashMap::from([(
            "agy".to_string(),
            AccountSlot {
                active_account_id: Some("acct-cur".into()),
                generation: 2,
                unmarked_generation: 0,
            },
        )]);
        let found = statusline_sources(dir.path(), &harnesses, &slots);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].0, "cur-acct");
        assert_eq!(found[0].1.agent, "agy");
        assert_eq!(found[0].1.used, 12.0);
    }

    #[test]
    fn quota_preserves_readings_when_no_account_captured_without_switch_or_upgrade_session() {
        let dir = tempfile::tempdir().unwrap();
        let write = |name: &str, used: f64, account_id: Option<&str>, gen: Option<u64>| {
            let mut doc = serde_json::json!({
                "product": "antigravity",
                "at": 5_000_000_u64,
                "quota": {
                    "gemini-5h": {
                        "remaining_fraction": (100.0 - used) / 100.0,
                        "reset_in_seconds": 3600
                    }
                }
            });
            if let Some(id) = account_id {
                doc["account_id"] = serde_json::json!(id);
            }
            if let Some(g) = gen {
                doc["account_generation"] = serde_json::json!(g);
            }
            std::fs::write(dir.path().join(format!("{name}.json")), doc.to_string()).unwrap();
        };
        // 1) 沒有設定任何帳號：不帶 account_id（新版）與帶 "default"（相容）與升級前舊會話（雙無）都應採計。
        write("no-id-gen0", 15.0, None, Some(0));
        write("legacy-default-str", 20.0, Some("default"), Some(0));
        write("pre-upgrade-session", 25.0, None, None);
        write("foreign-account", 99.0, Some("acct-other"), Some(0));

        let harnesses = crate::harness::Harnesses::new(Path::new(""), Path::new(""));
        let empty_slot = AccountSlot {
            active_account_id: None,
            generation: 0,
            unmarked_generation: 0,
        };
        let found_no_acct = statusline_sources(
            dir.path(),
            &harnesses,
            &HashMap::from([("agy".to_string(), empty_slot.clone())]),
        );
        let mut names: Vec<&str> = found_no_acct.iter().map(|(s, _)| s.as_str()).collect();
        names.sort();
        assert_eq!(
            names,
            vec!["legacy-default-str", "no-id-gen0", "pre-upgrade-session"]
        );

        // 2) 收錄預設帳號但不切換（active_account_id: None -> Some(acct-def), generation 仍為 0）：
        //    不視為實質切換、不清空既有額度，且既有未標記與預設會話的額度繼續採計，他號仍拒收。
        let captured_slot = AccountSlot {
            active_account_id: Some("acct-def".into()),
            generation: 0,
            unmarked_generation: 0,
        };
        assert!(!slot_switched(Some(&empty_slot), &captured_slot));
        assert!(!slot_switched(None, &captured_slot));
        let found_captured = statusline_sources(
            dir.path(),
            &harnesses,
            &HashMap::from([("agy".to_string(), captured_slot.clone())]),
        );
        let mut names: Vec<&str> = found_captured.iter().map(|(s, _)| s.as_str()).collect();
        names.sort();
        assert_eq!(
            names,
            vec!["legacy-default-str", "no-id-gen0", "pre-upgrade-session"]
        );

        // 3) 真正切換帳號後（generation: 1）：視為實質切換，升級前舊會話與世代 0 讀數全部濾除。
        let switched_slot = AccountSlot {
            active_account_id: Some("acct-work".into()),
            generation: 1,
            unmarked_generation: 0,
        };
        assert!(slot_switched(Some(&captured_slot), &switched_slot));
        assert!(slot_switched(None, &switched_slot));
        let found_switched = statusline_sources(
            dir.path(),
            &harnesses,
            &HashMap::from([("agy".to_string(), switched_slot)]),
        );
        assert!(found_switched.is_empty());
    }

    #[test]
    fn quota_preserves_pre_upgrade_unmarked_sessions_when_legacy_generation_exceeds_zero() {
        let dir = tempfile::tempdir().unwrap();
        let write = |name: &str, used: f64, account_id: Option<&str>, gen: Option<u64>| {
            let mut doc = serde_json::json!({
                "product": "antigravity",
                "at": 5_000_000_u64,
                "quota": {
                    "gemini-5h": {
                        "remaining_fraction": (100.0 - used) / 100.0,
                        "reset_in_seconds": 3600
                    }
                }
            });
            if let Some(id) = account_id {
                doc["account_id"] = serde_json::json!(id);
            }
            if let Some(g) = gen {
                doc["account_generation"] = serde_json::json!(g);
            }
            std::fs::write(dir.path().join(format!("{name}.json")), doc.to_string()).unwrap();
        };

        // 升級前開的舊會話（無 account_id 與 account_generation）、遷移後同世代新會話、以及舊世代他號會話。
        write("pre-upgrade-unmarked", 34.0, None, None);
        write(
            "post-upgrade-same-gen",
            40.0,
            Some("acct-migrated"),
            Some(3),
        );
        write("stale-prev-gen", 80.0, Some("acct-other"), Some(2));
        write("foreign-same-gen", 90.0, Some("acct-other"), Some(3));

        let harnesses = crate::harness::Harnesses::new(Path::new(""), Path::new(""));
        let migrated_slot = AccountSlot {
            active_account_id: Some("acct-migrated".into()),
            generation: 3,
            unmarked_generation: 3,
        };
        // 遷移後首次啟動（尚無 quota-accounts.json，previous 為 None）不應誤判為切換帳號而清空快取。
        assert!(!slot_switched(None, &migrated_slot));
        let found = statusline_sources(
            dir.path(),
            &harnesses,
            &HashMap::from([("agy".to_string(), migrated_slot.clone())]),
        );
        let mut names: Vec<&str> = found.iter().map(|(s, _)| s.as_str()).collect();
        names.sort();
        assert_eq!(names, vec!["post-upgrade-same-gen", "pre-upgrade-unmarked"]);

        // 升級後再次切換帳號（generation: 4，unmarked_generation 維持 3）：視為實質切換並濾除升級前無標記會話。
        let switched_slot = AccountSlot {
            active_account_id: Some("acct-second".into()),
            generation: 4,
            unmarked_generation: 3,
        };
        assert!(slot_switched(Some(&migrated_slot), &switched_slot));
        assert!(slot_switched(None, &switched_slot));
        let found_after_switch = statusline_sources(
            dir.path(),
            &harnesses,
            &HashMap::from([("agy".to_string(), switched_slot)]),
        );
        assert!(found_after_switch.is_empty());
    }

    #[test]
    fn clear_agent_state_removes_only_switched_agent() {
        let mut state = State::default();
        let at = 1_000 * HOUR;
        let resets = (at + 4 * HOUR) / 1000;
        record(&mut state, &reading(50.0, at, resets));
        record(
            &mut state,
            &Reading {
                agent: "agy".into(),
                kind: "gemini-5h".into(),
                used: 90.0,
                resets_at: Some(resets),
                window_minutes: Some(300),
                at,
            },
        );
        decide(&mut state.alerts, &state.latest, at);
        assert!(clear_agent_state(&mut state, "agy"));
        assert!(!state.latest.keys().any(|(agent, _)| agent == "agy"));
        assert!(!state.alerts.keys().any(|key| key.starts_with("agy:")));
        assert!(state.latest.keys().any(|(agent, _)| agent == "claude"));
    }

    // ---- 額度數字不來回跳：照「內容真的變動」裁決 ----

    const MIN: u64 = 60_000;
    const START: u64 = 1_000 * HOUR;
    /// 五小時時間窗的重設時間（Unix 秒）。
    const WINDOW: u64 = (START + 4 * HOUR) / 1000;

    /// 一台執行內核：每一次來源寫入事件餵一輪，重新啟動時只留下存檔的東西。
    #[derive(Default)]
    struct Kernel {
        state: State,
    }

    impl Kernel {
        fn reboot(self) -> Self {
            let sources = serde_json::to_vec(&self.state.sources).unwrap();
            Self {
                state: State {
                    latest: self.state.latest,
                    alerts: self.state.alerts,
                    sources: serde_json::from_slice(&sources).unwrap(),
                    ..State::default()
                },
            }
        }

        /// 傳回這一輪之後顯示的百分比與推送的提醒則數。
        fn tick(&mut self, sources: &[(&str, Reading)]) -> (f64, usize) {
            let sources: Vec<(String, Reading)> = sources
                .iter()
                .map(|(name, reading)| (name.to_string(), reading.clone()))
                .collect();
            adopt(&mut self.state, &sources);
            let at = sources.iter().map(|(_, reading)| reading.at).max().unwrap();
            let alerts = decide(&mut self.state.alerts, &self.state.latest, at).len();
            (self.latest().used, alerts)
        }

        fn latest(&self) -> &Reading {
            self.state.latest.values().next().unwrap()
        }
    }

    /// 開始後第幾分鐘回報的數字。
    fn after(used: f64, minutes: u64, resets_at: u64) -> Reading {
        reading(used, START + minutes * MIN, resets_at)
    }

    #[test]
    fn repaints_of_two_sessions_never_swing_the_number() {
        let mut kernel = Kernel::default();
        kernel.tick(&[
            ("a", after(100.0, 0, WINDOW)),
            ("b", after(96.0, 0, WINDOW)),
        ]);
        // 手動重置：甲回報 3%。之後兩個會話輪流重畫，乙一直帶著重置前的 96%。
        assert_eq!(
            kernel
                .tick(&[("a", after(3.0, 1, WINDOW)), ("b", after(96.0, 0, WINDOW))])
                .0,
            3.0
        );
        for minute in 2..20 {
            let (a, b) = if minute % 2 == 0 {
                (1, minute)
            } else {
                (minute, minute - 1)
            };
            let shown = kernel.tick(&[("a", after(3.0, a, WINDOW)), ("b", after(96.0, b, WINDOW))]);
            assert_eq!(shown.0, 3.0, "第 {minute} 分鐘");
        }
        // 時間照樣往前：閒著的會話重畫也算這台機器還在看。
        assert_eq!(kernel.latest().at, START + 19 * MIN);
    }

    #[test]
    fn a_reset_that_also_moves_the_window_keeps_old_sessions_out() {
        let mut kernel = Kernel::default();
        let next = WINDOW + 3600;
        kernel.tick(&[
            ("a", after(100.0, 0, WINDOW)),
            ("b", after(97.0, 0, WINDOW)),
        ]);
        assert_eq!(
            kernel
                .tick(&[("a", after(2.0, 1, next)), ("b", after(97.0, 0, WINDOW))])
                .0,
            2.0
        );
        // 乙重畫；接著它在途的舊回應晚到（舊時間窗、數字還變大）：都不採用。
        assert_eq!(
            kernel
                .tick(&[("a", after(2.0, 1, next)), ("b", after(97.0, 2, WINDOW))])
                .0,
            2.0
        );
        assert_eq!(
            kernel
                .tick(&[("a", after(2.0, 1, next)), ("b", after(98.0, 3, WINDOW))])
                .0,
            2.0
        );
        // 甲自己的平行請求也有一個舊回應晚到。
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(100.0, 4, WINDOW)),
                    ("b", after(98.0, 3, WINDOW))
                ])
                .0,
            2.0
        );
        // 乙發了新的請求：跟上新的時間窗。
        assert_eq!(
            kernel
                .tick(&[("a", after(2.0, 5, next)), ("b", after(4.0, 6, next))])
                .0,
            4.0
        );
        assert_eq!(kernel.latest().resets_at, Some(next));
    }

    #[test]
    fn a_natural_rollover_ignores_repaints_and_late_answers_of_the_old_window() {
        let mut kernel = Kernel::default();
        let next = WINDOW + 5 * 3600;
        kernel.tick(&[
            ("a", after(80.0, 230, WINDOW)),
            ("b", after(79.0, 230, WINDOW)),
        ]);
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(1.0, 245, next)),
                    ("b", after(79.0, 230, WINDOW))
                ])
                .0,
            1.0
        );
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(1.0, 245, next)),
                    ("b", after(79.0, 250, WINDOW))
                ])
                .0,
            1.0
        );
        // 過了重設時間才收到的舊回應：內容變了也不採用，隔多久都一樣。
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(1.0, 245, next)),
                    ("b", after(81.0, 270, WINDOW))
                ])
                .0,
            1.0
        );
    }

    #[test]
    fn restarting_does_not_bring_back_the_number_from_before_a_reset() {
        for next in [WINDOW, WINDOW + 3600] {
            let mut kernel = Kernel::default();
            kernel.tick(&[
                ("a", after(100.0, 0, WINDOW)),
                ("b", after(97.0, 0, WINDOW)),
            ]);
            kernel.tick(&[("a", after(5.0, 1, next)), ("b", after(97.0, 0, WINDOW))]);
            let mut kernel = kernel.reboot();
            assert_eq!(
                kernel
                    .tick(&[("a", after(5.0, 1, next)), ("b", after(97.0, 30, WINDOW))])
                    .0,
                5.0
            );
            // 停著的期間甲又用了一點：照新的。
            let mut kernel = kernel.reboot();
            assert_eq!(
                kernel
                    .tick(&[("a", after(8.0, 40, next)), ("b", after(97.0, 41, WINDOW))])
                    .0,
                8.0
            );
        }
    }

    #[test]
    fn upgrading_without_the_saved_sources_only_trusts_what_still_fits() {
        let saved = |used: f64| Kernel {
            state: State {
                latest: HashMap::from([(
                    ("claude".to_string(), "five_hour".to_string()),
                    after(used, 10, WINDOW),
                )]),
                ..State::default()
            },
        };
        // 存下的是重置前的，沒有會話支持它。
        let shown =
            saved(100.0).tick(&[("a", after(9.0, 12, WINDOW)), ("b", after(7.0, 11, WINDOW))]);
        assert_eq!(shown.0, 9.0);
        // 存下的是重置後的：更早的「用完額度」那一句與已經過期的時間窗不會頂回去。
        let shown = saved(9.0).tick(&[
            ("a", after(9.0, 12, WINDOW)),
            ("b", after(97.0, 13, WINDOW - 5 * 3600)),
            ("hit:a", after(100.0, 5, WINDOW)),
        ]);
        assert_eq!(shown.0, 9.0);
    }

    #[test]
    fn saving_and_loading_fractions_is_not_a_change() {
        let used = 13.513755999999999;
        let mut kernel = Kernel::default();
        kernel.tick(&[("a", after(used, 0, WINDOW))]);
        let mut kernel = kernel.reboot();
        let before = kernel.state.sources.clone();
        kernel.tick(&[("a", after(used, 9, WINDOW))]);
        // 只是重畫：記得的內容不變，也就不寫檔。
        assert_eq!(kernel.state.sources.seen, before.seen);
        assert_eq!(kernel.state.sources.tracks, before.tracks);
        assert_eq!(kernel.latest().at, START + 9 * MIN);
    }

    #[test]
    fn a_session_on_another_account_does_not_take_turns() {
        let mut kernel = Kernel::default();
        let other = WINDOW + 1800;
        kernel.tick(&[("a", after(20.0, 0, WINDOW)), ("b", after(20.0, 0, WINDOW))]);
        kernel.tick(&[("a", after(50.0, 1, other)), ("b", after(20.0, 0, WINDOW))]);
        // 甲換了帳號；乙還用著原來的，兩邊都一直有新的內容。
        for minute in 2..30 {
            let a = after(50.0 + (minute / 2) as f64, minute, other);
            let b = after(20.0 + (minute / 2) as f64, minute, WINDOW);
            assert!(
                kernel.tick(&[("a", a), ("b", b)]).0 >= 50.0,
                "第 {minute} 分鐘"
            );
        }
        // 甲不再用了：過一陣子改照乙的。
        let a = after(64.0, 29, other);
        assert_eq!(
            kernel.tick(&[("a", a), ("b", after(40.0, 45, WINDOW))]).0,
            40.0
        );
    }

    #[test]
    fn switching_accounts_adopts_an_earlier_window() {
        let mut kernel = Kernel::default();
        let earlier = WINDOW - 3600;
        kernel.tick(&[("a", after(60.0, 0, WINDOW)), ("b", after(60.0, 0, WINDOW))]);
        // 換了帳號：重設時間比較早，但還沒到。
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(20.0, 30, earlier)),
                    ("b", after(60.0, 0, WINDOW))
                ])
                .0,
            20.0
        );
        assert_eq!(kernel.latest().resets_at, Some(earlier));
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(20.0, 30, earlier)),
                    ("b", after(60.0, 31, WINDOW))
                ])
                .0,
            20.0
        );
    }

    #[test]
    fn codex_records_follow_a_reset_within_the_same_window() {
        let codex = |used: f64, minutes: u64| Reading {
            agent: "codex".into(),
            ..after(used, minutes, WINDOW)
        };
        let mut kernel = Kernel::default();
        kernel.tick(&[("log:a", codex(100.0, 0)), ("log:b", codex(90.0, 0))]);
        assert_eq!(
            kernel
                .tick(&[("log:a", codex(4.0, 5)), ("log:b", codex(90.0, 0))])
                .0,
            4.0
        );
        assert_eq!(
            kernel
                .tick(&[("log:a", codex(4.0, 5)), ("log:b", codex(6.0, 6))])
                .0,
            6.0
        );
    }

    #[test]
    fn answers_out_of_order_are_not_a_reset_and_do_not_alert_twice() {
        let mut kernel = Kernel::default();
        assert_eq!(kernel.tick(&[("a", after(80.0, 0, WINDOW))]), (80.0, 1));
        for (minute, used) in [(1, 79.0), (2, 80.0), (3, 78.0), (4, 80.0)] {
            assert_eq!(
                kernel.tick(&[("a", after(used, minute, WINDOW))]),
                (80.0, 0),
                "第 {minute} 分鐘"
            );
        }
        assert_eq!(kernel.tick(&[("a", after(95.0, 5, WINDOW))]), (95.0, 1));
        assert_eq!(kernel.tick(&[("a", after(94.0, 6, WINDOW))]), (95.0, 0));
        assert_eq!(kernel.tick(&[("a", after(95.0, 7, WINDOW))]), (95.0, 0));
    }

    #[test]
    fn a_session_opened_after_the_reset_reveals_it() {
        let mut kernel = Kernel::default();
        kernel.tick(&[("a", after(90.0, 0, WINDOW))]);
        assert_eq!(
            kernel
                .tick(&[
                    ("a", after(90.0, 1, WINDOW)),
                    ("new", after(1.0, 2, WINDOW))
                ])
                .0,
            1.0
        );
        // 只落後幾點的不算；記著的數字很久沒有新的回報之後才算。
        let mut kernel = Kernel::default();
        kernel.tick(&[("a", after(12.0, 0, WINDOW))]);
        let idle = ("a", after(12.0, 1, WINDOW));
        assert_eq!(
            kernel
                .tick(&[idle.clone(), ("new", after(7.0, 2, WINDOW))])
                .0,
            12.0
        );
        assert_eq!(kernel.tick(&[idle, ("new", after(8.0, 15, WINDOW))]).0, 8.0);
    }

    #[test]
    fn the_used_up_message_from_before_a_reset_does_not_count() {
        let mut kernel = Kernel::default();
        let hit = |minutes: u64| ("hit:a", after(100.0, minutes, WINDOW));
        kernel.tick(&[("a", after(99.0, 0, WINDOW))]);
        assert_eq!(
            kernel.tick(&[("a", after(99.0, 0, WINDOW)), hit(1)]).0,
            100.0
        );
        assert_eq!(kernel.tick(&[("a", after(2.0, 5, WINDOW)), hit(1)]).0, 2.0);
        assert_eq!(kernel.tick(&[("a", after(2.0, 6, WINDOW)), hit(1)]).0, 2.0);
        // 重置之後又用完：新的那一句照樣算。
        assert_eq!(
            kernel.tick(&[("a", after(2.0, 6, WINDOW)), hit(90)]).0,
            100.0
        );
    }
}
