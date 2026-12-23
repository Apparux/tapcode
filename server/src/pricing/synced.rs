//! 下載並驗證公開模型價格；僅在完整價格表落盤後切換使用中的費率。

use super::{Price, Rate};
use anyhow::{bail, Context, Result};
use serde::{
    de::{MapAccess, Visitor},
    Deserialize, Deserializer, Serialize,
};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap},
    path::{Path, PathBuf},
    sync::{Arc, OnceLock, RwLock},
    time::Duration,
};

/// 內置的價格表最後一次照官方價格頁核對的日期。
pub const BUILTIN_DATE: &str = "2026-11-26";

const MODELS_DEV: &str = "https://models.dev/api.json";
const LITELLM: &str =
    "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json";

/// 價格表最多讀這麼多（現在約 3.5 MB）。
const LIMIT: usize = 32 * 1024 * 1024;

/// 每百萬 token 的價格超過這個數的當成資料有誤，不收那一筆。
const HIGHEST: f64 = 100_000.0;

/// 同步來的一份價格。
#[derive(Debug, Clone, PartialEq)]
pub struct Table {
    /// 從哪個位址取得的。
    pub source: String,
    /// 什麼時候取得的（毫秒）。
    pub synced_at: u64,
    models: HashMap<String, Rate>,
}

impl Table {
    pub fn new(source: String, synced_at: u64, models: HashMap<String, Rate>) -> Self {
        Self {
            source,
            synced_at,
            models,
        }
    }

    pub fn len(&self) -> usize {
        self.models.len()
    }

    pub fn is_empty(&self) -> bool {
        self.models.is_empty()
    }

    /// 最長的相符前綴與它的價格：整個名稱，或一段一段去掉後面的日期、版本（`-`、`@`、`.`、`_` 隔開）。
    /// `model` 是已經整理過的名稱（小寫、沒有路由與後綴）。
    pub fn find(&self, model: &str) -> Option<(usize, Rate)> {
        let mut end = model.len();
        loop {
            if let Some(rate) = self.models.get(&model[..end]) {
                return Some((end, *rate));
            }
            end = model[..end].rfind(['-', '@', '.', '_'])?;
        }
    }
}

static CURRENT: RwLock<Option<Arc<Table>>> = RwLock::new(None);
static FILE: OnceLock<PathBuf> = OnceLock::new();

/// 現在用的那一份；沒同步過是 `None`。
pub(super) fn current() -> Option<Arc<Table>> {
    CURRENT.read().ok()?.clone()
}

fn replace(table: Option<Arc<Table>>) {
    if let Ok(mut current) = CURRENT.write() {
        *current = table;
    }
}

/// 後端啟動時：記下存檔的位置，讀回上次同步的那一份。存檔讀不懂的不用（照內置的價格）。
pub fn open(data_dir: &Path) {
    let file = FILE.get_or_init(|| data_dir.join("prices.json"));
    let settings_path = file.with_file_name("prices-settings.json");
    match std::fs::read(&settings_path) {
        Ok(bytes) => match serde_json::from_slice(&bytes) {
            Ok(settings) => POLICY.lock().unwrap().settings = settings,
            Err(_) => crate::log_warn!("价格设置格式有误，使用默认设置"),
        },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => crate::log_warn!("价格设置无法读取，使用默认设置"),
    };
    let Ok(text) = std::fs::read_to_string(file) else {
        return;
    };
    match decode(&text) {
        Ok(table) => replace(Some(Arc::new(table))),
        Err(error) => crate::log_warn!("同步的模型价格无法读取，改用内置价格：{error:#}"),
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
enum PriceSource {
    #[default]
    #[serde(rename = "models.dev")]
    ModelsDev,
    #[serde(rename = "litellm")]
    LiteLlm,
}
impl PriceSource {
    fn urls(self) -> [&'static str; 2] {
        match self {
            Self::ModelsDev => [MODELS_DEV, LITELLM],
            Self::LiteLlm => [LITELLM, MODELS_DEV],
        }
    }
}
#[derive(Clone, Copy, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Settings {
    auto_sync: bool,
    preferred_source: PriceSource,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            auto_sync: true,
            preferred_source: PriceSource::default(),
        }
    }
}
#[derive(Default)]
struct Policy {
    settings: Settings,
    // 下載不佔設定鎖；使用者還原或切換來源後，舊請求不得覆蓋新狀態。
    generation: u64,
    last_attempt: Option<std::time::Instant>,
}
static POLICY: std::sync::LazyLock<std::sync::Mutex<Policy>> =
    std::sync::LazyLock::new(Default::default);
static DOWNLOAD: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static WAKE: tokio::sync::Notify = tokio::sync::Notify::const_new();
fn custom_url() -> Option<String> {
    std::env::var("TAP_CODE_PRICES_URL").ok().filter(|s| {
        reqwest::Url::parse(s)
            .is_ok_and(|u| matches!(u.scheme(), "https" | "http") && u.host().is_some())
    })
}
fn host(url: &str) -> String {
    reqwest::Url::parse(url)
        .ok()
        .and_then(|u| u.host_str().map(str::to_owned))
        .unwrap_or_else(|| "未知来源".into())
}
pub fn source_label(url: &str) -> String {
    let h = host(url);
    if h == "models.dev" || url == "models.dev" {
        "models.dev".into()
    } else if h == "raw.githubusercontent.com" || url == "raw.githubusercontent.com" {
        "LiteLLM".into()
    } else {
        format!("自定义（{h}）")
    }
}
fn save_settings(settings: Settings) -> Result<()> {
    let path = FILE
        .get()
        .context("价格设置尚未初始化")?
        .with_file_name("prices-settings.json");
    write_atomic(&path, &serde_json::to_vec(&settings)?).context("价格设置保存失败")
}
fn status_for(settings: Settings) -> Value {
    let custom = custom_url();
    let mut value = json!({
        "synced": false,
        "builtinDate": BUILTIN_DATE,
        "source": source_label(custom.as_deref().unwrap_or(settings.preferred_source.urls()[0])),
        "customUrl": custom.is_some(),
        "autoSync": settings.auto_sync,
        "preferredSource": settings.preferred_source,
    });
    if let Some(t) = current() {
        value["synced"] = true.into();
        value["syncedAt"] = t.synced_at.into();
        value["count"] = t.len().into();
        value["from"] = source_label(&t.source).into();
    }
    value
}
pub fn status() -> Value {
    status_for(POLICY.lock().unwrap().settings)
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Patch {
    auto_sync: Option<bool>,
    preferred_source: Option<String>,
}
pub fn update(patch: Patch) -> Result<Value> {
    let mut p = POLICY.lock().unwrap();
    let mut next = p.settings;
    if let Some(source) = patch.preferred_source {
        next.preferred_source = match source.as_str() {
            "models.dev" => PriceSource::ModelsDev,
            "litellm" => PriceSource::LiteLlm,
            _ => bail!("不支持的价格来源"),
        };
    }
    if let Some(on) = patch.auto_sync {
        next.auto_sync = on;
    }
    save_settings(next)?;
    let enabled = next.auto_sync && !p.settings.auto_sync;
    if next.auto_sync != p.settings.auto_sync
        || next.preferred_source != p.settings.preferred_source
    {
        p.generation = p.generation.wrapping_add(1);
    }
    p.settings = next;
    if enabled {
        p.last_attempt = None;
        WAKE.notify_one();
    }
    Ok(status_for(next))
}
async fn fetch(urls: &[&str]) -> Result<Table> {
    for (i, url) in urls.iter().enumerate() {
        let result = async {
            let bytes = download(url).await?;
            tokio::task::spawn_blocking(move || convert(&bytes))
                .await
                .context("价格数据处理失败")?
        }
        .await;
        match result {
            Ok(models) => return Ok(Table::new(url.to_string(), crate::storage::now(), models)),
            Err(error) if i + 1 < urls.len() => crate::log_warn!(
                "价格来源 {} 无法使用，改用 {}：{error:#}",
                source_label(url),
                source_label(urls[i + 1])
            ),
            Err(error) => return Err(error),
        }
    }
    bail!("没有可用的价格来源")
}
const DAY: u64 = 86_400_000;
fn due(p: &Policy, now: u64, table: Option<&Table>, cooldown: Duration) -> bool {
    p.settings.auto_sync
        && table.is_none_or(|t| now.saturating_sub(t.synced_at) >= DAY)
        && p.last_attempt.is_none_or(|at| at.elapsed() >= cooldown)
}
async fn refresh(cooldown: Option<Duration>) -> Result<bool> {
    let _download = DOWNLOAD.lock().await;
    let (settings, generation) = {
        let mut p = POLICY.lock().unwrap();
        if let Some(cooldown) = cooldown {
            if !due(&p, crate::storage::now(), current().as_deref(), cooldown) {
                return Ok(false);
            }
            p.last_attempt = Some(std::time::Instant::now());
        }
        (p.settings, p.generation)
    };
    let custom = custom_url();
    let builtin = settings.preferred_source.urls();
    let table = match custom.as_deref() {
        Some(url) => fetch(&[url]).await?,
        None => fetch(&builtin).await?,
    };
    let p = POLICY.lock().unwrap();
    if p.generation != generation {
        if cooldown.is_some() {
            return Ok(false);
        }
        bail!("价格设置已更改，请重新同步");
    }
    if let Some(file) = FILE.get() {
        write_atomic(file, encode(&table).as_bytes()).context("模型价格保存失败")?;
    }
    crate::log_info!(
        "已同步模型价格：{} 个模型，来源 {}",
        table.len(),
        source_label(&table.source)
    );
    replace(Some(Arc::new(table)));
    Ok(true)
}
pub async fn sync() -> Result<Value> {
    refresh(None).await?;
    Ok(status())
}
pub fn reset() -> Result<Value> {
    let mut p = POLICY.lock().unwrap();
    let next = Settings {
        auto_sync: false,
        ..p.settings
    };
    if let Some(file) = FILE.get() {
        match std::fs::remove_file(file) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e).context("模型价格删除失败"),
        }
    }
    save_settings(next)?;
    p.settings = next;
    p.generation = p.generation.wrapping_add(1);
    crate::log_info!("模型价格已恢复为内置价格");
    replace(None);
    Ok(status_for(next))
}
pub fn spawn_auto_sync(state: Arc<crate::AppState>) {
    if std::env::var("TAP_CODE_PRICES_AUTO_SYNC").as_deref() == Ok("0") {
        return;
    }
    let delay = |key, default| {
        Duration::from_millis(
            std::env::var(key)
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(default)
                .max(1),
        )
    };
    let mut wait = delay("TAP_CODE_PRICES_AUTO_SYNC_DELAY_MS", 120000);
    let interval = delay("TAP_CODE_PRICES_AUTO_SYNC_INTERVAL_MS", 3600000);
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        loop {
            tokio::select! {_=shutdown.changed()=>break,_=WAKE.notified()=>{},_=tokio::time::sleep(wait)=>{}}
            wait = interval;
            let result = tokio::select! {_=shutdown.changed()=>break,r=refresh(Some(interval.min(Duration::from_secs(3600))))=>r};
            match result {
                Ok(true) => {
                    if let Err(error) = super::changed(&state).await {
                        crate::log_warn!("价格缓存更新失败：{error:#}");
                    }
                }
                Ok(false) => {}
                Err(error) => crate::log_warn!("自动更新模型价格失败：{error:#}"),
            }
        }
    });
}

fn allow_redirect(previous: &[reqwest::Url], next: &reqwest::Url) -> bool {
    previous.len() <= 5
        && matches!(next.scheme(), "http" | "https")
        && !previous
            .last()
            .is_some_and(|p| p.scheme() == "https" && next.scheme() == "http")
}
async fn download(url: &str) -> Result<Vec<u8>> {
    let client = crate::net_proxy::apply_env_proxy(
        reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if allow_redirect(attempt.previous(), attempt.url()) {
                    attempt.follow()
                } else {
                    attempt.error("价格来源重定向不受支持")
                }
            }))
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(60))
            .user_agent(concat!("Tap-Code/", env!("CARGO_PKG_VERSION"))),
    )
    .build()
    .context("建立网络连接失败")?;
    let mut response = client
        .get(url)
        .header("Accept", "application/json, text/plain, */*")
        .send()
        .await
        .map_err(|error| anyhow::anyhow!("无法连接 {}：{}", host(url), short(&error)))?;
    if !response.status().is_success() {
        bail!("{} 返回 {}", host(url), response.status().as_u16());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|error| anyhow::anyhow!("{} 的数据未能完整接收：{}", host(url), short(&error)))?
    {
        if bytes.len() + chunk.len() > LIMIT {
            bail!("价格数据超过 {} MB，未作更改", LIMIT / 1024 / 1024);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

/// reqwest 的錯誤只留最裡面那一層原因。
fn short(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        return "等待超时".into();
    }
    let mut source: &dyn std::error::Error = error;
    while let Some(next) = source.source() {
        source = next;
    }
    source.to_string()
}

fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let temporary = path.with_extension(format!("json.{}", std::process::id()));
    std::fs::write(&temporary, bytes)?;
    std::fs::rename(&temporary, path)
}

/// 每個 token 的價格換成每百萬 token（去掉浮點誤差：8e-06 不會變成 8.000000000000002）。
fn per_million(value: f64) -> f64 {
    (value * 1e12).round() / 1e6
}

/// LiteLLM 價格表裡一個模型的某一檔價格。`suffix` 空的是一般那一檔，`_above_272k_tokens` 這類是較高的
/// 一檔；較高一檔沒寫的項目照一般那一檔（`base`）乘上輸入價的倍數。一般那一檔沒寫快取價時：Anthropic
/// 的寫入 5 分鐘 1.25 倍、1 小時 2 倍、讀取 0.1 倍；OpenAI 不另收，照輸入價。
fn tier(entry: &Value, suffix: &str, anthropic: bool, base: Option<&Price>) -> Option<Price> {
    let get = |field: &str| {
        entry[format!("{field}{suffix}")]
            .as_f64()
            .map(per_million)
            .filter(|value| value.is_finite() && (0.0..=HIGHEST).contains(value))
    };
    let input = get("input_cost_per_token").filter(|value| *value > 0.0)?;
    let scaled = |pick: fn(&Price) -> f64| base.map(|base| pick(base) * input / base.input);
    let output = get("output_cost_per_token")
        .or_else(|| scaled(|base| base.output))
        .filter(|value| *value > 0.0)?;
    let cache_read = get("cache_read_input_token_cost")
        .or_else(|| scaled(|base| base.cache_read))
        .unwrap_or(if anthropic { input * 0.1 } else { input });
    let cache_write_5m = get("cache_creation_input_token_cost")
        .or_else(|| scaled(|base| base.cache_write_5m))
        .unwrap_or(if anthropic { input * 1.25 } else { input });
    let cache_write_1h = get("cache_creation_input_token_cost_above_1hr")
        .or_else(|| scaled(|base| base.cache_write_1h))
        .unwrap_or(if anthropic {
            input * 2.0
        } else {
            cache_write_5m
        });
    Some(Price {
        input,
        output,
        cache_read,
        cache_write_5m,
        cache_write_1h,
    })
}

/// 較高一檔的門檻：`input_cost_per_token_above_272k_tokens` 的 272000 與它的後綴。有好幾檔時取最低的
/// 那個門檻（費用只分兩檔算）。
fn threshold(entry: &Value) -> Option<(u64, String)> {
    entry
        .as_object()?
        .keys()
        .filter_map(|key| {
            let size = key
                .strip_prefix("input_cost_per_token_above_")?
                .strip_suffix("_tokens")?;
            let above = match size.strip_suffix('k') {
                Some(thousands) => thousands.parse::<u64>().ok()?.checked_mul(1_000)?,
                None => size.parse::<u64>().ok()?,
            };
            Some((above, format!("_above_{size}_tokens")))
        })
        .min()
}

/// 價格表裡的一筆是不是要收的模型價格：Anthropic、OpenAI、Google Gemini 自己的對話模型（名稱不帶
/// `bedrock/` 這類轉送的前綴；LiteLLM 對 Gemini 常寫 `gemini/<model>`），有輸入與輸出價。
fn entry_rate(name: &str, entry: &Value) -> Option<(String, Rate)> {
    let provider = entry["litellm_provider"].as_str()?;
    let (anthropic, clean) = match provider {
        "anthropic" if !name.contains('/') => (true, name),
        "openai" if !name.contains('/') => (false, name),
        "gemini" | "google" => {
            let trimmed = name.strip_prefix("gemini/").unwrap_or(name);
            if trimmed.contains('/') || trimmed.is_empty() {
                return None;
            }
            (false, trimmed)
        }
        _ => return None,
    };
    if !matches!(entry["mode"].as_str(), None | Some("chat" | "responses")) {
        return None;
    }
    let base = tier(entry, "", anthropic, None)?;
    let long = threshold(entry).and_then(|(above, suffix)| {
        tier(entry, &suffix, anthropic, Some(&base)).map(|price| (above, price))
    });
    Some((clean.to_ascii_lowercase(), Rate { base, long }))
}

fn dev_price(cost: &Value, anthropic: bool, base: Option<Price>) -> Option<Price> {
    let get = |key: &str| cost[key].as_f64().filter(|n| (0.0..=HIGHEST).contains(n));
    let input = get("input").filter(|n| *n > 0.0)?;
    let scaled = |f: fn(Price) -> f64| base.map(|p| f(p) * input / p.input);
    let output = get("output")
        .or_else(|| scaled(|p| p.output))
        .filter(|n| *n > 0.0 && *n <= HIGHEST)?;
    let cache_read = get("cache_read")
        .or_else(|| scaled(|p| p.cache_read))
        .unwrap_or(if anthropic { 0.1 * input } else { input });
    let cache_write_5m = get("cache_write")
        .or_else(|| scaled(|p| p.cache_write_5m))
        .unwrap_or(if anthropic { 1.25 * input } else { input });
    let cache_write_1h = get("cache_write_1h")
        .or_else(|| scaled(|p| p.cache_write_1h))
        .unwrap_or(if anthropic {
            2.0 * input
        } else {
            cache_write_5m
        });
    Some(Price {
        input,
        output,
        cache_read,
        cache_write_5m,
        cache_write_1h,
    })
}
fn provider_models(
    out: &mut HashMap<String, Rate>,
    provider: &str,
    entries: &serde_json::Map<String, Value>,
) {
    if !matches!(provider, "anthropic" | "openai" | "google") {
        return;
    }
    for (id, entry) in entries {
        let name = if provider == "google" {
            id.strip_prefix("gemini/").unwrap_or(id)
        } else {
            id
        };
        if name.is_empty()
            || name.contains('/')
            || entry.get("modalities").is_some_and(|m| {
                m.get("input")
                    .is_some_and(|v| !v.as_array().is_some_and(|a| a.iter().any(|v| v == "text")))
                    || !m["output"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|v| v == "text"))
            })
        {
            continue;
        }
        let cost = &entry["cost"];
        if let Some(base) = dev_price(cost, provider == "anthropic", None) {
            let long = cost["tiers"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|t| {
                    if t["tier"]["type"] != "context" {
                        return None;
                    }
                    let size = t["tier"]["size"].as_u64().filter(|s| *s > 0)?;
                    Some((size, dev_price(t, provider == "anthropic", Some(base))?))
                })
                .min_by_key(|(size, _)| *size)
                .or_else(|| {
                    dev_price(
                        &cost["context_over_200k"],
                        provider == "anthropic",
                        Some(base),
                    )
                    .map(|p| (200000, p))
                });
            let key = name.to_ascii_lowercase();
            if id == name || !out.contains_key(&key) {
                out.insert(key, Rate { base, long });
            }
        }
    }
}

/// 一筆一筆讀：整份價格表有幾千筆、幾 MB，不一次全部留在記憶體裡。
struct Entries(HashMap<String, Rate>);

impl<'de> Deserialize<'de> for Entries {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct Reader;
        impl<'de> Visitor<'de> for Reader {
            type Value = Entries;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("模型名称与价格对象")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Entries, A::Error> {
                let mut models = HashMap::new();
                while let Some(name) = map.next_key::<String>()? {
                    let entry: Value = map.next_value()?;
                    if let Some(entries) = entry["models"].as_object() {
                        provider_models(&mut models, &name, entries);
                        continue;
                    }
                    if let Some((key, rate)) = entry_rate(&name, &entry) {
                        // 裸名稱優先於帶 `gemini/` 前綴的別名，避免重複鍵蓋掉較精確的那筆。
                        if !name.contains('/') || !models.contains_key(&key) {
                            models.insert(key, rate);
                        }
                    }
                }
                Ok(Entries(models))
            }
        }
        deserializer.deserialize_map(Reader)
    }
}

/// LiteLLM 的價格表換成模型名稱對價格。沒有 Claude 或 GPT 的模型時當成格式有誤。
pub fn convert(bytes: &[u8]) -> Result<HashMap<String, Rate>> {
    let Entries(models) = serde_json::from_slice(bytes).context("价格数据格式有误")?;
    let has = |family: &str| models.keys().any(|name| name.starts_with(family));
    if !has("claude-") || !has("gpt-") {
        bail!("价格数据中未找到所需的模型价格，未作更改");
    }
    Ok(models)
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredPrice {
    input: f64,
    output: f64,
    cache_read: f64,
    cache_write_5m: f64,
    cache_write_1h: f64,
}

#[derive(Serialize, Deserialize)]
struct StoredLong {
    above: u64,
    #[serde(flatten)]
    price: StoredPrice,
}

#[derive(Serialize, Deserialize)]
struct StoredRate {
    #[serde(flatten)]
    base: StoredPrice,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    long: Option<StoredLong>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Stored {
    source: String,
    synced_at: u64,
    models: BTreeMap<String, StoredRate>,
}

impl From<&Price> for StoredPrice {
    fn from(price: &Price) -> Self {
        Self {
            input: price.input,
            output: price.output,
            cache_read: price.cache_read,
            cache_write_5m: price.cache_write_5m,
            cache_write_1h: price.cache_write_1h,
        }
    }
}

impl StoredPrice {
    /// 存檔可能被手動改過：有負數、不是數字的不收。
    fn price(&self) -> Option<Price> {
        let all = [
            self.input,
            self.output,
            self.cache_read,
            self.cache_write_5m,
            self.cache_write_1h,
        ];
        all.iter()
            .all(|value| value.is_finite() && *value >= 0.0)
            .then_some(Price {
                input: self.input,
                output: self.output,
                cache_read: self.cache_read,
                cache_write_5m: self.cache_write_5m,
                cache_write_1h: self.cache_write_1h,
            })
    }
}

/// 存檔的內容（模型照名稱排，每次同步的差異看得出來）。
fn encode(table: &Table) -> String {
    let stored = Stored {
        source: table.source.clone(),
        synced_at: table.synced_at,
        models: table
            .models
            .iter()
            .map(|(name, rate)| {
                let rate = StoredRate {
                    base: (&rate.base).into(),
                    long: rate.long.as_ref().map(|(above, price)| StoredLong {
                        above: *above,
                        price: price.into(),
                    }),
                };
                (name.clone(), rate)
            })
            .collect(),
    };
    serde_json::to_string_pretty(&stored).unwrap_or_default()
}

fn decode(text: &str) -> Result<Table> {
    let stored: Stored = serde_json::from_str(text).context("格式有误")?;
    let models: HashMap<String, Rate> = stored
        .models
        .into_iter()
        .filter_map(|(name, rate)| {
            let base = rate.base.price()?;
            let long = match rate.long {
                Some(long) => Some((long.above, long.price.price()?)),
                None => None,
            };
            Some((name.to_ascii_lowercase(), Rate { base, long }))
        })
        .collect();
    if models.is_empty() {
        bail!("没有可用的模型价格");
    }
    Ok(Table::new(stored.source, stored.synced_at, models))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 照 LiteLLM 價格表實際的欄位寫的一小份。
    const SAMPLE: &str = r#"{
        "sample_spec": {"input_cost_per_token": 0.0, "litellm_provider": "one of https://docs.litellm.ai/docs/providers", "mode": "chat"},
        "claude-fable-5-2": {"litellm_provider": "anthropic", "mode": "chat",
            "input_cost_per_token": 8e-06, "output_cost_per_token": 4e-05,
            "cache_read_input_token_cost": 2e-07, "cache_creation_input_token_cost": 1e-05,
            "cache_creation_input_token_cost_above_1hr": 1.6e-05, "input_cost_per_token_batches": 4e-06},
        "claude-haiku-5-5": {"litellm_provider": "anthropic", "mode": "chat",
            "input_cost_per_token": 1e-07, "output_cost_per_token": 5e-07,
            "cache_read_input_token_cost": 1e-08, "cache_creation_input_token_cost": 1.25e-07,
            "cache_creation_input_token_cost_above_1hr": 2e-07,
            "input_cost_per_token_above_100k_tokens": 5e-07, "output_cost_per_token_above_100k_tokens": 2.5e-06,
            "cache_read_input_token_cost_above_100k_tokens": 5e-08,
            "cache_creation_input_token_cost_above_100k_tokens": 6.25e-07,
            "cache_creation_input_token_cost_above_1hr_above_100k_tokens": 1e-06,
            "input_cost_per_token_above_100k_tokens_batches": 2.5e-07},
        "claude-plain-9": {"litellm_provider": "anthropic", "input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06},
        "gpt-5.5": {"litellm_provider": "openai", "mode": "chat",
            "input_cost_per_token": 5e-06, "output_cost_per_token": 3e-05, "cache_read_input_token_cost": 5e-07,
            "input_cost_per_token_above_272k_tokens": 1e-05, "output_cost_per_token_above_272k_tokens": 4.5e-05,
            "cache_read_input_token_cost_above_272k_tokens": 1e-06,
            "input_cost_per_token_above_272k_tokens_priority": 2.5e-05, "input_cost_per_token_flex": 2.5e-06},
        "gpt-5.5-pro": {"litellm_provider": "openai", "mode": "responses",
            "input_cost_per_token": 3e-05, "output_cost_per_token": 0.00018},
        "GPT-Upper": {"litellm_provider": "openai", "mode": "chat", "input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06},
        "bedrock/claude-fable-5-2": {"litellm_provider": "anthropic", "mode": "chat", "input_cost_per_token": 9e-06, "output_cost_per_token": 9e-05},
        "gemini/gemini-4-neon": {"litellm_provider": "gemini", "mode": "chat", "input_cost_per_token": 3e-06, "output_cost_per_token": 1.5e-05, "cache_read_input_token_cost": 1.5e-07},
        "gemini-9": {"litellm_provider": "vertex_ai", "mode": "chat", "input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06},
        "text-embedding-9": {"litellm_provider": "openai", "mode": "embedding", "input_cost_per_token": 1e-07, "output_cost_per_token": 0.0},
        "gpt-free": {"litellm_provider": "openai", "mode": "chat", "input_cost_per_token": 0.0, "output_cost_per_token": 0.0},
        "gpt-broken": {"litellm_provider": "openai", "mode": "chat", "input_cost_per_token": "1e-06", "output_cost_per_token": 2e-06},
        "gpt-absurd": {"litellm_provider": "openai", "mode": "chat", "input_cost_per_token": 5.0, "output_cost_per_token": 2e-06}
    }"#;

    #[test]
    fn models_dev_prices_are_per_million_and_only_first_party_text_models_count() {
        let cost = json!({"input":4,"output":12,"context_over_200k":{"input":8}});
        let data = json!({
            "anthropic":{"models":{"claude-test":{"cost":cost},"bad/name":{"cost":cost}}},
            "openai":{"models":{"gpt-test":{"cost":cost},"image":{"cost":cost,"modalities":{"output":["image"]}}}},
            "google":{"models":{
                "gemini-test":{"cost":{"input":2,"output":4,"cache_write":3}},
                "gemini/gemini-test":{"cost":cost},
                "audio-only":{"cost":cost,"modalities":{"input":["audio"],"output":["text"]}}
            }},
            "openrouter":{"models":{"claude-test":{"cost":{"input":999,"output":999}}}}
        });
        let m = convert(&serde_json::to_vec(&data).unwrap()).unwrap();
        assert_eq!(m.len(), 3);
        let r = m["claude-test"];
        assert_eq!(r.base.input, 4.);
        assert_eq!(r.base.cache_read, 0.4);
        assert_eq!(r.base.cache_write_5m, 5.);
        assert_eq!(r.long.unwrap().0, 200000);
        assert_eq!(r.long.unwrap().1.output, 24.);
        assert_eq!(r.long.unwrap().1.cache_write_1h, 16.);
        assert_eq!(m["gemini-test"].base.cache_write_1h, 3.);
        assert_eq!(m["gpt-test"].base.cache_read, 4.);
        assert_eq!(source_label(MODELS_DEV), "models.dev");
        assert_eq!(source_label(LITELLM), "LiteLLM");
        assert_eq!(source_label("raw.githubusercontent.com"), "LiteLLM");
        assert_eq!(
            source_label("https://mirror.example/prices"),
            "自定义（mirror.example）"
        );
    }
    #[test]
    fn auto_checks_require_a_day_and_respect_failure_cooldown() {
        let mut p = Policy::default();
        let t = table();
        assert!(!due(
            &p,
            t.synced_at + DAY - 1,
            Some(&t),
            Duration::from_secs(3600)
        ));
        assert!(due(
            &p,
            t.synced_at + DAY,
            Some(&t),
            Duration::from_secs(3600)
        ));
        p.last_attempt = Some(std::time::Instant::now());
        assert!(!due(&p, t.synced_at, None, Duration::from_secs(3600)));
    }
    #[tokio::test]
    async fn invalid_preferred_catalog_falls_back_to_valid_catalog() {
        let router = axum::Router::new()
            .route("/broken", axum::routing::get(|| async { "{}" }))
            .route("/valid", axum::routing::get(|| async { SAMPLE }));
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", l.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(l, router).await.unwrap() });
        let a = format!("{origin}/broken");
        let b = format!("{origin}/valid");
        assert_eq!(fetch(&[&a, &b]).await.unwrap().source, b);
        assert!(fetch(&[&a]).await.is_err());
        task.abort();
    }
    #[test]
    fn models_dev_uses_lowest_valid_context_tier_before_legacy_threshold() {
        for size in [100000, 272000] {
            let cost = json!({"input":1,"output":2,"tiers":[{"tier":{"type":"context","size":400000},"input":8},{"tier":{"type":"context","size":100},"input":0},{"tier":{"type":"other","size":50},"input":2},{"tier":{"type":"context","size":size},"input":3}],"context_over_200k":{"input":2}});
            let models = json!({"model":{"cost":cost}});
            let mut out = HashMap::new();
            provider_models(&mut out, "openai", models.as_object().unwrap());
            let (threshold, rate) = out["model"].long.unwrap();
            assert_eq!(threshold, size);
            assert_eq!(rate.output, 6.0);
        }
        assert_eq!(source_label("https://mirror.example:8888/BerriAI/litellm/main/model_prices_and_context_window.json"),"自定义（mirror.example）");
    }
    #[tokio::test]
    async fn redirects_follow_five_hops_keep_original_source_and_reject_downgrades() {
        use axum::{extract::Path, http::StatusCode, response::IntoResponse, routing::get};
        let router = axum::Router::new().route(
            "/{n}",
            get(|Path(n): Path<u8>| async move {
                if n == 0 {
                    SAMPLE.into_response()
                } else {
                    (StatusCode::FOUND, [("location", format!("/{}", n - 1))]).into_response()
                }
            }),
        );
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", l.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(l, router).await.unwrap() });
        let url = format!("{base}/5");
        assert_eq!(fetch(&[&url]).await.unwrap().source, url);
        assert!(download(&format!("{base}/6")).await.is_err());
        server.abort();
        let secure = reqwest::Url::parse("https://mirror.example").unwrap();
        let plain = reqwest::Url::parse("http://mirror.example").unwrap();
        assert!(!allow_redirect(std::slice::from_ref(&secure), &plain));
        assert!(allow_redirect(&[plain], &secure));
        assert!(!allow_redirect(
            &[secure],
            &reqwest::Url::parse("file:///tmp/prices").unwrap()
        ));
    }
    fn table() -> Table {
        Table::new(
            "https://example.test/prices.json".into(),
            1_794_300_000_000,
            convert(SAMPLE.as_bytes()).unwrap(),
        )
    }

    #[test]
    fn only_first_party_chat_models_with_prices_are_kept() {
        let table = table();
        let mut names: Vec<&str> = table.models.keys().map(String::as_str).collect();
        names.sort_unstable();
        // 帶路由的、別家的、不是對話的、沒有價格的、價格不是數字或大得離譜的都不收；名稱一律小寫。
        assert_eq!(
            names,
            [
                "claude-fable-5-2",
                "claude-haiku-5-5",
                "claude-plain-9",
                "gemini-4-neon",
                "gpt-5.5",
                "gpt-5.5-pro",
                "gpt-upper"
            ]
        );
    }

    #[test]
    fn prices_become_per_million_with_each_cache_price() {
        let table = table();
        let fable = table.find("claude-fable-5-2").unwrap().1;
        assert_eq!(
            fable.base,
            Price {
                input: 8.0,
                output: 40.0,
                cache_read: 0.2,
                cache_write_5m: 10.0,
                cache_write_1h: 16.0
            }
        );
        assert_eq!(fable.long, None);
        // 沒寫快取價的：Anthropic 照倍數，OpenAI 照輸入價。
        let plain = table.find("claude-plain-9").unwrap().1.base;
        assert_eq!(
            (plain.cache_read, plain.cache_write_5m, plain.cache_write_1h),
            (0.1, 1.25, 2.0)
        );
        let pro = table.find("gpt-5.5-pro").unwrap().1.base;
        assert_eq!(
            (
                pro.input,
                pro.output,
                pro.cache_read,
                pro.cache_write_5m,
                pro.cache_write_1h
            ),
            (30.0, 180.0, 30.0, 30.0, 30.0)
        );
    }

    #[test]
    fn the_higher_tier_keeps_its_threshold_and_fills_what_is_missing() {
        let table = table();
        let (above, long) = table.find("claude-haiku-5-5").unwrap().1.long.unwrap();
        assert_eq!(above, 100_000);
        assert_eq!(
            long,
            Price {
                input: 0.5,
                output: 2.5,
                cache_read: 0.05,
                cache_write_5m: 0.625,
                cache_write_1h: 1.0
            }
        );
        // 只看「_above_272k_tokens」結尾的那一組（不是 priority、flex、batches 的）；沒寫的快取寫入照
        // 一般那一檔乘上輸入價的倍數。
        let (above, long) = table.find("gpt-5.5").unwrap().1.long.unwrap();
        assert_eq!(above, 272_000);
        assert_eq!(
            long,
            Price {
                input: 10.0,
                output: 45.0,
                cache_read: 1.0,
                cache_write_5m: 10.0,
                cache_write_1h: 10.0
            }
        );
    }

    #[test]
    fn the_longest_matching_name_is_found() {
        let table = table();
        assert_eq!(table.find("gpt-5.5-pro").unwrap().0, "gpt-5.5-pro".len());
        // 後面接日期、版本的照前面那一段；不同的名稱不算。
        assert_eq!(table.find("gpt-5.5-2026-04-23").unwrap().0, "gpt-5.5".len());
        assert_eq!(
            table.find("claude-fable-5-2-20261109").unwrap().0,
            "claude-fable-5-2".len()
        );
        assert!(table.find("gpt-5.5x").is_none());
        assert!(table.find("gpt-5").is_none());
        assert!(table.find("").is_none());
    }

    #[test]
    fn a_table_without_the_expected_models_is_refused() {
        let error = convert(br#"{"gemini-9": {"litellm_provider": "vertex_ai"}}"#).unwrap_err();
        assert!(format!("{error:#}").contains("未找到"), "{error:#}");
        let error = convert(b"<html>not found</html>").unwrap_err();
        assert!(format!("{error:#}").contains("格式有误"), "{error:#}");
        let error = convert(b"[1, 2]").unwrap_err();
        assert!(format!("{error:#}").contains("格式有误"), "{error:#}");
    }

    #[test]
    fn the_saved_file_reads_back_the_same() {
        let table = table();
        let text = encode(&table);
        assert!(text.contains("\"cacheWrite5m\": 10.0"), "{text}");
        assert!(text.contains("\"syncedAt\": 1794300000000"), "{text}");
        assert_eq!(decode(&text).unwrap(), table);
        // 手動改壞的：那個模型不收，其餘照用；一個都不剩時整份不用。
        let broken = text.replacen("\"input\": 8.0", "\"input\": -1.0", 1);
        let read = decode(&broken).unwrap();
        assert!(read.find("claude-fable-5-2").is_none());
        assert!(read.find("gpt-5.5").is_some());
        assert!(decode(r#"{"source":"x","syncedAt":1,"models":{}}"#).is_err());
        assert!(decode("not json").is_err());
    }
}
