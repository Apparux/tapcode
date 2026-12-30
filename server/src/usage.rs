//! 用量統計：彙整各 CLI 自己寫下的紀錄裡的 token 用量，並依 API 標價逐則估算費用（見 `pricing`）。
//! 哪些是紀錄檔、哪一行有多少用量，照各 CLI 的紀錄外掛（`harness/claude/usage.rs`、
//! `harness/codex/usage.rs`，見 [`Harness::files`]、[`Harness::usage_line`]）；這裡只管快取與彙整。
//! 可以看全部（`report`），也可以只看一個 Tap-Code 會話綁定過的對話（`session_report`）。只讀取、
//! 不修改任何原生檔案。
//!
//! 逐字稿可能有數百 MB，因此一律串流逐行讀取、從不整檔載入：先只看行首決定要不要這一行
//! （[`Harness::usage_wanted`]），使用者行與工具輸出（佔了大部分位元組）直接跳過，不複製也不解析；
//! 需要的行才解析成 JSON。每個檔案依路徑快取已解析到的位置與逐則用量紀錄，之後只解析新追加的位元組。
//! 第一次完整掃描可能要幾秒；這裡全是同步程式，請在 `spawn_blocking` 中呼叫。

use crate::{
    harness::{Harness, Harnesses},
    native::modified_ms,
    transcript::{keep_head, LINE_LIMIT},
};
use serde::{
    de::{self, value::MapAccessDeserializer, IgnoredAny, MapAccess, SeqAccess, Visitor},
    Deserialize, Deserializer, Serialize,
};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    fmt,
    fs::{self, File},
    hash::{DefaultHasher, Hash, Hasher},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    marker::PhantomData,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex, MutexGuard,
    },
    thread,
};

/// 一次最多統計的天數。
pub const MAX_DAYS: u32 = 366;
/// 合計固定涵蓋今天、近 7 天與近 30 天，因此至少要解析近 30 天的紀錄。
const TOTAL_DAYS: u32 = 30;
const SESSION_LIMIT: usize = 20;
const PROJECT_LIMIT: usize = 50;
pub(crate) const TITLE_TEXT: usize = 200;
const DAY_MS: u64 = 86_400_000;
/// 判斷一行要不要時只看行首這麼多位元組。
pub(crate) const PEEK: usize = 512;
/// 讀取緩衝區大小。
const BUFFER: usize = 256 * 1024;
/// 檔首指紋涵蓋的長度：檔案被改寫（而不只是追加）時要從頭重新解析。
const HEAD: u64 = 1024;
/// 平行解析檔案的執行緒上限。
const THREADS: usize = 4;

/// 依哪個時區切出「一天」。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Zone {
    /// 伺服器本機時區（含夏令時間），由系統的 `localtime_r` 決定。
    Local,
    /// 固定的 UTC 偏移秒數（東正西負），供測試使用。
    Fixed(i32),
}

/// token 數。`input` 不含快取：Claude 的 `input_tokens` 本來就不含；Codex 的 `input_tokens`
/// 含快取讀取與寫入，這裡已扣掉。`output` 含推理（思考）token。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Tokens {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
}

impl Tokens {
    pub fn total(&self) -> u64 {
        self.input
            .saturating_add(self.output)
            .saturating_add(self.cache_read)
            .saturating_add(self.cache_write)
    }

    pub(crate) fn add(&mut self, other: &Tokens) {
        self.input = self.input.saturating_add(other.input);
        self.output = self.output.saturating_add(other.output);
        self.cache_read = self.cache_read.saturating_add(other.cache_read);
        self.cache_write = self.cache_write.saturating_add(other.cache_write);
    }

    pub(crate) fn is_zero(&self) -> bool {
        self.total() == 0
    }
}

/// token 數加上依 API 標價估算的費用（美元，見 `pricing`）；範圍內完全查不到價格時省略。
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Amount {
    #[serde(flatten)]
    pub tokens: Tokens,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
}

impl Amount {
    fn add_cost(&mut self, usd: f64) {
        *self.cost_usd.get_or_insert(0.0) += usd;
    }

    fn add_record(&mut self, record: &Record) {
        self.tokens.add(&record.tokens);
        if let Some(usd) = record.cost {
            self.add_cost(usd);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Day {
    /// 伺服器本機日期 `YYYY-MM-DD`。
    pub date: String,
    pub agent: &'static str,
    #[serde(flatten)]
    pub amount: Amount,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelUsage {
    pub agent: &'static str,
    /// 模型 ID；紀錄裡沒有寫時是空字串。
    pub model: String,
    #[serde(flatten)]
    pub tokens: Tokens,
    /// 回覆次數：Claude 是 API 回應（同一訊息 ID 只算一次），Codex 是 token_count 事件。
    pub messages: u64,
    /// 依 API 標價估算的費用；查不到這個模型的價格時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
    /// 費用依類別拆開（輸入、輸出、快取讀、快取寫）；查不到價格時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub costs: Option<CostSplit>,
}

/// 一個模型的費用依 token 類別拆開（美元）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CostSplit {
    pub input: f64,
    pub output: f64,
    pub cache_read: f64,
    pub cache_write: f64,
}

impl CostSplit {
    /// 加上另一份（各類別相加後取到 1e-6 美元）。
    pub(crate) fn add(&mut self, other: &CostSplit) {
        self.input = usd(self.input + other.input);
        self.output = usd(self.output + other.output);
        self.cache_read = usd(self.cache_read + other.cache_read);
        self.cache_write = usd(self.cache_write + other.cache_write);
    }
}

/// 照標價算出各類別的比例，再按比例分掉這個模型實際的總費用：快速模式、長上下文加價這類
/// 整則回覆的倍數都已經算在總費用裡；快取寫入不分 5 分鐘與 1 小時，比例以 5 分鐘的價格估。
pub(crate) fn cost_split(model: &str, tokens: &Tokens, total: Option<f64>) -> Option<CostSplit> {
    let total = total?;
    let price = crate::pricing::price(model)?;
    let raw = [
        tokens.input as f64 * price.input,
        tokens.output as f64 * price.output,
        tokens.cache_read as f64 * price.cache_read,
        tokens.cache_write as f64 * price.cache_write_5m,
    ];
    let sum: f64 = raw.iter().sum();
    if sum <= 0.0 {
        return None;
    }
    let share = |value: f64| usd(value / sum * total);
    Some(CostSplit {
        input: share(raw[0]),
        output: share(raw[1]),
        cache_read: share(raw[2]),
        cache_write: share(raw[3]),
    })
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectUsage {
    pub agent: &'static str,
    /// 會話的工作目錄；紀錄裡沒有時是空字串。
    pub cwd: String,
    #[serde(flatten)]
    pub amount: Amount,
    pub sessions: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionUsage {
    pub agent: &'static str,
    /// Claude Code 的對話 ID，或 Codex 的對話（thread）ID；子代理併入所屬對話。
    pub session_id: String,
    pub cwd: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(flatten)]
    pub amount: Amount,
    /// 最後一筆紀錄的時間（Unix 毫秒）。
    pub updated_at: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct Totals {
    pub today: Amount,
    pub week: Amount,
    pub month: Amount,
}

/// 用量報告；`days`、`byModel`、`byProject` 與 `sessions` 只計 `from`～`to` 範圍內的紀錄，
/// `totals` 固定是今天、近 7 天與近 30 天（都含今天）。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub generated_at: u64,
    pub from: String,
    pub to: String,
    pub days: Vec<Day>,
    pub by_model: Vec<ModelUsage>,
    pub by_project: Vec<ProjectUsage>,
    pub sessions: Vec<SessionUsage>,
    pub totals: Totals,
    /// 範圍內有查不到價格的模型（價格表沒有收錄），費用合計因此偏低。
    pub cost_partial: bool,
}

/// 單一 Tap-Code 會話的用量：它綁定過的每段 CLI 對話（含子代理）的全部紀錄，不限日期。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionReport {
    pub generated_at: u64,
    pub total: Amount,
    pub by_model: Vec<ModelUsage>,
    /// 有用量的對話，依綁定的先後；使用者在 CLI 裡 `/clear` 之後的新對話是另一段。
    pub conversations: Vec<SessionUsage>,
    /// 有紀錄查不到價格（價格表沒有收錄的模型），費用合計因此偏低。
    pub cost_partial: bool,
}

/// 逐檔快取：已解析到的位置與逐則用量紀錄（不含時區，切日與分桶一律於彙總時依 `Record.at` 計算）。由 [`Shared`] 跨請求共用。
#[derive(Default)]
pub struct Cache {
    files: HashMap<PathBuf, Source>,
    /// CLI 另外記的對話名稱（外掛的 `names`）：(CLI, 對話 ID) → 名稱。
    names: HashMap<(&'static str, String), String>,
}

/// 跨請求共用的用量快取。掃目錄、讀檔解析都不鎖著已解析的結果（以前整段鎖住，同時來的用量請求
/// 全部排隊等同一把鎖）：
/// - 先掃目錄（不鎖），再短暫鎖住、取出這次要解析的檔案（有新寫入的、還沒解析過的），解析時不鎖
///   （檔案彼此獨立，平行解析），最後短暫鎖住放回去；彙總時才再鎖。
/// - 同一時間只有一個請求在掃目錄、解析（不會兩個請求重複解析同一個檔案）。等著的請求如果發現
///   一次在自己到了之後才開始的更新已經做完（涵蓋的天數與指定的對話都夠），就直接用那次的
///   結果：同時來的幾個請求最多做兩次更新，不是一個一個各做一次。
#[derive(Default)]
pub struct Shared {
    data: Mutex<Cache>,
    /// 正在掃目錄、解析的那一個請求拿著。
    refresh: Mutex<()>,
    /// 開始過幾次更新。
    started: AtomicU64,
    /// 最近做完的那次更新。
    last: Mutex<Option<Done>>,
    /// 累計實際讀檔解析的檔案人次（測試與觀測用，換時區不重設）。
    parsed_files: AtomicU64,
    /// 累計實際從磁碟掃描解析的位元組數（測試與觀測用，換時區不重設）。
    parsed_bytes: AtomicU64,
}

/// 做完的一次更新：第幾次開始的、涵蓋幾天內有變動的檔案。
#[derive(Clone, Copy)]
struct Done {
    sequence: u64,
    days: u32,
}

impl Shared {
    /// 清除解析快取：捨棄某種 CLI 紀錄已解析的部分（用量、標題、對話名稱），下次依紀錄重新讀取。
    /// 傳回丟掉了幾份紀錄。
    pub fn forget(&self, agent: &str) -> usize {
        let mut cache = data(self);
        let before = cache.files.len();
        cache.files.retain(|_, source| source.agent != agent);
        cache.names.retain(|(cli, _), _| *cli != agent);
        before - cache.files.len()
    }

    /// 模型價格換了：每一則用量帶著照舊價算的費用，全部捨棄，下次依紀錄重新讀取。
    pub fn clear(&self) {
        let mut cache = data(self);
        cache.files.clear();
        cache.names.clear();
        *self
            .last
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
    }

    /// 累計實際讀檔解析的檔案次數。
    pub fn parsed_files(&self) -> u64 {
        self.parsed_files.load(Ordering::Relaxed)
    }

    /// 累計實際從紀錄檔掃描解析的位元組數。
    pub fn parsed_bytes(&self) -> u64 {
        self.parsed_bytes.load(Ordering::Relaxed)
    }
}

/// 鎖住；上次解析途中出錯（panic）時快取狀態不可信，整個重來。
fn data(shared: &Shared) -> MutexGuard<'_, Cache> {
    match shared.data.lock() {
        Ok(guard) => guard,
        Err(poisoned) => {
            let mut guard = poisoned.into_inner();
            *guard = Cache::default();
            shared.data.clear_poison();
            guard
        }
    }
}

/// 掃描目錄時找到的紀錄檔。
pub struct Found {
    pub(crate) path: PathBuf,
    pub(crate) agent: &'static str,
    /// 對話 ID（Claude Code 的子代理檔案取所屬對話；Codex 先取檔名中的 ID，解析後以 session_meta 為準）。
    pub(crate) session: String,
    pub(crate) sidechain: bool,
    pub(crate) len: u64,
    pub(crate) modified: u64,
}

impl Found {
    /// 是檔案才算（照它的大小與修改時間）。
    pub(crate) fn of(
        path: PathBuf,
        agent: &'static str,
        session: String,
        sidechain: bool,
    ) -> Option<Self> {
        let metadata = fs::metadata(&path)
            .ok()
            .filter(|metadata| metadata.is_file())?;
        Some(Self {
            len: metadata.len(),
            modified: modified_ms(&metadata).unwrap_or(0),
            path,
            agent,
            session,
            sidechain,
        })
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct Record {
    /// 去重用的鍵；0 表示無法辨識、一律計入。
    pub(crate) key: u64,
    /// 紀錄的時間（Unix 毫秒）：彙總切日與方案時間窗花費用。
    pub(crate) at: u64,
    /// `Source::models` 中的位置。
    pub(crate) model: u32,
    pub(crate) tokens: Tokens,
    /// 依 API 標價估算的費用；查不到價格時為 `None`。
    pub(crate) cost: Option<f64>,
}

/// 單一紀錄檔的解析狀態。
pub struct Source {
    pub(crate) agent: &'static str,
    pub(crate) session: String,
    pub(crate) sidechain: bool,
    pub(crate) len: u64,
    pub(crate) modified: u64,
    /// 最後一個完整行之後的位置，下次從這裡繼續。
    pub(crate) offset: u64,
    /// 檔首指紋（長度、雜湊）。
    pub(crate) head: Option<(u64, u64)>,
    pub(crate) cwd: Option<String>,
    pub(crate) title: Option<String>,
    /// 父對話（Codex 的子代理與自動審查會另開一個檔案）：彙整時併入最上層的對話。
    pub(crate) parent: Option<String>,
    /// 外掛用：已讀過檔首的資訊（Codex 的第一個 session_meta）。
    pub(crate) meta: bool,
    pub(crate) models: Vec<String>,
    pub(crate) records: Vec<Record>,
    /// 去重鍵 → `records` 中的位置。
    pub(crate) index: HashMap<u64, usize>,
    /// 外掛用：上一個事件的累計用量（Codex 拿來略過重送的事件）。
    pub(crate) previous: Option<[u64; 5]>,
    /// 外掛用：目前的模型（Codex 最近一個 turn_context）。
    pub(crate) model: Option<u32>,
    /// 最後一筆紀錄的時間（Unix 毫秒）。
    pub(crate) last_at: u64,
}

/// 指定對話的標題：Claude Code 寫在紀錄裡的 ai-title／summary（取最新的），Codex 的對話名稱。
/// 與用量統計共用快取。
pub fn conversation_titles(
    harnesses: &Harnesses,
    wanted: &[(&'static str, String)],
    now_ms: u64,
    cache: &Shared,
) -> HashMap<(&'static str, String), String> {
    let wanted_set = wanted.iter().cloned().collect::<HashSet<_>>();
    let guard = refreshed(
        harnesses,
        TOTAL_DAYS,
        now_ms,
        cache,
        None,
        |found| wanted_set.contains(&(found.agent, found.session.clone())),
        |cache| includes(cache, wanted),
    );
    let mut titles = HashMap::new();
    for (agent, id) in wanted {
        let from_index = guard.names.get(&(*agent, id.clone())).cloned();
        let from_file = guard
            .files
            .values()
            .filter(|source| source.agent == *agent && source.session == *id && !source.sidechain)
            .max_by_key(|source| source.last_at)
            .and_then(|source| source.title.clone());
        if let Some(title) = from_index
            .or(from_file)
            .filter(|title| !title.trim().is_empty())
        {
            titles.insert((*agent, id.clone()), title.trim().to_string());
        }
    }
    titles
}

/// 統計最近 `days` 天（含今天，以伺服器本機時區切日）的用量。
/// 各 CLI 的紀錄在哪、怎麼讀，照它們的外掛（`harnesses`）。
pub fn report(harnesses: &Harnesses, days: u32, now_ms: u64, cache: &Shared) -> Report {
    report_in(Zone::Local, harnesses, days, now_ms, cache)
}

/// 同 [`report`]，但指定切日的時區。
pub fn report_in(
    zone: Zone,
    harnesses: &Harnesses,
    days: u32,
    now_ms: u64,
    cache: &Shared,
) -> Report {
    let days = days.clamp(1, MAX_DAYS);
    let cache = refreshed(harnesses, days, now_ms, cache, None, |_| false, |_| true);
    aggregate(&cache, zone, days, now_ms, local_offset)
}

/// 統計一個 Tap-Code 會話的用量：`wanted` 是它綁定過的 CLI 對話，算進這些對話的全部紀錄
/// （不限日期），Claude 的子代理與 Codex 的子執行緒併入所屬對話。與 [`report_in`] 共用快取
/// （快取與時區無關，換時區不會重讀）：一樣先更新近 30 天有變動的檔案，
/// 再加上這些對話自己的檔案，不論多舊。
pub fn session_report(
    _zone: Zone,
    harnesses: &Harnesses,
    wanted: &[(&'static str, String)],
    now_ms: u64,
    cache: &Shared,
) -> SessionReport {
    if wanted.is_empty() {
        return SessionReport {
            generated_at: now_ms,
            total: Amount::default(),
            by_model: Vec::new(),
            conversations: Vec::new(),
            cost_partial: false,
        };
    }
    // 一個會話只綁定一種 CLI：只更新那一種的紀錄（見 `refreshed` 的 `only`）。
    let agent = wanted[0].0;
    let only = wanted
        .iter()
        .all(|(other, _)| *other == agent)
        .then_some(agent);
    let cache = refreshed(
        harnesses,
        TOTAL_DAYS,
        now_ms,
        cache,
        only,
        |found| {
            wanted
                .iter()
                .any(|(agent, id)| *agent == found.agent && *id == found.session)
        },
        |cache| includes(cache, wanted),
    );
    aggregate_session(&cache, wanted, now_ms)
}

/// 團隊面板與用量時間序列的分桶粒度。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum BucketKind {
    Hour,
    Day,
    Week,
}

impl BucketKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Hour => "hour",
            Self::Day => "day",
            Self::Week => "week",
        }
    }
}

fn zone_offset_sec(zone: Zone, at_sec: i64) -> i64 {
    match zone {
        Zone::Fixed(offset) => i64::from(offset),
        Zone::Local => local_offset(at_sec),
    }
}

/// 計算 `at_ms` 依指定時區與分桶粒度所屬桶的起點（Unix 毫秒）。
/// - `Hour`：對齊當地整點；
/// - `Day`：對齊當地零點；
/// - `Week`：對齊當地週一零點（1970-01-01 為週四）。
pub fn bucket_start(zone: Zone, at_ms: u64, bucket: BucketKind) -> u64 {
    let sec = (at_ms / 1000) as i64;
    let offset = zone_offset_sec(zone, sec);
    let local = sec + offset;
    let start_local = match bucket {
        BucketKind::Hour => local.div_euclid(3_600) * 3_600,
        BucketKind::Day => local.div_euclid(86_400) * 86_400,
        BucketKind::Week => {
            let day = local.div_euclid(86_400);
            let since_monday = (day - 3).rem_euclid(7);
            (day - since_monday) * 86_400
        }
    };
    let approx_utc = start_local - offset;
    // 本機時區跨夏令時間時，再依該桶起點附近的偏移微調，確保對齊當地零點／整點。
    let refined_offset = zone_offset_sec(zone, approx_utc);
    let utc = start_local - refined_offset;
    utc.max(0) as u64 * 1000
}

/// 依 `[from, to)` 與分桶粒度列出全部桶起點（升序，每個起點均 `< to`）。
pub fn bucket_bounds(zone: Zone, from: u64, to: u64, bucket: BucketKind) -> Vec<u64> {
    if from >= to {
        return Vec::new();
    }
    let step_ms: u64 = match bucket {
        BucketKind::Hour => 3_600_000,
        BucketKind::Day => DAY_MS,
        BucketKind::Week => 7 * DAY_MS,
    };
    let mut out = Vec::new();
    let mut cur = bucket_start(zone, from, bucket);
    // 防止極端參數造成無窮迴圈，單一查詢最多產生 400 桶（180 天每日最多 181 桶）。
    while cur < to && out.len() < 400 {
        out.push(cur);
        // 往後推進避開跨夏令時間可能少 1 小時的情況，再重新對齊至下一桶起點；小時桶只加 10 分鐘以免跳過多小時。
        let buffer_ms = match bucket {
            BucketKind::Hour => 600_000,
            BucketKind::Day | BucketKind::Week => 7_200_000,
        };
        let probe = cur.saturating_add(step_ms).saturating_add(buffer_ms);
        let next = bucket_start(zone, probe, bucket);
        cur = if next > cur {
            next
        } else {
            cur.saturating_add(step_ms)
        };
    }
    out
}

/// 團隊用量單一時間桶的各 CLI 統計。
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamUsageBucket {
    pub at: u64,
    pub input: u64,
    pub output: u64,
    pub cost_usd: f64,
}

/// 團隊用量依 CLI 彙總的結果。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamAgentUsage {
    pub agent: String,
    pub input: u64,
    pub output: u64,
    pub cache: u64,
    pub cost_usd: f64,
    pub cost_partial: bool,
    pub series: Vec<TeamUsageBucket>,
}

/// `usage::team_report` 回傳的各 CLI 用量彙總。
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamUsageReport {
    pub by_agent: Vec<TeamAgentUsage>,
}

/// 統計一個團隊在 `[from, to)` 時間窗內各 CLI 的 token 與估算花費（依 `bucket` 分桶）：
/// - `wanted` 包含現任成員、統籌以及換過的歷史會話曾綁定過的所有 CLI 對話；
/// - 沿用共用的逐檔快取（`cache`），與時區無關，切換時區不會重掃或重讀檔案；
/// - 子代理與子執行緒經 `Roots` 併入所屬對話，同一則訊息以 `record.key` 去重只算一次。
#[allow(clippy::too_many_arguments)]
pub fn team_report(
    zone: Zone,
    harnesses: &Harnesses,
    wanted: &[(&'static str, String)],
    from: u64,
    to: u64,
    bucket: BucketKind,
    now_ms: u64,
    cache: &Shared,
) -> TeamUsageReport {
    if wanted.is_empty() || from >= to {
        return TeamUsageReport::default();
    }
    let span_days = (now_ms.saturating_sub(from) / DAY_MS + 2) as u32;
    let days = span_days.clamp(TOTAL_DAYS, MAX_DAYS);
    let wanted_set: HashSet<(&'static str, &str)> = wanted
        .iter()
        .map(|(agent, id)| (*agent, id.as_str()))
        .collect();
    let guard = refreshed(
        harnesses,
        days,
        now_ms,
        cache,
        None,
        |found| wanted_set.contains(&(found.agent, found.session.as_str())),
        |cache| includes(cache, wanted),
    );
    aggregate_team(&guard, zone, wanted, from, to, bucket)
}

fn aggregate_team(
    cache: &Cache,
    zone: Zone,
    wanted: &[(&'static str, String)],
    from: u64,
    to: u64,
    bucket: BucketKind,
) -> TeamUsageReport {
    let sources = sorted(cache);
    let roots = Roots::new(&sources);
    let wanted_set: HashSet<(&'static str, &str)> = wanted
        .iter()
        .map(|(agent, id)| (*agent, id.as_str()))
        .collect();

    let bounds = bucket_bounds(zone, from, to, bucket);
    let bound_index: HashMap<u64, usize> = bounds
        .iter()
        .enumerate()
        .map(|(idx, &at)| (at, idx))
        .collect();

    struct AgentAcc {
        input: u64,
        output: u64,
        cache: u64,
        cost_usd: f64,
        cost_partial: bool,
        buckets: Vec<TeamUsageBucket>,
    }

    let mut seen = HashSet::new();
    let mut by_agent: HashMap<&'static str, AgentAcc> = HashMap::new();

    for source in sources {
        let root = roots.of(source);
        if !wanted_set.contains(&(source.agent, root)) {
            continue;
        }
        for record in &source.records {
            if record.at < from || record.at >= to {
                continue;
            }
            if record.key != 0 && !seen.insert(record.key) {
                continue;
            }
            let acc = by_agent.entry(source.agent).or_insert_with(|| AgentAcc {
                input: 0,
                output: 0,
                cache: 0,
                cost_usd: 0.0,
                cost_partial: false,
                buckets: bounds
                    .iter()
                    .map(|&at| TeamUsageBucket {
                        at,
                        input: 0,
                        output: 0,
                        cost_usd: 0.0,
                    })
                    .collect(),
            });
            acc.input = acc.input.saturating_add(record.tokens.input);
            acc.output = acc.output.saturating_add(record.tokens.output);
            acc.cache = acc
                .cache
                .saturating_add(record.tokens.cache_read)
                .saturating_add(record.tokens.cache_write);
            match record.cost {
                Some(cost) => acc.cost_usd += cost,
                None => acc.cost_partial = true,
            }
            let b_at = bucket_start(zone, record.at, bucket);
            if let Some(&idx) = bound_index.get(&b_at) {
                let slot = &mut acc.buckets[idx];
                slot.input = slot.input.saturating_add(record.tokens.input);
                slot.output = slot.output.saturating_add(record.tokens.output);
                if let Some(cost) = record.cost {
                    slot.cost_usd += cost;
                }
            }
        }
    }

    let mut list: Vec<TeamAgentUsage> = by_agent
        .into_iter()
        .map(|(agent, mut acc)| {
            for slot in &mut acc.buckets {
                slot.cost_usd = usd(slot.cost_usd);
            }
            TeamAgentUsage {
                agent: agent.to_string(),
                input: acc.input,
                output: acc.output,
                cache: acc.cache,
                cost_usd: usd(acc.cost_usd),
                cost_partial: acc.cost_partial,
                series: acc.buckets,
            }
        })
        .collect();
    list.sort_by(|a, b| {
        b.cost_usd
            .total_cmp(&a.cost_usd)
            .then_with(|| (b.input + b.output).cmp(&(a.input + a.output)))
            .then_with(|| a.agent.cmp(&b.agent))
    });
    TeamUsageReport { by_agent: list }
}

/// 一段時間裡的花費。
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Spent {
    /// 依 API 標價估算的美元。
    pub usd: f64,
    /// 有查不到價格的紀錄（費用偏低）。
    pub partial: bool,
    /// 算進去的訊息數。
    pub messages: u32,
}

/// 從 `since_ms` 到 `now_ms`，這台機器上某個 CLI 的用量依 API 標價估算的費用（同一則訊息只算
/// 一次，子代理一起算）。`family` 有給時只算模型名稱含有它的（例如每週的 Opus 額度）。
#[allow(clippy::too_many_arguments)]
pub fn spend_since(
    harnesses: &Harnesses,
    agent: &str,
    since_ms: u64,
    family: Option<&str>,
    now_ms: u64,
    shared: &Shared,
) -> Spent {
    let days = (now_ms.saturating_sub(since_ms) / 86_400_000 + 2) as u32;
    let cache = refreshed(harnesses, days, now_ms, shared, None, |_| false, |_| true);
    let mut seen = HashSet::new();
    let mut spent = Spent::default();
    for source in sorted(&cache) {
        if source.agent != agent {
            continue;
        }
        for record in &source.records {
            if record.at < since_ms || record.at > now_ms {
                continue;
            }
            if let Some(family) = family {
                let model = source.models.get(record.model as usize);
                if !model.is_some_and(|model| model.to_ascii_lowercase().contains(family)) {
                    continue;
                }
            }
            if record.key != 0 && !seen.insert(record.key) {
                continue;
            }
            match record.cost {
                Some(cost) => spent.usd += cost,
                None => spent.partial = true,
            }
            spent.messages += 1;
        }
    }
    spent
}

/// 快取裡有沒有這些對話的紀錄（指定的對話可能很舊，一般的更新不會解析到）。
fn includes(cache: &Cache, wanted: &[(&'static str, String)]) -> bool {
    wanted.iter().all(|(agent, id)| {
        cache
            .files
            .values()
            .any(|source| source.agent == *agent && source.session == *id)
    })
}

/// 更新要用的檔案（修改時間在近 `days` 天、至少 30 天內的，加上 `also` 選中的，不論修改時間），
/// 傳回鎖住的快取拿去彙總。等前一個請求做完時，如果有一次在這個請求到了之後才開始的更新已經做完、
/// 而且夠用（`covered` 檢查指定的對話），就直接用它（見 [`Shared`]）。
///
/// `only` 指定一種 CLI 時只掃、只解析它的紀錄，其他 CLI 在快取裡的部分原樣留著：一個會話的用量只看它自己
/// 那種 CLI 的紀錄，不必因為這個 CLI 寫了一行就把所有 CLI 的紀錄目錄（Claude Code 的 projects、Codex 的
/// 每個日期目錄）都重掃一次。這種更新不記成做完的一次完整更新，整體用量照舊自己完整更新。
#[allow(clippy::too_many_arguments)]
fn refreshed<'a>(
    harnesses: &Harnesses,
    days: u32,
    now_ms: u64,
    shared: &'a Shared,
    only: Option<&str>,
    also: impl Fn(&Found) -> bool,
    covered: impl Fn(&Cache) -> bool,
) -> MutexGuard<'a, Cache> {
    let span = days.max(TOTAL_DAYS);
    let seen = shared.started.load(Ordering::SeqCst);
    let _turn = shared
        .refresh
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let done = *shared
        .last
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if done.is_some_and(|done| done.sequence > seen && done.days >= span) {
        let guard = data(shared);
        if covered(&guard) {
            return guard;
        }
    }
    let sequence = shared.started.fetch_add(1, Ordering::SeqCst) + 1;
    // 掃目錄（不鎖）。
    let scanned = |agent: &str| only.is_none_or(|only| only == agent);
    let found = match only {
        Some(agent) => harnesses
            .of(agent)
            .map(|harness| harness.files())
            .unwrap_or_default(),
        None => discover(harnesses),
    };
    // 紀錄的時間不會晚於檔案的寫入時間，修改時間早於範圍的檔案不必解析；多留兩天緩衝時區與時鐘誤差。
    let since = now_ms.saturating_sub(u64::from(span + 2) * DAY_MS);
    // 同一會話的檔案（Claude Code 的主檔與子代理）只要有一個在範圍內就全部解析，費用才能依整個會話分攤。
    let active = found
        .iter()
        .filter(|found| found.modified >= since)
        .map(|found| (found.agent, found.session.as_str()))
        .collect::<HashSet<_>>();
    let work = found
        .iter()
        .filter(|found| {
            found.modified >= since
                || active.contains(&(found.agent, found.session.as_str()))
                || also(found)
        })
        .collect::<Vec<_>>();
    // 短暫鎖住：拿掉已經不在的檔案，取出有新內容要解析的檔案（已解析紀錄與時區無關，換時區不清空）。
    let mut jobs = {
        let mut cache = data(shared);
        let present = found
            .iter()
            .map(|found| found.path.as_path())
            .collect::<HashSet<_>>();
        cache
            .files
            .retain(|path, source| !scanned(source.agent) || present.contains(path.as_path()));
        work.iter()
            .filter_map(|found| match cache.files.get(&found.path) {
                Some(source) if source.pending(found) == 0 => None,
                Some(_) => cache
                    .files
                    .remove(&found.path)
                    .map(|source| (*found, source)),
                None => Some((*found, Source::new(found))),
            })
            .collect::<Vec<_>>()
    };
    // 解析（不鎖）。
    let (read_files, read_bytes) = refresh_all(&mut jobs, harnesses);
    if read_files > 0 {
        shared.parsed_files.fetch_add(read_files, Ordering::Relaxed);
    }
    if read_bytes > 0 {
        shared.parsed_bytes.fetch_add(read_bytes, Ordering::Relaxed);
    }
    // 短暫鎖住放回去；CLI 另外記的對話名稱（Codex 的索引檔）沒變就沿用外掛上次讀的。
    let mut cache = data(shared);
    for (found, source) in jobs {
        cache.files.insert(found.path.clone(), source);
    }
    let names = harnesses
        .all()
        .filter(|harness| scanned(harness.id()))
        .flat_map(|harness| {
            let agent = harness.id();
            harness
                .names()
                .unwrap_or_default()
                .into_iter()
                .map(move |(id, name)| ((agent, id), name))
        })
        .collect::<Vec<_>>();
    cache.names.retain(|(agent, _), _| !scanned(agent));
    cache.names.extend(names);
    if only.is_none() {
        *shared
            .last
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(Done {
            sequence,
            days: span,
        });
    }
    cache
}

/// 找出所有紀錄檔（各 CLI 的外掛自己知道放在哪，見 [`Harness::files`]）。
pub(crate) fn discover(harnesses: &Harnesses) -> Vec<Found> {
    harnesses
        .all()
        .flat_map(|harness| harness.files())
        .collect()
}

/// 平行解析檔案的執行緒數上限：最多取可用核心數的一半（至少 1，且不超過 [`THREADS`]），避免佔滿整台機器。
fn max_parse_threads(cores: usize) -> usize {
    (cores / 2).clamp(1, THREADS)
}

/// 解析取出來的檔案。檔案彼此獨立：平行解析，待解析的位元組多的先做；回傳實際讀檔次數與掃描位元組數。
fn refresh_all(jobs: &mut Vec<(&Found, Source)>, harnesses: &Harnesses) -> (u64, u64) {
    // 由小到大排序，pop 時先拿到最大的。
    jobs.sort_by_key(|(found, source)| source.pending(found));
    let busy = jobs
        .iter()
        .filter(|(found, source)| source.pending(found) > 0)
        .count();
    let cores = thread::available_parallelism().map_or(1, |count| count.get());
    let threads = max_parse_threads(cores).min(busy);
    if threads <= 1 {
        let mut total_files = 0_u64;
        let mut total_bytes = 0_u64;
        for (found, source) in jobs.iter_mut() {
            if let Some(harness) = harnesses.of(source.agent) {
                let (files, bytes) = source.refresh(found, harness);
                total_files += files;
                total_bytes += bytes;
            }
        }
        return (total_files, total_bytes);
    }
    let queue = Mutex::new(std::mem::take(jobs));
    let done = Mutex::new(Vec::new());
    let read_files = AtomicU64::new(0);
    let read_bytes = AtomicU64::new(0);
    thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| loop {
                let next = queue.lock().unwrap().pop();
                let Some((found, mut source)) = next else {
                    break;
                };
                if let Some(harness) = harnesses.of(source.agent) {
                    let (files, bytes) = source.refresh(found, harness);
                    if files > 0 {
                        read_files.fetch_add(files, Ordering::Relaxed);
                    }
                    if bytes > 0 {
                        read_bytes.fetch_add(bytes, Ordering::Relaxed);
                    }
                }
                done.lock().unwrap().push((found, source));
            });
        }
    });
    *jobs = done.into_inner().unwrap();
    (
        read_files.load(Ordering::Relaxed),
        read_bytes.load(Ordering::Relaxed),
    )
}

impl Source {
    fn new(found: &Found) -> Self {
        Self {
            agent: found.agent,
            session: found.session.clone(),
            sidechain: found.sidechain,
            len: 0,
            modified: 0,
            offset: 0,
            head: None,
            cwd: None,
            title: None,
            parent: None,
            meta: false,
            models: Vec::new(),
            records: Vec::new(),
            index: HashMap::new(),
            previous: None,
            model: None,
            last_at: 0,
        }
    }

    /// 還有多少位元組要解析；沒有變動時是 0。
    fn pending(&self, found: &Found) -> u64 {
        if found.len == self.len && found.modified == self.modified {
            0
        } else {
            found.len.saturating_sub(self.offset).max(1)
        }
    }

    fn refresh(&mut self, found: &Found, harness: &dyn Harness) -> (u64, u64) {
        if self.pending(found) == 0 {
            return (0, 0);
        }
        if !self.continues(&found.path, found.len) {
            *self = Source::new(found);
        }
        let mut files_read = 0_u64;
        let mut bytes_read = 0_u64;
        if found.len > self.offset {
            let from = self.offset;
            let fallback = found.modified;
            files_read = 1;
            let scanned = scan(
                &found.path,
                from,
                found.len,
                |prefix| harness.usage_wanted(prefix),
                |line| harness.usage_line(self, line, fallback),
            );
            match scanned {
                Ok(offset) => {
                    bytes_read = offset.saturating_sub(from);
                    self.offset = offset;
                }
                Err(_) => {
                    // 讀到一半失敗：已加入的紀錄可能不完整，下次從頭再來，避免重複計入。
                    *self = Source::new(found);
                    return (files_read, 0);
                }
            }
        }
        if self.head.is_none() && self.offset > 0 {
            self.head = fingerprint(&found.path, self.offset.min(HEAD));
        }
        self.len = found.len;
        self.modified = found.modified;
        (files_read, bytes_read)
    }

    /// 檔案是否只是在尾端追加：沒有變短、檔首指紋相同、已解析位置的前一個位元組仍是換行。
    fn continues(&self, path: &Path, len: u64) -> bool {
        if self.offset == 0 {
            return true;
        }
        if len < self.offset {
            return false;
        }
        if let Some((length, hash)) = self.head {
            if fingerprint(path, length) != Some((length, hash)) {
                return false;
            }
        }
        let mut byte = [0u8];
        File::open(path)
            .and_then(|mut file| {
                file.seek(SeekFrom::Start(self.offset - 1))?;
                file.read_exact(&mut byte)
            })
            .is_ok()
            && byte[0] == b'\n'
    }

    /// 紀錄沒有時間時，沿用前一筆紀錄的時間；都沒有就用檔案的修改時間。
    pub(crate) fn time_or(&self, fallback: u64) -> u64 {
        if self.last_at > 0 {
            self.last_at
        } else {
            fallback
        }
    }

    /// 同一鍵的紀錄以後來的為準（串流回覆的最後一行用量最完整）。
    pub(crate) fn put(&mut self, record: Record) {
        if record.key != 0 {
            if let Some(&index) = self.index.get(&record.key) {
                self.records[index] = record;
                return;
            }
            self.index.insert(record.key, self.records.len());
        }
        self.records.push(record);
    }

    pub(crate) fn model_index(&mut self, model: &str) -> u32 {
        if let Some(index) = self.models.iter().position(|known| known == model) {
            return index as u32;
        }
        self.models.push(model.to_string());
        (self.models.len() - 1) as u32
    }

    pub(crate) fn set_title(&mut self, title: Option<String>) {
        if let Some(title) = title
            .as_deref()
            .map(str::trim)
            .filter(|title| !title.is_empty())
        {
            self.title = Some(keep_head(title, TITLE_TEXT));
        }
    }
}

pub(crate) const TYPE_KEY: &[u8] = b"\"type\":\"";

/// `from` 之後第一個 `"type":"…"` 的值與它的結尾位置。JSON 字串裡的引號一定會跳脫，
/// 所以這串位元組只會出現在真正的鍵值上；值被截斷時傳回 `None`。
pub(crate) fn type_at(bytes: &[u8], from: usize) -> Option<(&[u8], usize)> {
    let start = from + find(bytes.get(from..)?, TYPE_KEY)? + TYPE_KEY.len();
    let length = bytes.get(start..)?.iter().position(|&byte| byte == b'"')?;
    Some((&bytes[start..start + length], start + length))
}

pub(crate) fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

pub(crate) fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    find(haystack, needle).is_some()
}

/// 逐行掃描 `[from, to)`，只交出以換行結尾的完整行；傳回最後一個完整行之後的位置，
/// 尚未寫完的最後一行留待下次。`wanted` 只看行首（最多 `PEEK` 位元組）決定要不要整行：
/// 不要的行用 `skip_until` 跳過，不複製也不解析；超過 `LINE_LIMIT` 的行一律略過。
fn scan(
    path: &Path,
    from: u64,
    to: u64,
    wanted: impl FnMut(&[u8]) -> bool,
    each: impl FnMut(&[u8]),
) -> io::Result<u64> {
    scan_with(path, from, to, BUFFER, PEEK, LINE_LIMIT, wanted, each)
}

#[allow(clippy::too_many_arguments)]
fn scan_with(
    path: &Path,
    from: u64,
    to: u64,
    capacity: usize,
    peek: usize,
    limit: usize,
    mut wanted: impl FnMut(&[u8]) -> bool,
    mut each: impl FnMut(&[u8]),
) -> io::Result<u64> {
    if to <= from {
        return Ok(from);
    }
    let mut file = File::open(path)?;
    // skip_until 讀到範圍結尾時分不出是否遇到了換行，先看最後一個位元組。
    let mut last = [0u8];
    file.seek(SeekFrom::Start(to - 1))?;
    file.read_exact(&mut last)?;
    let closed = last[0] == b'\n';
    file.seek(SeekFrom::Start(from))?;
    let mut reader = BufReader::with_capacity(capacity, file.take(to - from));
    let mut position = from;
    let mut line = Vec::new();
    loop {
        let buffer = reader.fill_buf()?;
        if buffer.is_empty() {
            break;
        }
        let visible = &buffer[..buffer.len().min(peek)];
        if let Some(end) = visible.iter().position(|&byte| byte == b'\n') {
            // 整行都在緩衝區裡：直接處理，不複製。
            let text = &visible[..end];
            if !text.is_empty() && wanted(text) {
                each(text);
            }
            reader.consume(end + 1);
            position += end as u64 + 1;
            continue;
        }
        let decided = (visible.len() == peek).then(|| wanted(visible));
        if decided == Some(false) {
            let skipped = reader.skip_until(b'\n')? as u64;
            if position + skipped == to && !closed {
                break;
            }
            position += skipped;
            continue;
        }
        // 需要整行，或緩衝區尾端剩下的位元組不夠判斷：讀出整行（有上限）再說。
        line.clear();
        let read = reader
            .by_ref()
            .take(limit as u64 + 1)
            .read_until(b'\n', &mut line)? as u64;
        if line.last() == Some(&b'\n') {
            line.pop();
            if !line.is_empty() && (decided == Some(true) || wanted(&line[..line.len().min(peek)]))
            {
                each(&line);
            }
            position += read;
            continue;
        }
        if line.len() <= limit {
            // 檔尾尚未寫完的行。
            break;
        }
        // 超長的行（例如內嵌的大型圖片）：略過剩下的部分。
        let skipped = reader.skip_until(b'\n')? as u64;
        if position + read + skipped == to && !closed {
            break;
        }
        position += read + skipped;
    }
    Ok(position)
}

/// 檔首 `length` 個位元組的雜湊。
fn fingerprint(path: &Path, length: u64) -> Option<(u64, u64)> {
    let mut buffer = Vec::new();
    File::open(path)
        .ok()?
        .take(length)
        .read_to_end(&mut buffer)
        .ok()?;
    (buffer.len() as u64 == length).then(|| (length, digest(&buffer)))
}

fn digest(value: impl Hash) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

/// 去重鍵；0 保留給「無法辨識」。
pub(crate) fn key_of(value: impl Hash) -> u64 {
    digest(value).max(1)
}

pub(crate) fn identifier(value: Option<String>) -> Option<String> {
    value
        .map(|id| id.trim().to_string())
        .filter(|id| !id.is_empty() && id.len() <= 128)
}

pub(crate) fn count(value: &Value) -> u64 {
    value
        .as_u64()
        .or_else(|| {
            value
                .as_f64()
                .filter(|number| number.is_finite() && *number >= 0.0)
                .map(|number| number.round() as u64)
        })
        .unwrap_or(0)
}

/// 彙整快取裡的紀錄（依指定時區與本機偏移函式切日）。
fn aggregate(
    cache: &Cache,
    zone: Zone,
    days: u32,
    now_ms: u64,
    offset_at: impl Fn(i64) -> i64,
) -> Report {
    let mut clock = Clock::new(zone);
    let today = clock.day_with(now_ms, &offset_at);
    let first = today - days as i32 + 1;
    // 合計的起點：今天、近 7 天、近 30 天。
    let starts = [today, today - 6, today - TOTAL_DAYS as i32 + 1];
    let sources = sorted(cache);
    let roots = Roots::new(&sources);

    // 第一輪：會話層級的資訊（工作目錄、標題、費用、更新時間）。
    let mut groups = HashMap::<(&'static str, String), Group>::new();
    let mut keys = Vec::with_capacity(sources.len());
    for &source in &sources {
        let root = roots.of(source);
        let key = (source.agent, root.to_string());
        groups.entry(key.clone()).or_default().note(source, root);
        keys.push(key);
    }
    for ((agent, id), group) in &mut groups {
        group.rename(&cache.names, agent, id);
    }

    // 第二輪：逐則紀錄。同一訊息（Claude 的訊息 ID、Codex 的事件）出現在多個檔案時只算一次。
    let mut seen = HashSet::new();
    let mut by_day = HashMap::<(i32, &'static str), Amount>::new();
    let mut by_model = ModelTotals::new();
    let mut cost_partial = false;
    let mut totals = [Amount::default(); 3];
    for (&source, key) in sources.iter().zip(&keys) {
        let group = groups.get_mut(key).expect("每個檔案都有對應的會話");
        for record in &source.records {
            if record.key != 0 && !seen.insert(record.key) {
                continue;
            }
            let record_day = clock.day_with(record.at, &offset_at);
            if record_day > today {
                continue;
            }
            for (total, start) in totals.iter_mut().zip(starts) {
                if record_day >= start {
                    total.add_record(record);
                }
            }
            if record_day < first {
                continue;
            }
            cost_partial |= record.cost.is_none();
            by_day
                .entry((record_day, source.agent))
                .or_default()
                .add_record(record);
            add_model(&mut by_model, source, record);
            group.amount.add_record(record);
            group.active = true;
        }
    }

    let mut projects = HashMap::<(&'static str, &str), (Amount, u64)>::new();
    for ((agent, _), group) in &groups {
        if !group.active && group.amount.cost_usd.is_none() {
            continue;
        }
        let entry = projects.entry((*agent, group.cwd.as_str())).or_default();
        entry.0.tokens.add(&group.amount.tokens);
        if let Some(usd) = group.amount.cost_usd {
            entry.0.add_cost(usd);
        }
        entry.1 += 1;
    }

    let mut days_list = by_day
        .into_iter()
        .map(|((day, agent), amount)| Day {
            date: date(day),
            agent,
            amount: rounded(amount),
        })
        .collect::<Vec<_>>();
    days_list.sort_by(|a, b| a.date.cmp(&b.date).then(a.agent.cmp(&b.agent)));

    let models = model_list(by_model);

    let mut project_list = projects
        .into_iter()
        .map(|((agent, cwd), (amount, sessions))| ProjectUsage {
            agent,
            cwd: cwd.to_string(),
            amount: rounded(amount),
            sessions,
        })
        .collect::<Vec<_>>();
    project_list.sort_by(|a, b| {
        b.amount
            .tokens
            .total()
            .cmp(&a.amount.tokens.total())
            .then(a.agent.cmp(&b.agent))
            .then(a.cwd.cmp(&b.cwd))
    });
    project_list.truncate(PROJECT_LIMIT);

    let mut sessions = groups
        .into_iter()
        .filter(|(_, group)| group.active)
        .map(|((agent, id), group)| SessionUsage {
            agent,
            session_id: id,
            cwd: group.cwd,
            title: group.title,
            amount: rounded(group.amount),
            updated_at: group.updated_at,
        })
        .collect::<Vec<_>>();
    sessions.sort_by(|a, b| {
        b.amount
            .tokens
            .total()
            .cmp(&a.amount.tokens.total())
            .then(b.updated_at.cmp(&a.updated_at))
            .then(a.session_id.cmp(&b.session_id))
    });
    sessions.truncate(SESSION_LIMIT);

    let [today_total, week, month] = totals.map(rounded);
    Report {
        generated_at: now_ms,
        from: date(first),
        to: date(today),
        days: days_list,
        by_model: models,
        by_project: project_list,
        sessions,
        totals: Totals {
            today: today_total,
            week,
            month,
        },
        cost_partial,
    }
}

/// 彙整指定對話的全部紀錄（不限日期）；`wanted` 的對話 ID 對應 [`Roots::of`] 找到的最上層對話。
fn aggregate_session(
    cache: &Cache,
    wanted: &[(&'static str, String)],
    now_ms: u64,
) -> SessionReport {
    let sources = sorted(cache);
    let roots = Roots::new(&sources);

    // 第一輪：挑出這些對話的檔案（同一段對話重複出現時用第一個位置），記下會話層級的資訊。
    let mut groups = wanted.iter().map(|_| Group::default()).collect::<Vec<_>>();
    let mut picked = Vec::new();
    for &source in &sources {
        let root = roots.of(source);
        let Some(slot) = wanted
            .iter()
            .position(|(agent, id)| *agent == source.agent && id == root)
        else {
            continue;
        };
        groups[slot].note(source, root);
        picked.push((slot, source));
    }
    for ((agent, id), group) in wanted.iter().zip(&mut groups) {
        group.rename(&cache.names, agent, id);
    }

    // 第二輪：逐則紀錄，去重的方式同 `aggregate`。同一則紀錄出現在多段對話（例如分支出去的對話
    // 帶著原本的紀錄）時算在先綁定的那段；同一段對話內仍依路徑（排序是穩定的）。
    picked.sort_by_key(|(slot, _)| *slot);
    let mut seen = HashSet::new();
    let mut total = Amount::default();
    let mut by_model = ModelTotals::new();
    let mut cost_partial = false;
    for (slot, source) in picked {
        let group = &mut groups[slot];
        for record in &source.records {
            if record.key != 0 && !seen.insert(record.key) {
                continue;
            }
            cost_partial |= record.cost.is_none();
            total.add_record(record);
            add_model(&mut by_model, source, record);
            group.amount.add_record(record);
            group.active = true;
        }
    }

    let conversations = wanted
        .iter()
        .zip(groups)
        .filter(|(_, group)| group.active)
        .map(|((agent, id), group)| SessionUsage {
            agent: *agent,
            session_id: id.clone(),
            cwd: group.cwd,
            title: group.title,
            amount: rounded(group.amount),
            updated_at: group.updated_at,
        })
        .collect();
    SessionReport {
        generated_at: now_ms,
        total: rounded(total),
        by_model: model_list(by_model),
        conversations,
        cost_partial,
    }
}

/// 快取裡的紀錄檔，依路徑排序，讓重複紀錄的取捨固定。
fn sorted(cache: &Cache) -> Vec<&Source> {
    let mut sources = cache.files.iter().collect::<Vec<_>>();
    sources.sort_by(|a, b| a.0.cmp(b.0));
    sources.into_iter().map(|(_, source)| source).collect()
}

/// Codex 的子代理與自動審查另開檔案，記著父對話；用來把它們併入最上層的對話。
struct Roots<'a>(HashMap<&'a str, &'a str>);

impl<'a> Roots<'a> {
    fn new(sources: &[&'a Source]) -> Self {
        Self(
            sources
                .iter()
                .filter_map(|source| Some((source.session.as_str(), source.parent.as_deref()?)))
                .collect(),
        )
    }

    /// 紀錄檔所屬的最上層對話：記著父對話的（Codex 的子代理與自動審查）沿著父對話往上找（最多 8 層，
    /// 避免循環）；Claude Code 的子代理檔案本來就記著所屬對話。
    fn of(&self, source: &'a Source) -> &'a str {
        let mut id = source.session.as_str();
        for _ in 0..8 {
            match self.0.get(id) {
                Some(&parent) if parent != id => id = parent,
                _ => break,
            }
        }
        id
    }
}

/// 彙整中的單一會話（Claude 主檔加子代理；Codex 對話加其子代理）。
#[derive(Default)]
struct Group {
    cwd: String,
    /// 工作目錄的來源：0 尚無、1 子代理、2 主檔。
    cwd_rank: u8,
    title: Option<String>,
    updated_at: u64,
    amount: Amount,
    /// 範圍內有用量。
    active: bool,
}

impl Group {
    /// 併入一個紀錄檔的會話層級資訊：工作目錄以主檔（不是子代理的檔案、就是最上層的對話）
    /// 的為準，沒有才用子代理的；標題只取主檔的；更新時間取最晚的。
    fn note(&mut self, source: &Source, root: &str) {
        let primary = !source.sidechain && source.session == root;
        if let Some(cwd) = &source.cwd {
            let rank = if primary { 2 } else { 1 };
            if rank > self.cwd_rank {
                self.cwd = cwd.clone();
                self.cwd_rank = rank;
            }
        }
        if primary && source.title.is_some() {
            self.title = source.title.clone();
        }
        self.updated_at = self.updated_at.max(source.last_at);
    }

    /// CLI 另外記的對話名稱（Codex 的 `session_index.jsonl`）優先於紀錄裡的標題。
    fn rename(
        &mut self,
        names: &HashMap<(&'static str, String), String>,
        agent: &'static str,
        id: &str,
    ) {
        if let Some(name) = names.get(&(agent, id.to_string())) {
            self.title = Some(name.clone());
        }
    }
}

/// 每個模型的 token 數、回覆次數與費用（完全查不到價格時沒有）。
type ModelTotals<'a> = HashMap<(&'static str, &'a str), (Tokens, u64, Option<f64>)>;

fn add_model<'a>(by_model: &mut ModelTotals<'a>, source: &'a Source, record: &Record) {
    let model = source
        .models
        .get(record.model as usize)
        .map_or("", String::as_str);
    let entry = by_model.entry((source.agent, model)).or_default();
    entry.0.add(&record.tokens);
    entry.1 += 1;
    if let Some(usd) = record.cost {
        *entry.2.get_or_insert(0.0) += usd;
    }
}

/// 模型清單，token 多的在前。
fn model_list(by_model: ModelTotals) -> Vec<ModelUsage> {
    let mut models = by_model
        .into_iter()
        .map(|((agent, model), (tokens, messages, cost))| ModelUsage {
            costs: cost_split(model, &tokens, cost),
            agent,
            model: model.to_string(),
            tokens,
            messages,
            cost_usd: cost.map(usd),
        })
        .collect::<Vec<_>>();
    models.sort_by(|a, b| {
        b.tokens
            .total()
            .cmp(&a.tokens.total())
            .then(a.agent.cmp(&b.agent))
            .then(a.model.cmp(&b.model))
    });
    models
}

fn rounded(mut amount: Amount) -> Amount {
    amount.cost_usd = amount.cost_usd.map(usd);
    amount
}

/// 費用取到 1e-6 美元，避免浮點加總的尾數。
pub(crate) fn usd(value: f64) -> f64 {
    (value * 1_000_000.0).round() / 1_000_000.0
}

/// 1970-01-01 起算的天數轉成 `YYYY-MM-DD`（Howard Hinnant 的演算法）。
fn date(day: i32) -> String {
    let days = i64::from(day) + 719_468;
    let era = days.div_euclid(146_097);
    let day_of_era = days - era * 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day_of_month = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 {
        month_index + 3
    } else {
        month_index - 9
    };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day_of_month:02}")
}

/// 把時間換成本機日期；本機時區的偏移以 15 分鐘為單位記住（時區只在整點、半點或刻鐘變動）。
#[derive(Debug, Clone, Copy)]
pub struct Clock {
    zone: Zone,
    slot: i64,
    offset: i64,
}

impl Clock {
    fn new(zone: Zone) -> Self {
        Self {
            zone,
            slot: i64::MIN,
            offset: 0,
        }
    }

    fn day_with(&mut self, at_ms: u64, offset_at: impl FnOnce(i64) -> i64) -> i32 {
        let seconds = (at_ms / 1000) as i64;
        let offset = match self.zone {
            Zone::Fixed(offset) => i64::from(offset),
            Zone::Local => {
                let slot = seconds.div_euclid(900);
                if slot != self.slot {
                    self.slot = slot;
                    self.offset = offset_at(slot * 900);
                }
                self.offset
            }
        };
        (seconds + offset).div_euclid(86_400) as i32
    }

    #[cfg(test)]
    pub(crate) fn day(&mut self, at_ms: u64) -> i32 {
        self.day_with(at_ms, local_offset)
    }
}

/// 某個時刻在伺服器本機時區的 UTC 偏移秒數（含夏令時間）。標準函式庫沒有時區資料，
/// 這裡直接呼叫 C 函式庫的 `localtime_r`：它依 `TZ` 環境變數或 `/etc/localtime` 判斷。
#[cfg(all(unix, target_pointer_width = "64"))]
pub(crate) fn local_offset(seconds: i64) -> i64 {
    use std::{
        mem::MaybeUninit,
        os::raw::{c_char, c_int, c_long},
        sync::Once,
    };
    /// glibc、musl 與 macOS 在 64 位元平台上的 `struct tm` 版面相同；`gmtoff` 是該時刻的 UTC 偏移秒數。
    #[repr(C)]
    #[allow(dead_code)]
    struct Tm {
        second: c_int,
        minute: c_int,
        hour: c_int,
        day: c_int,
        month: c_int,
        year: c_int,
        weekday: c_int,
        yearday: c_int,
        dst: c_int,
        gmtoff: c_long,
        zone: *const c_char,
    }
    extern "C" {
        fn tzset();
        fn localtime_r(time: *const i64, result: *mut Tm) -> *mut Tm;
    }
    static INIT: Once = Once::new();
    // SAFETY: tzset 只讀取 TZ 環境變數與系統時區檔並初始化 C 函式庫內部的時區狀態；本服務執行期間不修改環境變數。
    INIT.call_once(|| unsafe { tzset() });
    let mut tm = MaybeUninit::<Tm>::zeroed();
    // SAFETY: localtime_r 是可重入版本，只寫入呼叫端提供的結構；失敗時傳回空指標、不寫入。
    let result = unsafe { localtime_r(&seconds, tm.as_mut_ptr()) };
    if result.is_null() {
        return 0;
    }
    // SAFETY: 成功時整個結構都已寫入；先前也已清為零。
    unsafe { tm.assume_init() }.gmtoff
}

/// 格里曆 `(year, month 1..=12, day 1..=31)` 自 1970-01-01 起的整天數（Howard Hinnant 算法）。
#[cfg(any(windows, test))]
const fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Windows：以 UCRT `_tzset` 與可重入 `_localtime64_s` 計算該時刻的本機時區 UTC 偏移秒數（含夏令時間）。
#[cfg(windows)]
pub(crate) fn local_offset(seconds: i64) -> i64 {
    use std::{mem::MaybeUninit, os::raw::c_int, sync::Once};

    #[repr(C)]
    struct WinTm {
        second: c_int,
        minute: c_int,
        hour: c_int,
        day: c_int,
        month: c_int,
        year: c_int,
        weekday: c_int,
        yearday: c_int,
        dst: c_int,
    }
    extern "C" {
        fn _tzset();
        fn _localtime64_s(tm_out: *mut WinTm, time: *const i64) -> c_int;
    }

    static INIT: Once = Once::new();
    // SAFETY: `_tzset` 讀取系統時區與 TZ 環境變數初始化 CRT 時區表。
    INIT.call_once(|| unsafe { _tzset() });
    // Microsoft UCRT `_localtime64_s` 僅接受 1970-01-01 至 3000-12-31 的非負秒數；負值退回 epoch 基準偏移。
    let query = seconds.clamp(0, 32_535_215_999);
    let mut tm = MaybeUninit::<WinTm>::zeroed();
    // SAFETY: `_localtime64_s` 為執行緒安全版本，僅寫入 `tm` 且回傳 0 代表成功。
    let rc = unsafe { _localtime64_s(tm.as_mut_ptr(), &query) };
    if rc != 0 {
        return 0;
    }
    // SAFETY: `rc == 0` 時結構已完整寫入。
    let tm = unsafe { tm.assume_init() };
    let days = days_from_civil(
        i64::from(tm.year) + 1900,
        i64::from(tm.month) + 1,
        i64::from(tm.day),
    );
    let local_seconds = days * 86_400
        + i64::from(tm.hour) * 3_600
        + i64::from(tm.minute) * 60
        + i64::from(tm.second);
    local_seconds - query
}

/// 其他平台沒有可靠的本機時區來源，以 UTC 切日。
#[cfg(not(any(all(unix, target_pointer_width = "64"), windows)))]
pub(crate) fn local_offset(_seconds: i64) -> i64 {
    0
}

pub(crate) fn text<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    Ok(match Value::deserialize(deserializer)? {
        Value::String(text) => Some(text),
        _ => None,
    })
}

/// 物件才解析成 `T`，其他型別當作沒有（並且只略過、不建立結構）。
pub(crate) fn object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<Option<T>, D::Error> {
    struct Lenient<T>(PhantomData<T>);
    impl<'de, T: Deserialize<'de>> Visitor<'de> for Lenient<T> {
        type Value = Option<T>;
        fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
            formatter.write_str("任何 JSON 值")
        }
        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            T::deserialize(MapAccessDeserializer::new(map)).map(Some)
        }
        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok(None)
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
            Ok(None)
        }
    }
    deserializer.deserialize_any(Lenient(PhantomData))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cost_split_shares_the_real_total_by_list_price() {
        let tokens = Tokens {
            input: 1_000,
            output: 1_000,
            cache_read: 100_000,
            cache_write: 10_000,
        };
        let model = "claude-opus-5";
        let price = crate::pricing::price(model).unwrap();
        let listed = (1_000.0 * price.input
            + 1_000.0 * price.output
            + 100_000.0 * price.cache_read
            + 10_000.0 * price.cache_write_5m)
            / 1_000_000.0;
        // 快速模式等倍數已經在總費用裡：各類照比例放大，加起來等於總費用。
        let split = cost_split(model, &tokens, Some(listed * 2.0)).unwrap();
        let sum = split.input + split.output + split.cache_read + split.cache_write;
        assert!((sum - listed * 2.0).abs() < 1e-5);
        assert!((split.output / split.input - price.output / price.input).abs() < 1e-3);
        assert!(cost_split("unknown-model", &tokens, Some(1.0)).is_none());
        assert!(cost_split(model, &tokens, None).is_none());
    }
    use std::io::Write;

    #[test]
    fn dates_round_trip_through_day_numbers() {
        assert_eq!(date(0), "1970-01-01");
        assert_eq!(date(-1), "1969-12-31");
        assert_eq!(date(11_016), "2000-02-29");
        // 2026-10-15T07:15:26.280Z
        let mut clock = Clock::new(Zone::Fixed(0));
        assert_eq!(date(clock.day(1_792_048_526_280)), "2026-10-15");
        let mut west = Clock::new(Zone::Fixed(-8 * 3600));
        assert_eq!(date(west.day(1_792_048_526_280)), "2026-10-14");
        let mut east = Clock::new(Zone::Fixed(17 * 3600));
        assert_eq!(date(east.day(1_792_048_526_280)), "2026-10-16");
    }

    #[test]
    fn local_offset_is_a_plausible_zone() {
        assert_eq!(days_from_civil(1970, 1, 1), 0);
        assert_eq!(days_from_civil(1969, 12, 31), -1);
        assert_eq!(days_from_civil(2000, 2, 29), 11_016);
        assert_eq!(days_from_civil(2026, 10, 15), 20_741);
        for ts in [1_792_048_526_i64, 0, -86_400] {
            let offset = local_offset(ts);
            assert!((-14 * 3600..=14 * 3600).contains(&offset), "{ts}: {offset}");
            assert_eq!(offset % 900, 0, "時區偏移以刻鐘為單位: {offset}");
        }
    }

    #[test]
    fn type_prefix_decides_which_lines_are_read() {
        let user = br#"{"parentUuid":"x","isSidechain":false,"promptId":"p","type":"user","message":{"role":"user","content":"hi"}}"#;
        let reply = br#"{"parentUuid":"x","isSidechain":false,"message":{"model":"claude-x","id":"msg_1","type":"message","role":"assistant"#;
        let escaped = br#"{"message":{"content":"{\"type\":\"user\"}","type":"message"}}"#;
        assert!(!crate::harness::claude::usage::wanted(user));
        assert!(crate::harness::claude::usage::wanted(reply));
        assert_eq!(
            type_at(escaped, 0).map(|(kind, _)| kind),
            Some(&b"message"[..])
        );
        // 值被行首截斷時看不出型別，保險起見整行讀出。
        assert!(crate::harness::claude::usage::wanted(
            br#"{"parentUuid":"x","type":"us"#
        ));

        let token = br#"{"timestamp":"2026-10-15T07:15:26.280Z","ordinal":3,"type":"event_msg","payload":{"type":"token_count","info":null}}"#;
        let message = br#"{"timestamp":"2026-10-15T07:15:26.280Z","ordinal":4,"type":"event_msg","payload":{"type":"agent_message","message":"x"}}"#;
        let item = br#"{"timestamp":"2026-10-15T07:15:26.280Z","ordinal":5,"type":"response_item","payload":{"type":"message"}}"#;
        assert!(crate::harness::codex::usage::wanted(token));
        assert!(!crate::harness::codex::usage::wanted(message));
        assert!(!crate::harness::codex::usage::wanted(item));
        assert!(crate::harness::codex::usage::wanted(
            br#"{"timestamp":"t","type":"turn_context","payload":{}}"#
        ));
    }

    /// 與逐行切開的簡單做法比較：各種緩衝區大小、行首長度與上限下結果都要相同。
    #[test]
    fn scanner_matches_a_naive_line_split() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("lines.jsonl");
        let mut content = Vec::new();
        for index in 0..60usize {
            let kind = if index % 3 == 0 { "skip" } else { "keep" };
            let filler = "x".repeat((index * 37) % 300);
            content.extend_from_slice(
                format!("{{\"type\":\"{kind}\",\"n\":{index},\"f\":\"{filler}\"}}\n").as_bytes(),
            );
            if index % 7 == 0 {
                content.push(b'\n');
            }
        }
        // 尚未寫完的最後一行。
        content.extend_from_slice(b"{\"type\":\"keep\",\"n\":99");
        File::create(&path).unwrap().write_all(&content).unwrap();
        let complete = content.iter().rposition(|&byte| byte == b'\n').unwrap() as u64 + 1;
        let keep = |line: &[u8]| type_at(line, 0).is_none_or(|(kind, _)| kind != b"skip");
        let naive = |from: u64, limit: usize| {
            content[from as usize..complete as usize]
                .split(|&byte| byte == b'\n')
                .filter(|line| {
                    !line.is_empty() && line.len() <= limit && keep(&line[..line.len().min(24)])
                })
                .map(<[u8]>::to_vec)
                .collect::<Vec<_>>()
        };
        let starts = [
            0,
            content.iter().position(|&byte| byte == b'\n').unwrap() as u64 + 1,
        ];
        for from in starts {
            for capacity in [8, 13, 64, 100, 4096] {
                for (peek, limit) in [(24, 1 << 20), (24, 200), (24, 40)] {
                    let mut lines = Vec::new();
                    let end = scan_with(
                        &path,
                        from,
                        content.len() as u64,
                        capacity,
                        peek,
                        limit,
                        keep,
                        |line| lines.push(line.to_vec()),
                    )
                    .unwrap();
                    assert_eq!(
                        end, complete,
                        "capacity {capacity} peek {peek} limit {limit}"
                    );
                    assert_eq!(
                        lines,
                        naive(from, limit),
                        "capacity {capacity} peek {peek} limit {limit}"
                    );
                }
            }
        }
        // 範圍剛好結束在換行上。
        let mut lines = 0;
        let end = scan_with(
            &path,
            0,
            complete,
            16,
            24,
            1 << 20,
            |_| false,
            |_| lines += 1,
        )
        .unwrap();
        assert_eq!((end, lines), (complete, 0));
    }

    /// 一個會話的用量只更新它那種 CLI 的紀錄：Antigravity 的會話寫了一行，不應連 Claude Code 的紀錄也重掃、
    /// 重新解析（正式環境 agy 摘要庫的事件讓 Claude Code 的 projects 與 Codex 的日期目錄一直被重掃）。其他 CLI 在
    /// 快取裡的部分原樣留著，下一次整體更新照常補上。
    #[test]
    fn session_report_only_refreshes_its_own_cli() {
        let dir = tempfile::tempdir().unwrap();
        let claude_root = dir.path().join("claude");
        let codex_root = dir.path().join("codex");
        let agy_root = dir.path().join("agy");
        let claude_proj = claude_root.join("projects").join("demo");
        fs::create_dir_all(&claude_proj).unwrap();
        let now_ms = crate::storage::now();
        let iso = |ms: u64| {
            jiff::Timestamp::from_millisecond(ms as i64)
                .unwrap()
                .to_string()
        };
        let claude_sid = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
        let claude_line = |request: &str, input: u64| {
            format!(
                "{{\"type\":\"assistant\",\"requestId\":\"{request}\",\"sessionId\":\"{claude_sid}\",\"timestamp\":\"{at}\",\"message\":{{\"id\":\"m-{request}\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":{input},\"output_tokens\":1}}}}}}\n",
                at = iso(now_ms - 3_600_000),
            )
        };
        let claude_file = claude_proj.join(format!("{claude_sid}.jsonl"));
        fs::write(&claude_file, claude_line("r1", 100)).unwrap();
        let agy_sid = "1dbc9ca4-b808-4fb0-a8a1-bc4f9e41e596";
        let agy_file = agy_root
            .join("brain")
            .join(agy_sid)
            .join(".system_generated/logs/transcript_full.jsonl");
        fs::create_dir_all(agy_file.parent().unwrap()).unwrap();
        let agy_line = |step: u64, input: u64| {
            format!(
                "{}\n",
                serde_json::json!({
                    "step_index": step, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                    "created_at": iso(now_ms - 3_600_000 + step), "model": "gemini-4-neon-high",
                    "input_tokens": input, "output_tokens": 1, "content": "好。"
                })
            )
        };
        fs::write(&agy_file, agy_line(1, 10)).unwrap();
        let harnesses = Harnesses::new(&claude_root, &codex_root).with_agy(&agy_root);
        let shared = Shared::default();
        let zone = Zone::Fixed(0);
        let claude_records = |shared: &Shared| {
            data(shared)
                .files
                .get(&claude_file)
                .map(|source| source.records.len())
        };
        let _ = report_in(zone, &harnesses, 7, now_ms, &shared);
        assert_eq!(claude_records(&shared), Some(1));

        // 兩種 CLI 都寫了新的一行；只算 Antigravity 會話的用量。
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&claude_file)
            .unwrap();
        file.write_all(claude_line("r2", 200).as_bytes()).unwrap();
        let mut file = fs::OpenOptions::new().append(true).open(&agy_file).unwrap();
        file.write_all(agy_line(2, 20).as_bytes()).unwrap();
        let report = session_report(
            zone,
            &harnesses,
            &[("agy", agy_sid.to_string())],
            now_ms,
            &shared,
        );
        assert_eq!(report.total.tokens.input, 30);
        assert_eq!(
            claude_records(&shared),
            Some(1),
            "Claude Code 的紀錄留在快取裡、沒有重新解析"
        );

        // 整體用量照常更新所有 CLI。
        let _ = report_in(zone, &harnesses, 7, now_ms, &shared);
        assert_eq!(claude_records(&shared), Some(2));
    }

    #[test]
    fn team_report_windows_buckets_replaced_sessions_and_shared_cache() {
        let dir = tempfile::tempdir().unwrap();
        let claude_root = dir.path().join("claude");
        let codex_root = dir.path().join("codex");
        let claude_proj = claude_root.join("projects").join("demo");
        let codex_day = codex_root
            .join("sessions")
            .join("2026")
            .join("12")
            .join("08");
        fs::create_dir_all(&claude_proj).unwrap();
        fs::create_dir_all(&codex_day).unwrap();

        // 2026-12-07T16:30:00Z 換算為 UTC+8 次日 00:30、UTC-5 當日 11:30。
        let t_utc_cross: u64 = 1_796_661_000_000;
        let t_in_window: u64 = t_utc_cross + 3_600_000; // 17:30Z
        let t_before: u64 = t_utc_cross - 2 * DAY_MS; // 窗外
        let from = t_utc_cross - 12 * 3_600_000;
        let to = t_utc_cross + 12 * 3_600_000;

        let iso = |ms: u64| {
            jiff::Timestamp::from_millisecond(ms as i64)
                .unwrap()
                .to_string()
        };

        // 現任會話 sid_cur 與被替換的舊會話 sid_old（都屬 claude，檔名為 UUID）。
        let sid_cur = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
        let sid_old = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";
        let sid_other = "9a8b7c6d-1111-4222-8333-444455556666";
        fs::write(
            claude_proj.join(format!("{sid_cur}.jsonl")),
            format!(
                concat!(
                    "{{\"type\":\"assistant\",\"requestId\":\"req-old\",\"sessionId\":\"{sid}\",\"timestamp\":\"{t0}\",\"message\":{{\"id\":\"m-old\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":999,\"output_tokens\":111}}}}}}\n",
                    "{{\"type\":\"assistant\",\"requestId\":\"req-1\",\"sessionId\":\"{sid}\",\"timestamp\":\"{t1}\",\"message\":{{\"id\":\"m-1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":100,\"output_tokens\":50,\"cache_read_input_tokens\":20}}}}}}\n"
                ),
                sid = sid_cur,
                t0 = iso(t_before),
                t1 = iso(t_utc_cross),
            ),
        )
        .unwrap();
        fs::write(
            claude_proj.join(format!("{sid_old}.jsonl")),
            format!(
                "{{\"type\":\"assistant\",\"requestId\":\"req-2\",\"sessionId\":\"{sid}\",\"timestamp\":\"{t2}\",\"message\":{{\"id\":\"m-2\",\"model\":\"unknown-custom-model\",\"usage\":{{\"input_tokens\":200,\"output_tokens\":80}}}}}}\n",
                sid = sid_old,
                t2 = iso(t_in_window),
            ),
        )
        .unwrap();
        // 非團隊會話不應算入。
        fs::write(
            claude_proj.join(format!("{sid_other}.jsonl")),
            format!(
                "{{\"type\":\"assistant\",\"requestId\":\"req-other\",\"sessionId\":\"{sid}\",\"timestamp\":\"{t1}\",\"message\":{{\"id\":\"m-other\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":5000,\"output_tokens\":5000}}}}}}\n",
                sid = sid_other,
                t1 = iso(t_utc_cross),
            ),
        )
        .unwrap();

        let harnesses = Harnesses::new(&claude_root, &codex_root);
        let shared = Shared::default();
        let wanted = vec![
            ("claude", sid_cur.to_string()),
            ("claude", sid_old.to_string()),
        ];

        // UTC+8（+480 分）先呼叫 report_in，再用同一個時區呼叫 team_report 驗證共用快取（不會重讀檔案）。
        let zone_east8 = Zone::Fixed(8 * 3600);
        let _ = report_in(zone_east8, &harnesses, 7, to, &shared);
        let cached_files_before = data(&shared).files.len();
        let parsed_bytes_before = shared.parsed_bytes();
        let rep8 = team_report(
            zone_east8,
            &harnesses,
            &wanted,
            from,
            to,
            BucketKind::Day,
            to,
            &shared,
        );
        assert_eq!(shared.parsed_bytes(), parsed_bytes_before);
        assert!(data(&shared).files.len() >= cached_files_before);
        assert_eq!(rep8.by_agent.len(), 1);
        let claude = &rep8.by_agent[0];
        assert_eq!(claude.agent, "claude");
        // 含現任與換過的舊會話，不含窗外與非團隊會話。
        assert_eq!(claude.input, 300);
        assert_eq!(claude.output, 130);
        assert_eq!(claude.cache, 20);
        assert!(claude.cost_partial, "含未收錄價格模型時應設 cost_partial");
        // 兩筆紀錄在 UTC+8 都落在次日那一桶（00:30 與 01:30）。
        let day8_start = bucket_start(zone_east8, t_utc_cross, BucketKind::Day);
        let b8 = claude.series.iter().find(|b| b.at == day8_start).unwrap();
        assert_eq!((b8.input, b8.output), (300, 130));

        // 切換到 UTC-5（-300 分），兩筆紀錄落在前一日那一桶（11:30 與 12:30），桶起點不同於 UTC+8。
        let zone_west5 = Zone::Fixed(-5 * 3600);
        let rep5 = team_report(
            zone_west5,
            &harnesses,
            &wanted,
            from,
            to,
            BucketKind::Day,
            to,
            &shared,
        );
        let day5_start = bucket_start(zone_west5, t_utc_cross, BucketKind::Day);
        assert_ne!(day8_start, day5_start);
        let b5 = rep5.by_agent[0]
            .series
            .iter()
            .find(|b| b.at == day5_start)
            .unwrap();
        assert_eq!((b5.input, b5.output), (300, 130));

        // 按小時分桶：兩筆紀錄相隔 1 小時，分別落入兩個相鄰小時桶。
        let rep_hour = team_report(
            zone_east8,
            &harnesses,
            &wanted,
            from,
            to,
            BucketKind::Hour,
            to,
            &shared,
        );
        let non_zero_hours: Vec<_> = rep_hour.by_agent[0]
            .series
            .iter()
            .filter(|b| b.input > 0)
            .collect();
        assert_eq!(non_zero_hours.len(), 2);
        assert_eq!(non_zero_hours[0].input, 100);
        assert_eq!(non_zero_hours[1].input, 200);
        assert_eq!(
            shared.parsed_bytes(),
            parsed_bytes_before,
            "跨時區切換至 UTC-5 再回到 UTC+8 不得重新讀取任何紀錄檔"
        );
    }

    #[test]
    fn max_parse_threads_caps_at_half_cores_between_one_and_four() {
        assert_eq!(max_parse_threads(0), 1);
        assert_eq!(max_parse_threads(1), 1);
        assert_eq!(max_parse_threads(2), 1);
        assert_eq!(max_parse_threads(3), 1);
        assert_eq!(max_parse_threads(4), 2);
        assert_eq!(max_parse_threads(5), 2);
        assert_eq!(max_parse_threads(6), 3);
        assert_eq!(max_parse_threads(7), 3);
        assert_eq!(max_parse_threads(8), 4);
        assert_eq!(max_parse_threads(12), 4);
        assert_eq!(max_parse_threads(32), 4);
    }

    #[test]
    fn dst_transitions_in_local_zone_match_iana_civil_dates_across_all_three_clis() {
        let dir = tempfile::tempdir().unwrap();
        let claude_root = dir.path().join("claude");
        let codex_root = dir.path().join("codex");
        let agy_root = dir.path().join("agy");
        let claude_proj = claude_root.join("projects").join("dst");
        let codex_day = codex_root.join("sessions/2026/03/08");
        let agy_sid = "1dbc9ca4-b808-4fb0-a8a1-bc4f9e41e596";
        let agy_logs = agy_root
            .join("brain")
            .join(agy_sid)
            .join(".system_generated/logs");
        fs::create_dir_all(&claude_proj).unwrap();
        fs::create_dir_all(&codex_day).unwrap();
        fs::create_dir_all(&agy_logs).unwrap();

        // America/New_York：
        // - 春季撥快（03-08 02:00 EST -> 03:00 EDT）：
        //   2026-03-08T04:30:00Z = 03-07 23:30 EST (-5)
        //   2026-03-08T05:30:00Z = 03-08 00:30 EST (-5)
        //   2026-03-09T04:30:00Z = 03-09 00:30 EDT (-4，因撥快提前 1 小時跨日)
        // - 秋季撥慢（11-01 02:00 EDT -> 01:00 EST）：
        //   2026-11-01T03:30:00Z = 10-31 23:30 EDT (-4)
        //   2026-11-01T04:30:00Z = 11-01 00:30 EDT (-4)
        //   2026-11-02T04:30:00Z = 11-01 23:30 EST (-5，因撥慢延後 1 小時尚未跨日)
        //   2026-11-02T05:30:00Z = 11-02 00:30 EST (-5)
        let spring_points = [
            ("2026-03-08T04:30:00Z", 10_u64),
            ("2026-03-08T05:30:00Z", 20),
            ("2026-03-09T04:30:00Z", 40),
        ];
        let fall_points = [
            ("2026-11-01T03:30:00Z", 100_u64),
            ("2026-11-01T04:30:00Z", 200),
            ("2026-11-02T04:30:00Z", 400),
            ("2026-11-02T05:30:00Z", 800),
        ];

        let claude_sid = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
        let codex_sid = "019a0000-1111-7222-8333-444455556666";
        let mut claude_buf = String::new();
        let mut codex_buf = format!(
            "{{\"timestamp\":\"2026-03-08T04:00:00Z\",\"type\":\"session_meta\",\"payload\":{{\"id\":\"{codex_sid}\",\"cwd\":\"/dst\"}}}}\n\
             {{\"timestamp\":\"2026-03-08T04:00:01Z\",\"type\":\"turn_context\",\"payload\":{{\"model\":\"gpt-5.4\",\"cwd\":\"/dst\"}}}}\n"
        );
        let mut agy_buf = String::new();
        let mut total_cum = 0_u64;
        for (idx, (ts, inp)) in spring_points.iter().chain(fall_points.iter()).enumerate() {
            claude_buf.push_str(&format!(
                "{{\"type\":\"assistant\",\"requestId\":\"r{idx}\",\"sessionId\":\"{claude_sid}\",\"timestamp\":\"{ts}\",\"message\":{{\"id\":\"m{idx}\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":{inp},\"output_tokens\":1}}}}}}\n"
            ));
            total_cum += inp;
            codex_buf.push_str(&format!(
                "{{\"timestamp\":\"{ts}\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"info\":{{\"last_token_usage\":{{\"input_tokens\":{inp},\"output_tokens\":1}},\"total_token_usage\":{{\"input_tokens\":{total_cum},\"output_tokens\":{o}}}}}}}}}\n",
                o = idx + 1
            ));
            agy_buf.push_str(&format!(
                "{}\n",
                serde_json::json!({
                    "step_index": idx + 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": ts,
                    "model": "gemini-4-neon-high",
                    "input_tokens": inp,
                    "output_tokens": 1,
                    "content": "ok"
                })
            ));
        }
        fs::write(claude_proj.join(format!("{claude_sid}.jsonl")), claude_buf).unwrap();
        fs::write(
            codex_day.join(format!("rollout-2026-03-08T00-00-00-{codex_sid}.jsonl")),
            codex_buf,
        )
        .unwrap();
        fs::write(agy_logs.join("transcript_full.jsonl"), agy_buf).unwrap();

        let ny = jiff::tz::TimeZone::get("America/New_York").unwrap();
        let ny_offset = |sec: i64| -> i64 {
            i64::from(
                ny.to_offset(jiff::Timestamp::from_second(sec).unwrap())
                    .seconds(),
            )
        };
        let harnesses = Harnesses::new(&claude_root, &codex_root).with_agy(&agy_root);
        let shared = Shared::default();
        let fall_now = crate::transcript::parse_timestamp("2026-11-02T12:00:00Z").unwrap();
        let guard = refreshed(
            &harnesses,
            300,
            fall_now,
            &shared,
            None,
            |_| false,
            |_| true,
        );
        let rep = aggregate(&guard, Zone::Local, 300, fall_now, ny_offset);

        for agent in ["claude", "codex", "agy"] {
            let map: HashMap<&str, u64> = rep
                .days
                .iter()
                .filter(|d| d.agent == agent)
                .map(|d| (d.date.as_str(), d.amount.tokens.input))
                .collect();
            assert_eq!(map.get("2026-03-07"), Some(&10), "{agent} spring eve");
            assert_eq!(map.get("2026-03-08"), Some(&20), "{agent} spring day");
            assert_eq!(
                map.get("2026-03-09"),
                Some(&40),
                "{agent} post-spring EDT midnight"
            );
            assert_eq!(map.get("2026-10-31"), Some(&100), "{agent} fall eve");
            assert_eq!(
                map.get("2026-11-01"),
                Some(&600),
                "{agent} 25-hour fall day (200 + 400)"
            );
            assert_eq!(
                map.get("2026-11-02"),
                Some(&800),
                "{agent} post-fall EST midnight"
            );
        }
    }
}
