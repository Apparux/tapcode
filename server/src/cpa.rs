//! CLIProxyAPI（CPA）帳號池額度查詢服務。
//!
//! 每個 Agent 可選配置一組 CPA 服務地址與管理密鑰（密鑰僅存於加密設定表，不回傳前端）；
//! 查詢完全由使用者手動觸發（`?refresh=1`），不進行自動輪詢或隨頁面刷新查詢，
//! 且僅透過 CPA 原生管理與額度接口取得資料（不經 `api-call` 拼接上游供應商網址）：
//! - `/v8/management/credentials`（相容回退 `/v0/management/auth-files`）：讀取帳號狀態、冷卻時間與 CPA 被動記錄的 `quota.signals`／`model_quotas`；
//! - `/v8/management/plugins/{id}/quota`（相容 `/v0/management/plugins/{id}/quota`）：查詢已註冊外掛的即時額度；
//! - `/v0/management/quota/fetch`：查詢舊版宣告式 `quota_probe` 或外掛額度。
//!
//! 每次手動查詢成功後的快照會持久化至資料庫（重啟服務後仍保留）；未帶 `refresh=1` 的讀取僅回傳
//! 已保存的快照或未查詢狀態，絕不向 CPA 發起網路請求。

use crate::{
    resets::{ResetOutcome, Resets},
    storage::now,
    AppState,
};
use anyhow::{anyhow, bail, Result};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use base64::Engine;
use futures_util::stream::{self, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, Mutex},
    time::Duration,
};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const QUERY_CONCURRENCY: usize = 4;

const V8_CREDENTIALS: &str = "/v8/management/credentials";
const V0_CREDENTIALS: &str = "/v0/management/auth-files";
const V8_PLUGINS: &str = "/v8/management/plugins";
const V0_PLUGINS: &str = "/v0/management/plugins";
const V0_QUOTA_FETCH: &str = "/v0/management/quota/fetch";

/// 存在 `settings` 表的非機密配置（每個 Agent 一份）。
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct StoredConfig {
    pub enabled: bool,
    pub url: String,
    /// 可選供應商過濾（空字串表示顯示帳號池全部；可為 `codex`、`claude`、`antigravity`、`gemini-cli`）。
    #[serde(default)]
    pub provider: String,
}

/// 回傳給前端的配置視圖（絕不含管理密鑰明文）。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigView {
    pub enabled: bool,
    pub url: String,
    pub has_key: bool,
    pub provider: String,
    pub default_provider: String,
}

/// 前端提交的更新／測試草稿。
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigInput {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub url: String,
    /// 留空時：若原本已設密鑰則沿用原密鑰；傳入新字串時覆寫。
    #[serde(default)]
    pub management_key: Option<String>,
    #[serde(default)]
    pub provider: String,
}

fn default_true() -> bool {
    true
}

/// 單一額度時間窗（如 5 小時、每週、特定模型系列）。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct QuotaWindow {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remaining_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub used_percent: Option<f64>,
    /// 重置時刻（Unix 秒）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
    pub exhausted: bool,
    pub risk: String,
}

/// 帳號池內單一帳號的額度與健康狀態。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct AccountQuota {
    pub auth_index: String,
    pub label: String,
    pub provider: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub plan_type: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
    pub disabled: bool,
    pub unavailable: bool,
    pub risk: String,
    pub windows: Vec<QuotaWindow>,
    /// 預留欄位：若 CPA 原生接口回傳重置卡資料則原樣透傳。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_credits: Option<Resets>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 帳號池整體健康摘要。
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PoolSummary {
    pub total: usize,
    pub available: usize,
    pub warning: usize,
    pub exhausted: usize,
    pub disabled: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub min_remaining_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub avg_remaining_percent: Option<f64>,
    /// 帳號池內最近一次即將重置的時刻（Unix 秒）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_reset_at: Option<u64>,
}

/// 回傳給前端的帳號池完整額度快照。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PoolSnapshot {
    pub configured: bool,
    pub enabled: bool,
    pub provider: String,
    pub fetched_at: u64,
    #[serde(default)]
    pub cached: bool,
    pub summary: PoolSummary,
    pub accounts: Vec<AccountQuota>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 測試連線結果。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TestResult {
    pub ok: bool,
    pub total_accounts: usize,
    pub matched_accounts: usize,
    pub providers: BTreeMap<String, usize>,
    pub api_version: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 內部使用的憑證解析結構（僅依賴 CPA 原生管理接口回傳欄位）。
#[derive(Debug, Clone)]
struct RawAccount {
    auth_index: String,
    label: String,
    provider: String,
    plan_type: String,
    status: String,
    status_message: Option<String>,
    disabled: bool,
    unavailable: bool,
    quota_plugin_id: String,
    quota_provider: String,
    supports_quota: bool,
    has_quota_probe: bool,
    next_retry_after: Option<u64>,
    passive_windows: Vec<QuotaWindow>,
}

/// 記憶體中保存各 Agent 最近一次手動查詢的快照（資料庫持久化的快速鏡像，不設自動過期）。
#[derive(Default)]
pub struct Cpa {
    cache: Mutex<HashMap<String, PoolSnapshot>>,
}

impl Cpa {
    pub fn invalidate(&self, agent: &str) {
        if let Ok(mut guard) = self.cache.lock() {
            guard.remove(agent);
        }
    }

    fn cached(&self, agent: &str) -> Option<PoolSnapshot> {
        let guard = self.cache.lock().ok()?;
        guard.get(agent).cloned()
    }

    fn store_cache(&self, agent: &str, snap: PoolSnapshot) {
        if let Ok(mut guard) = self.cache.lock() {
            guard.insert(agent.to_string(), snap);
        }
    }
}

fn config_key(agent: &str) -> String {
    format!("agents.cpa.{agent}")
}

fn secret_key(agent: &str) -> String {
    format!("agents.cpa.key.{agent}")
}

fn snapshot_key(agent: &str) -> String {
    format!("agents.cpa.snapshot.{agent}")
}

/// 依 Agent ID 推測預設對應的 CPA 供應商名稱。
pub fn default_provider_for_agent(agent: &str) -> &'static str {
    match agent {
        "codex" => "codex",
        "claude" => "claude",
        "agy" => "antigravity",
        "gemini" => "gemini-cli",
        _ => "",
    }
}

/// 去除尾斜線與尾端 `/v1`，取得 CPA 服務根位址。
pub fn cpa_root(url: &str) -> String {
    let trimmed = url.trim().trim_end_matches('/');
    trimmed
        .strip_suffix("/v1")
        .unwrap_or(trimmed)
        .trim_end_matches('/')
        .to_string()
}

fn normalize_provider(raw: &str) -> String {
    let low = raw.trim().to_ascii_lowercase();
    match low.as_str() {
        "gemini" | "gemini-cli" | "geminicli" | "google" => "gemini-cli".into(),
        "agy" | "antigravity" => "antigravity".into(),
        "openai" | "chatgpt" | "codex" => "codex".into(),
        "anthropic" | "claude" | "claude-code" => "claude".into(),
        other => other.into(),
    }
}

fn valid_agent_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn read_stored_from(
    store: &crate::storage::Store,
    agent: &str,
) -> Result<(StoredConfig, Option<String>)> {
    let raw = store.setting(&config_key(agent))?;
    let cfg = match raw {
        Some(text) => serde_json::from_str::<StoredConfig>(&text).unwrap_or_default(),
        None => StoredConfig {
            enabled: false,
            url: String::new(),
            provider: default_provider_for_agent(agent).into(),
        },
    };
    let key = store
        .secret_setting(&secret_key(agent))?
        .filter(|s| !s.trim().is_empty());
    Ok((cfg, key))
}

fn read_stored(state: &AppState, agent: &str) -> Result<(StoredConfig, Option<String>)> {
    read_stored_from(&state.store, agent)
}

fn load_persisted_snapshot_from(
    store: &crate::storage::Store,
    cpa: &Cpa,
    agent: &str,
) -> Result<Option<PoolSnapshot>> {
    if let Some(mut snap) = cpa.cached(agent) {
        if snap.fetched_at > 0 {
            snap.cached = true;
            return Ok(Some(snap));
        }
    }
    let Some(raw) = store.setting(&snapshot_key(agent))? else {
        return Ok(None);
    };
    let Ok(mut snap) = serde_json::from_str::<PoolSnapshot>(&raw) else {
        return Ok(None);
    };
    if snap.fetched_at == 0 {
        return Ok(None);
    }
    snap.cached = true;
    cpa.store_cache(agent, snap.clone());
    Ok(Some(snap))
}

fn save_persisted_snapshot_to(
    store: &crate::storage::Store,
    cpa: &Cpa,
    agent: &str,
    snap: &PoolSnapshot,
) -> Result<()> {
    let mut stored = snap.clone();
    stored.cached = true;
    let encoded = serde_json::to_string(&stored)?;
    store.set_setting(&snapshot_key(agent), Some(&encoded))?;
    cpa.store_cache(agent, stored);
    Ok(())
}

fn clear_persisted_snapshot(state: &AppState, agent: &str) -> Result<()> {
    state.cpa.invalidate(agent);
    state.store.set_setting(&snapshot_key(agent), None)?;
    Ok(())
}

fn validate_url(url: &str) -> Result<String> {
    let root = cpa_root(url);
    if root.is_empty() {
        bail!("请输入 CPA 服务地址");
    }
    let parsed = reqwest::Url::parse(&root).map_err(|_| anyhow!("CPA 服务地址格式有误"))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        bail!("CPA 服务地址必须以 http:// 或 https:// 开头");
    }
    Ok(root)
}

fn http_client() -> Result<reqwest::Client> {
    Ok(
        crate::net_proxy::apply_env_proxy(reqwest::Client::builder().timeout(REQUEST_TIMEOUT))
            .build()?,
    )
}

#[derive(Deserialize)]
pub struct QuotaQuery {
    #[serde(default)]
    pub refresh: Option<u8>,
}

/// `GET /api/v1/agents/{id}/cpa`
pub async fn get_config(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<ConfigView>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    let (cfg, key) =
        read_stored(&state, &id).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(ConfigView {
        enabled: cfg.enabled,
        url: cfg.url,
        has_key: key.is_some(),
        provider: cfg.provider,
        default_provider: default_provider_for_agent(&id).into(),
    }))
}

/// `PUT /api/v1/agents/{id}/cpa`
pub async fn put_config(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(input): Json<ConfigInput>,
) -> Result<Json<ConfigView>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    let (prev, existing_key) =
        read_stored(&state, &id).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let trimmed_url = input.url.trim();
    if trimmed_url.is_empty() {
        state
            .store
            .set_setting(&config_key(&id), None)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        state
            .store
            .set_secret_setting(&secret_key(&id), None)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        clear_persisted_snapshot(&state, &id)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        return Ok(Json(ConfigView {
            enabled: false,
            url: String::new(),
            has_key: false,
            provider: default_provider_for_agent(&id).into(),
            default_provider: default_provider_for_agent(&id).into(),
        }));
    }
    let root = validate_url(trimmed_url).map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    let next_key = match input.management_key {
        Some(ref k) if !k.trim().is_empty() => Some(k.trim().to_string()),
        _ => existing_key,
    };
    if next_key.is_none() {
        return Err((StatusCode::BAD_REQUEST, "请输入管理密钥".into()));
    }
    let stored = StoredConfig {
        enabled: input.enabled,
        url: root.clone(),
        provider: if input.provider.trim().is_empty() {
            String::new()
        } else {
            normalize_provider(&input.provider)
        },
    };
    let encoded = serde_json::to_string(&stored)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    state
        .store
        .set_setting(&config_key(&id), Some(&encoded))
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if let Some(ref key) = next_key {
        state
            .store
            .set_secret_setting(&secret_key(&id), Some(key))
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    }
    // 服務位址、供應商篩選或啟用狀態變更時清除舊快照，避免展示過期或不相符的帳號池。
    if stored.url != prev.url || stored.provider != prev.provider || !stored.enabled {
        clear_persisted_snapshot(&state, &id)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    } else {
        state.cpa.invalidate(&id);
    }
    Ok(Json(ConfigView {
        enabled: stored.enabled,
        url: stored.url,
        has_key: true,
        provider: stored.provider,
        default_provider: default_provider_for_agent(&id).into(),
    }))
}

/// `DELETE /api/v1/agents/{id}/cpa`
pub async fn delete_config(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<StatusCode, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    state
        .store
        .set_setting(&config_key(&id), None)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    state
        .store
        .set_secret_setting(&secret_key(&id), None)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    clear_persisted_snapshot(&state, &id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /api/v1/agents/{id}/cpa/test`
pub async fn test_config(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(input): Json<ConfigInput>,
) -> Result<Json<TestResult>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    let (stored, existing_key) =
        read_stored(&state, &id).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let url = if input.url.trim().is_empty() {
        stored.url
    } else {
        input.url
    };
    let root = match validate_url(&url) {
        Ok(root) => root,
        Err(err) => {
            let msg = err.to_string();
            return Ok(Json(TestResult {
                ok: false,
                total_accounts: 0,
                matched_accounts: 0,
                providers: BTreeMap::new(),
                api_version: String::new(),
                message: msg.clone(),
                error: Some(msg),
            }));
        }
    };
    let key = match input.management_key {
        Some(ref k) if !k.trim().is_empty() => k.trim().to_string(),
        _ => existing_key.unwrap_or_default(),
    };
    if key.is_empty() {
        let msg = "请输入管理密钥".to_string();
        return Ok(Json(TestResult {
            ok: false,
            total_accounts: 0,
            matched_accounts: 0,
            providers: BTreeMap::new(),
            api_version: String::new(),
            message: msg.clone(),
            error: Some(msg),
        }));
    }
    let filter = if input.provider.trim().is_empty() {
        String::new()
    } else {
        normalize_provider(&input.provider)
    };
    let client = http_client().map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    match fetch_credentials(&client, &root, &key, now()).await {
        Ok((accounts, api_version)) => {
            let mut providers = BTreeMap::new();
            for acc in &accounts {
                *providers.entry(acc.provider.clone()).or_insert(0) += 1;
            }
            let matched = accounts
                .iter()
                .filter(|acc| filter.is_empty() || acc.provider == filter)
                .count();
            Ok(Json(TestResult {
                ok: true,
                total_accounts: accounts.len(),
                matched_accounts: matched,
                providers,
                api_version: api_version.into(),
                message: "连接成功".into(),
                error: None,
            }))
        }
        Err(err) => {
            let msg = err.to_string();
            Ok(Json(TestResult {
                ok: false,
                total_accounts: 0,
                matched_accounts: 0,
                providers: BTreeMap::new(),
                api_version: String::new(),
                message: msg.clone(),
                error: Some(msg),
            }))
        }
    }
}

#[derive(Deserialize)]
pub struct AccountResetsQuery {
    #[serde(rename = "authIndex")]
    pub auth_index: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UseAccountResetInput {
    pub auth_index: String,
    #[serde(default)]
    pub credit_id: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UseAccountResetOutput {
    pub outcome: ResetOutcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets: Option<Resets>,
    pub message: String,
}

/// `GET /api/v1/agents/{id}/cpa/resets?authIndex=...`
/// 不再經 CPA `api-call` 代發上游重置卡查詢；CPA 原生管理接口未提供上游重置卡清單。
pub async fn get_account_resets(
    Path(id): Path<String>,
    Query(query): Query<AccountResetsQuery>,
) -> Result<Json<Resets>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    if query.auth_index.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "缺少账号标识 (authIndex)".into()));
    }
    Err((
        StatusCode::NOT_IMPLEMENTED,
        "当前仅使用 CPA 原生额度接口，不支持查询上游重置卡".into(),
    ))
}

/// `POST /api/v1/agents/{id}/cpa/resets/use`
/// 不再經 CPA `api-call` 代發上游重置卡核銷；保留路由回應明確提示。
pub async fn use_account_reset(
    Path(id): Path<String>,
    Json(input): Json<UseAccountResetInput>,
) -> Result<Json<UseAccountResetOutput>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    if input.auth_index.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "缺少账号标识 (authIndex)".into()));
    }
    let _ = input.credit_id;
    Err((
        StatusCode::NOT_IMPLEMENTED,
        "当前仅使用 CPA 原生额度接口，不支持核销上游重置卡".into(),
    ))
}

async fn get_quota_inner(
    store: &crate::storage::Store,
    cpa: &Cpa,
    id: &str,
    force: bool,
) -> Result<PoolSnapshot, (StatusCode, String)> {
    let (cfg, key) = read_stored_from(store, id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let provider = if cfg.provider.trim().is_empty() {
        String::new()
    } else {
        normalize_provider(&cfg.provider)
    };
    let Some(key) = key.filter(|_| !cfg.url.trim().is_empty()) else {
        return Ok(PoolSnapshot {
            configured: false,
            enabled: false,
            provider,
            fetched_at: 0,
            cached: false,
            summary: PoolSummary::default(),
            accounts: Vec::new(),
            error: None,
        });
    };
    if !cfg.enabled {
        return Ok(PoolSnapshot {
            configured: true,
            enabled: false,
            provider,
            fetched_at: 0,
            cached: false,
            summary: PoolSummary::default(),
            accounts: Vec::new(),
            error: None,
        });
    }
    if !force {
        if let Some(mut persisted) = load_persisted_snapshot_from(store, cpa, id)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        {
            persisted.configured = true;
            persisted.enabled = true;
            persisted.provider = provider;
            persisted.cached = true;
            return Ok(persisted);
        }
        return Ok(PoolSnapshot {
            configured: true,
            enabled: true,
            provider,
            fetched_at: 0,
            cached: false,
            summary: PoolSummary::default(),
            accounts: Vec::new(),
            error: None,
        });
    }
    let now_ms = now();
    let root = cpa_root(&cfg.url);
    let client = http_client().map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let snap = query_pool(&client, &root, &key, &provider, now_ms).await;
    if snap.error.is_none() {
        if let Err(err) = save_persisted_snapshot_to(store, cpa, id, &snap) {
            crate::log_warn!("CPA ({id})：持久化额度快照失败：{err}");
        }
    }
    Ok(snap)
}

/// `GET /api/v1/agents/{id}/cpa/quota`
/// - 預設（`refresh=0` 或省略）：只讀取本地持久化的上次手動查詢快照，絕不請求 CPA。
/// - 手動觸發（`refresh=1`）：僅透過 CPA 原生管理／額度接口刷新，成功後持久化保存。
pub async fn get_quota(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Query(query): Query<QuotaQuery>,
) -> Result<Json<PoolSnapshot>, (StatusCode, String)> {
    if !valid_agent_id(&id) {
        return Err((StatusCode::BAD_REQUEST, "无效的 Agent 标识".into()));
    }
    let force = query.refresh.unwrap_or(0) != 0;
    let snap = get_quota_inner(&state.store, &state.cpa, &id, force).await?;
    Ok(Json(snap))
}

async fn query_pool(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    provider_filter: &str,
    now_ms: u64,
) -> PoolSnapshot {
    let filter = if provider_filter.trim().is_empty() {
        String::new()
    } else {
        normalize_provider(provider_filter)
    };
    let (raw_accounts, api_version) = match fetch_credentials(client, root, key, now_ms).await {
        Ok(res) => res,
        Err(err) => {
            return PoolSnapshot {
                configured: true,
                enabled: true,
                provider: filter,
                fetched_at: now_ms,
                cached: false,
                summary: PoolSummary::default(),
                accounts: Vec::new(),
                error: Some(err.to_string()),
            };
        }
    };
    let selected: Vec<RawAccount> = raw_accounts
        .into_iter()
        .filter(|acc| filter.is_empty() || acc.provider == filter)
        .collect();

    // 若 v8 憑證標示 supports_quota 但未直接帶出 quota_plugin_id，查一次 /v8/management/plugins 對應插件 ID。
    let need_plugin_lookup = api_version == "v8"
        && selected
            .iter()
            .any(|acc| acc.quota_plugin_id.is_empty() && acc.supports_quota);
    let plugin_map = if need_plugin_lookup {
        fetch_quota_plugin_map(client, root, key, api_version)
            .await
            .unwrap_or_default()
    } else {
        HashMap::new()
    };

    let plugin_map = Arc::new(plugin_map);
    let accounts: Vec<AccountQuota> = stream::iter(selected)
        .map(|acc| {
            let client = client.clone();
            let root = root.to_string();
            let key = key.to_string();
            let plugin_map = Arc::clone(&plugin_map);
            async move {
                query_account(&client, &root, &key, api_version, &plugin_map, acc, now_ms).await
            }
        })
        .buffer_unordered(QUERY_CONCURRENCY)
        .collect()
        .await;
    let mut accounts = accounts;
    accounts.sort_by(|a, b| {
        a.disabled
            .cmp(&b.disabled)
            .then_with(|| a.unavailable.cmp(&b.unavailable))
            .then_with(|| a.label.cmp(&b.label))
    });
    let summary = summarize_pool(&accounts, now_ms / 1000);
    PoolSnapshot {
        configured: true,
        enabled: true,
        provider: filter,
        fetched_at: now_ms,
        cached: false,
        summary,
        accounts,
        error: None,
    }
}

async fn management_get(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    path: &str,
) -> Result<(u16, Value)> {
    let url = format!("{root}{path}");
    let resp = client
        .get(&url)
        .header("accept", "application/json")
        .header("authorization", format!("Bearer {key}"))
        .send()
        .await
        .map_err(|e| anyhow!("无法连接 CPA 服务：{e}"))?;
    let status = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap_or_default();
    let body = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
    Ok((status, body))
}

async fn management_get_url(
    client: &reqwest::Client,
    url: reqwest::Url,
    key: &str,
) -> Result<(u16, Value)> {
    let resp = client
        .get(url)
        .header("accept", "application/json")
        .header("authorization", format!("Bearer {key}"))
        .send()
        .await
        .map_err(|e| anyhow!("无法连接 CPA 服务：{e}"))?;
    let status = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap_or_default();
    let body = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
    Ok((status, body))
}

async fn management_post(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    path: &str,
    payload: &Value,
) -> Result<(u16, Value)> {
    let url = format!("{root}{path}");
    let body_str = serde_json::to_string(payload)?;
    let resp = client
        .post(&url)
        .header("accept", "application/json")
        .header("content-type", "application/json")
        .header("authorization", format!("Bearer {key}"))
        .body(body_str)
        .send()
        .await
        .map_err(|e| anyhow!("无法连接 CPA 服务：{e}"))?;
    let status = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap_or_default();
    let body = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
    Ok((status, body))
}

async fn fetch_credentials(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    now_ms: u64,
) -> Result<(Vec<RawAccount>, &'static str)> {
    let (status, body) = management_get(client, root, key, V8_CREDENTIALS).await?;
    if (200..300).contains(&status) {
        return Ok((parse_credentials_body(&body, now_ms), "v8"));
    }
    if status == 401 || status == 403 {
        bail!("管理密钥认证失败（HTTP {status}）");
    }
    if status == 404 {
        let (v0_status, v0_body) = management_get(client, root, key, V0_CREDENTIALS).await?;
        if (200..300).contains(&v0_status) {
            return Ok((parse_credentials_body(&v0_body, now_ms), "v0"));
        }
        if v0_status == 401 || v0_status == 403 {
            bail!("管理密钥认证失败（HTTP {v0_status}）");
        }
        bail!("CPA 管理接口返回 HTTP {v0_status}");
    }
    bail!("CPA 管理接口返回 HTTP {status}");
}

async fn fetch_quota_plugin_map(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    api_version: &str,
) -> Result<HashMap<String, String>> {
    let path = if api_version == "v8" {
        V8_PLUGINS
    } else {
        V0_PLUGINS
    };
    let (status, body) = management_get(client, root, key, path).await?;
    if !(200..300).contains(&status) {
        return Ok(HashMap::new());
    }
    Ok(parse_quota_plugin_map(&body))
}

/// 解析 `/v8/management/plugins` 清單，建立 `provider -> plugin_id` 對應表。
fn parse_quota_plugin_map(body: &Value) -> HashMap<String, String> {
    let list = body["plugins"]
        .as_array()
        .or_else(|| body["data"].as_array())
        .or_else(|| body["items"].as_array())
        .or_else(|| body.as_array());
    let Some(items) = list else {
        return HashMap::new();
    };
    let mut map = HashMap::new();
    for entry in items {
        let supports = entry["supports_quota"]
            .as_bool()
            .or_else(|| entry["supportsQuota"].as_bool())
            .unwrap_or(false);
        let registered = entry["registered"].as_bool().unwrap_or(true);
        let enabled = entry["effective_enabled"]
            .as_bool()
            .or_else(|| entry["effectiveEnabled"].as_bool())
            .or_else(|| entry["enabled"].as_bool())
            .unwrap_or(true);
        if !supports || !registered || !enabled {
            continue;
        }
        let Some(id) = first_str(entry, &["id", "plugin_id", "pluginId"]) else {
            continue;
        };
        let mut keys = Vec::new();
        if let Some(qp) = first_str(entry, &["quota_provider", "quotaProvider"]) {
            keys.push(qp.to_string());
        }
        keys.push(id.to_string());
        if let Some(op) = first_str(entry, &["oauth_provider", "oauthProvider"]) {
            keys.push(op.to_string());
        }
        for arr_key in ["oauth_providers", "oauthProviders"] {
            if let Some(arr) = entry[arr_key].as_array() {
                for item in arr {
                    if let Some(s) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        keys.push(s.to_string());
                    }
                }
            }
        }
        for raw_key in keys {
            let low = raw_key.trim().to_ascii_lowercase();
            let norm = normalize_provider(&raw_key);
            map.entry(low).or_insert_with(|| id.to_string());
            map.entry(norm).or_insert_with(|| id.to_string());
        }
    }
    map
}

fn resolve_plugin_id(acc: &RawAccount, plugin_map: &HashMap<String, String>) -> Option<String> {
    if !acc.quota_plugin_id.is_empty() {
        return Some(acc.quota_plugin_id.clone());
    }
    if !acc.supports_quota || plugin_map.is_empty() {
        return None;
    }
    if !acc.quota_provider.is_empty() {
        let low = acc.quota_provider.trim().to_ascii_lowercase();
        let norm = normalize_provider(&acc.quota_provider);
        if let Some(id) = plugin_map.get(&low).or_else(|| plugin_map.get(&norm)) {
            return Some(id.clone());
        }
    }
    let low = acc.provider.trim().to_ascii_lowercase();
    let norm = normalize_provider(&acc.provider);
    plugin_map
        .get(&low)
        .or_else(|| plugin_map.get(&norm))
        .cloned()
}

async fn query_account(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    api_version: &str,
    plugin_map: &HashMap<String, String>,
    acc: RawAccount,
    now_ms: u64,
) -> AccountQuota {
    let mut windows = Vec::new();
    let mut plan_type = acc.plan_type.clone();
    let mut query_error: Option<String> = None;
    let now_secs = now_ms / 1000;

    // 僅呼叫 CPA 原生額度接口：外掛額度端點或宣告式 quota/fetch；其餘帳號直接使用 CPA 憑證自帶的被動額度訊號。
    let fetched = if let Some(plugin_id) = resolve_plugin_id(&acc, plugin_map) {
        query_plugin_quota(client, root, key, api_version, &plugin_id, &acc.auth_index).await
    } else if acc.supports_quota || acc.has_quota_probe {
        query_credential_quota_fetch(client, root, key, &acc).await
    } else {
        Ok((Vec::new(), None))
    };

    match fetched {
        Ok((live_windows, detected_plan)) => {
            if !live_windows.is_empty() {
                windows = live_windows;
            }
            if plan_type.is_empty() {
                if let Some(p) = detected_plan {
                    plan_type = p;
                }
            }
        }
        Err(err) => {
            let has_status_note = acc
                .status_message
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty());
            if !(acc.disabled && has_status_note) {
                let text = err.to_string();
                if !text.trim().is_empty() {
                    query_error = Some(text.chars().take(180).collect());
                }
            }
        }
    }

    if windows.is_empty() && !acc.passive_windows.is_empty() {
        windows = acc.passive_windows;
        query_error = None;
    }

    let status_preview =
        derive_account_status(&acc.status, acc.disabled, acc.unavailable, &windows);
    // 若 CPA 標示帳號處於冷卻／受限且提供了 next_retry_after，補出冷卻恢復時間供摘要倒數顯示。
    if windows.is_empty() {
        if let Some(retry_at) = acc.next_retry_after.filter(|&ts| ts > now_secs) {
            if acc.unavailable
                || matches!(status_preview.as_str(), "cooldown" | "exhausted" | "error")
            {
                windows.push(make_window(
                    "cooldown",
                    "冷却中",
                    Some(0.0),
                    Some(retry_at),
                    true,
                ));
            }
        }
    }

    let risk = windows_risk(&windows);
    let status = derive_account_status(&acc.status, acc.disabled, acc.unavailable, &windows);
    AccountQuota {
        auth_index: acc.auth_index,
        label: acc.label,
        provider: acc.provider,
        plan_type,
        status,
        status_message: acc.status_message,
        disabled: acc.disabled,
        unavailable: acc.unavailable,
        risk,
        windows,
        reset_credits: None,
        error: query_error,
    }
}

fn build_plugin_quota_url(
    root: &str,
    api_version: &str,
    plugin_id: &str,
    auth_index: &str,
) -> Result<reqwest::Url> {
    let base = if api_version == "v8" {
        V8_PLUGINS
    } else {
        V0_PLUGINS
    };
    let mut url = reqwest::Url::parse(&format!("{root}{base}"))?;
    {
        let mut segs = url
            .path_segments_mut()
            .map_err(|_| anyhow!("CPA 服务地址格式有误"))?;
        segs.push(plugin_id);
        segs.push("quota");
    }
    url.query_pairs_mut().append_pair("auth_index", auth_index);
    Ok(url)
}

async fn query_plugin_quota(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    api_version: &str,
    plugin_id: &str,
    auth_index: &str,
) -> Result<(Vec<QuotaWindow>, Option<String>)> {
    let url = build_plugin_quota_url(root, api_version, plugin_id, auth_index)?;
    let (status, body) = management_get_url(client, url, key).await?;
    if status == 404 || status == 501 {
        return Ok((Vec::new(), None));
    }
    if !(200..300).contains(&status) {
        let detail = first_str(&body, &["error", "message"]).unwrap_or("");
        if !detail.is_empty() {
            bail!("{detail}");
        }
        bail!("plugin quota HTTP {status}");
    }
    Ok(parse_quota_fetch_response(&body))
}

async fn query_credential_quota_fetch(
    client: &reqwest::Client,
    root: &str,
    key: &str,
    acc: &RawAccount,
) -> Result<(Vec<QuotaWindow>, Option<String>)> {
    let payload = json!({
        "auth_index": acc.auth_index,
        "provider": acc.provider,
    });
    let (status, body) = management_post(client, root, key, V0_QUOTA_FETCH, &payload).await?;
    // 僅提供 v8 管理接口且未安裝對應額度外掛／probe 時，靜默回退至憑證被動訊號。
    if status == 404 || status == 501 {
        return Ok((Vec::new(), None));
    }
    if !(200..300).contains(&status) {
        let detail = first_str(&body, &["error", "message"]).unwrap_or("");
        if !detail.is_empty() {
            bail!("{detail}");
        }
        bail!("quota fetch HTTP {status}");
    }
    Ok(parse_quota_fetch_response(&body))
}

fn parse_quota_fetch_response(body: &Value) -> (Vec<QuotaWindow>, Option<String>) {
    let plan = body["subscription"]["plan"]
        .as_str()
        .or_else(|| body["subscription"]["tierName"].as_str())
        .or_else(|| body["subscription"]["tier_name"].as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    let mut windows = normalize_plugin_windows(body);
    if windows.is_empty() {
        windows = normalize_plugin_summary_windows(body);
    }
    (windows, plan)
}

// ── 資料正規化與聚合 ─────────────────────────────────────────────────────────────

fn clamp_percent(v: f64) -> f64 {
    (v.clamp(0.0, 100.0) * 10.0).round() / 10.0
}

fn risk_for(remaining: Option<f64>, exhausted: bool) -> String {
    if exhausted || remaining.is_some_and(|p| p <= 5.0) {
        "critical".into()
    } else if remaining.is_none() {
        "unknown".into()
    } else if remaining.is_some_and(|p| p <= 20.0) {
        "warning".into()
    } else {
        "normal".into()
    }
}

fn windows_risk(windows: &[QuotaWindow]) -> String {
    if windows.iter().any(|w| w.risk == "critical") {
        "critical".into()
    } else if windows.iter().any(|w| w.risk == "warning") {
        "warning".into()
    } else if windows.iter().any(|w| w.risk == "normal") {
        "normal".into()
    } else {
        "unknown".into()
    }
}

fn derive_account_status(
    raw_status: &str,
    disabled: bool,
    unavailable: bool,
    windows: &[QuotaWindow],
) -> String {
    if disabled {
        return "disabled".into();
    }
    if unavailable {
        return "unavailable".into();
    }
    let low = raw_status.trim().to_ascii_lowercase();
    if low.contains("cool") || low.contains("limit") || low.contains("exhaust") {
        return "cooldown".into();
    }
    if !windows.is_empty() && windows.iter().all(|w| w.exhausted) {
        return "exhausted".into();
    }
    if !windows.is_empty() || low == "active" || low == "ok" || low == "ready" || low.is_empty() {
        return "ok".into();
    }
    low
}

fn num_val(v: &Value) -> Option<f64> {
    v.as_f64()
        .or_else(|| {
            v.as_str().and_then(|s| {
                let trimmed = s.trim().trim_end_matches('%').trim();
                trimmed.parse::<f64>().ok()
            })
        })
        .filter(|n| n.is_finite())
}

fn bool_signal(v: &Value) -> bool {
    v.as_bool().unwrap_or_else(|| {
        v.as_str()
            .map(|s| matches!(s.trim().to_ascii_lowercase().as_str(), "true" | "1" | "yes"))
            .unwrap_or(false)
    })
}

fn first_str<'a>(obj: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|k| obj.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .find(|s| !s.is_empty())
}

fn nested_str<'a>(obj: &'a Value, keys: &[&str]) -> Option<&'a str> {
    first_str(obj, keys)
        .or_else(|| first_str(&obj["metadata"], keys))
        .or_else(|| first_str(&obj["attributes"], keys))
}

fn parse_reset_secs(v: &Value, now_secs: u64) -> Option<u64> {
    if let Some(n) = num_val(v) {
        if n <= 0.0 {
            return None;
        }
        // 超過 1e12 視為毫秒，超過 1e9 視為 Unix 秒，否則視為相對秒數。
        return Some(if n >= 1e12 {
            (n / 1000.0).round() as u64
        } else if n >= 1e9 {
            n.round() as u64
        } else if now_secs > 0 {
            now_secs.saturating_add(n.round() as u64)
        } else {
            return None;
        });
    }
    let text = v.as_str()?.trim();
    if text.is_empty() {
        return None;
    }
    if let Ok(n) = text.parse::<f64>() {
        if n > 0.0 {
            return Some(if n >= 1e12 {
                (n / 1000.0).round() as u64
            } else if n >= 1e9 {
                n.round() as u64
            } else if now_secs > 0 {
                now_secs.saturating_add(n.round() as u64)
            } else {
                return None;
            });
        }
    }
    if let Ok(ts) = text.parse::<jiff::Timestamp>() {
        let secs = ts.as_second();
        if secs > 0 {
            return Some(secs as u64);
        }
    }
    // 容錯無時區尾碼或以空白分隔的 ISO 8601 時間（如 YYYY-MM-DDTHH:MM:SS 或以空白分隔的日期與時間）。
    let normalized = text.replace(' ', "T");
    let with_z = if normalized.ends_with('Z')
        || normalized.ends_with('z')
        || normalized
            .rsplit_once(['+', '-'])
            .is_some_and(|(head, _)| head.contains('T'))
    {
        normalized
    } else {
        format!("{normalized}Z")
    };
    if let Ok(ts) = with_z.parse::<jiff::Timestamp>() {
        let secs = ts.as_second();
        if secs > 0 {
            return Some(secs as u64);
        }
    }
    None
}

fn parse_jwt_payload(token: &str) -> Option<Value> {
    let trimmed = token.trim();
    if trimmed.starts_with('{') {
        return serde_json::from_str(trimmed).ok();
    }
    let payload = trimmed.split('.').nth(1)?;
    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload)
        .or_else(|_| base64::engine::general_purpose::STANDARD.decode(payload))
        .ok()?;
    serde_json::from_slice(&decoded).ok()
}

fn first_id_str(obj: &Value, keys: &[&str]) -> Option<String> {
    for key in keys {
        let Some(val) = obj.get(*key) else {
            continue;
        };
        if let Some(s) = val.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            return Some(s.to_string());
        }
        if let Some(n) = val.as_u64() {
            return Some(n.to_string());
        }
        if let Some(n) = val.as_i64() {
            return Some(n.to_string());
        }
    }
    None
}

fn extract_id_token_claims(entry: &Value) -> Option<Value> {
    let containers = [
        entry,
        &entry["metadata"],
        &entry["attributes"],
        &entry["auth_data"],
        &entry["tokens"],
    ];
    for box_val in containers {
        for key in ["id_token", "idToken"] {
            let Some(val) = box_val.get(key) else {
                continue;
            };
            if val.is_object() {
                return Some(val.clone());
            }
            if let Some(s) = val.as_str() {
                if let Some(parsed) = parse_jwt_payload(s) {
                    return Some(parsed);
                }
            }
        }
    }
    None
}

fn extract_signal_object<'a>(entry: &'a Value) -> Option<&'a Value> {
    // 優先讀取 CLIProxyAPI 標準欄位 `entry["quota"]["signals"]`，再相容舊欄位名。
    let candidates = [
        entry.get("quota").and_then(|q| q.get("signals")),
        entry.get("quota_signals"),
        entry.get("quotaSignals"),
        entry.get("metadata").and_then(|m| m.get("quota_signals")),
        entry.get("attributes").and_then(|a| a.get("quota_signals")),
    ];
    candidates
        .into_iter()
        .flatten()
        .find(|v| v.as_object().is_some_and(|m| !m.is_empty()))
}

fn extract_model_quota_signals<'a>(entry: &'a Value) -> Option<&'a Value> {
    let models = entry
        .get("model_quotas")
        .or_else(|| entry.get("modelQuotas"))
        .and_then(Value::as_object)?;
    let mut best: Option<(u64, &Value)> = None;
    for obs in models.values() {
        let Some(signals) = obs
            .get("signals")
            .filter(|v| v.as_object().is_some_and(|m| !m.is_empty()))
        else {
            continue;
        };
        let ts = obs
            .get("observed_at")
            .or_else(|| obs.get("observedAt"))
            .and_then(|v| parse_reset_secs(v, 0))
            .unwrap_or(0);
        if best.is_none_or(|(cur_ts, _)| ts >= cur_ts) {
            best = Some((ts, signals));
        }
    }
    best.map(|(_, s)| s)
}

fn signal_str<'a>(signals: Option<&'a Value>, target_lower: &str) -> Option<&'a str> {
    let obj = signals?.as_object()?;
    for (k, v) in obj {
        if k.eq_ignore_ascii_case(target_lower) {
            if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                return Some(s);
            }
        }
    }
    None
}

fn parse_credentials_body(body: &Value, now_ms: u64) -> Vec<RawAccount> {
    let list = body["files"]
        .as_array()
        .or_else(|| body["credentials"].as_array())
        .or_else(|| body["data"].as_array())
        .or_else(|| body["items"].as_array())
        .or_else(|| body["accounts"].as_array())
        .or_else(|| body.as_array());
    let Some(items) = list else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|entry| parse_credential(entry, now_ms / 1000))
        .collect()
}

fn parse_credential(entry: &Value, now_secs: u64) -> Option<RawAccount> {
    let auth_index = first_id_str(
        entry,
        &["auth_index", "auth-index", "authIndex", "id", "name"],
    )?;
    let provider_raw = first_str(entry, &["provider", "type", "vendor"]).unwrap_or("unknown");
    let provider = normalize_provider(provider_raw);
    let label = first_str(entry, &["label", "email", "account", "name", "prefix"])
        .unwrap_or(&auth_index)
        .chars()
        .take(120)
        .collect::<String>();
    let jwt = extract_id_token_claims(entry);

    let signals = extract_signal_object(entry).or_else(|| extract_model_quota_signals(entry));
    let mut passive_windows = parse_passive_signals(&provider, signals, now_secs);
    if passive_windows.is_empty() {
        if let Some(quota_obj) = entry.get("quota").filter(|v| v.is_object()) {
            passive_windows = normalize_plugin_windows(quota_obj);
        }
    }

    let plan_type = nested_str(entry, &["plan_type", "planType"])
        .map(String::from)
        .or_else(|| signal_str(signals, "x-codex-plan-type").map(String::from))
        .or_else(|| {
            jwt.as_ref().and_then(|claims| {
                first_str(claims, &["plan_type", "planType", "chatgpt_plan_type"])
                    .or_else(|| {
                        first_str(
                            &claims["https://api.openai.com/auth"],
                            &["chatgpt_plan_type", "plan_type"],
                        )
                    })
                    .map(String::from)
            })
        })
        .or_else(|| {
            first_str(
                entry,
                &["rate_limit_tier", "rateLimitTier", "organization_type"],
            )
            .map(String::from)
        })
        .unwrap_or_default();

    let quota_plugin_id = nested_str(entry, &["quota_plugin_id", "quotaPluginId"])
        .unwrap_or_default()
        .to_string();
    let quota_provider = nested_str(entry, &["quota_provider", "quotaProvider"])
        .unwrap_or_default()
        .to_string();
    let supports_quota = entry["supports_quota"]
        .as_bool()
        .or_else(|| entry["supportsQuota"].as_bool())
        .unwrap_or(false);
    let has_quota_probe = entry.get("quota_probe").is_some_and(Value::is_object)
        || entry["metadata"]
            .get("quota_probe")
            .is_some_and(Value::is_object);

    let disabled = entry["disabled"].as_bool().unwrap_or(false);
    let unavailable = entry["unavailable"].as_bool().unwrap_or(false);
    let status = first_str(entry, &["status"])
        .unwrap_or_default()
        .to_string();
    let status_message = first_str(entry, &["status_message", "statusMessage"])
        .map(|s| s.chars().take(160).collect());
    let next_retry_after = entry
        .get("next_retry_after")
        .or_else(|| entry.get("nextRetryAfter"))
        .and_then(|v| parse_reset_secs(v, now_secs));

    Some(RawAccount {
        auth_index,
        label,
        provider,
        plan_type,
        status,
        status_message,
        disabled,
        unavailable,
        quota_plugin_id,
        quota_provider,
        supports_quota,
        has_quota_probe,
        next_retry_after,
        passive_windows,
    })
}

fn make_window(
    id: impl Into<String>,
    label: impl Into<String>,
    remaining: Option<f64>,
    resets_at: Option<u64>,
    explicit_exhausted: bool,
) -> QuotaWindow {
    let remaining_percent = remaining.map(clamp_percent);
    let used_percent = remaining_percent.map(|r| clamp_percent(100.0 - r));
    let exhausted = explicit_exhausted || remaining_percent.is_some_and(|r| r <= 0.0);
    let risk = risk_for(remaining_percent, exhausted);
    QuotaWindow {
        id: id.into(),
        label: label.into(),
        remaining_percent,
        used_percent,
        resets_at,
        exhausted,
        risk,
    }
}

/// 解析 CPA 插件額度回應（`groups[*].buckets[*]`）。
pub fn normalize_plugin_windows(payload: &Value) -> Vec<QuotaWindow> {
    let Some(groups) = payload["groups"].as_array() else {
        return Vec::new();
    };
    let mut windows = Vec::new();
    for group in groups {
        let group_label =
            first_str(group, &["displayName", "display_name", "name"]).unwrap_or_default();
        for bucket in group["buckets"].as_array().into_iter().flatten() {
            let remaining = num_val(&bucket["remainingFraction"])
                .or_else(|| num_val(&bucket["remaining_fraction"]))
                .or_else(|| num_val(&bucket["remainingPercent"]))
                .or_else(|| num_val(&bucket["remaining_percent"]))
                .or_else(|| num_val(&bucket["remaining"]))
                .map(|f| if f <= 1.0 { f * 100.0 } else { f })
                .or_else(|| {
                    num_val(&bucket["usedPercent"])
                        .or_else(|| num_val(&bucket["used_percent"]))
                        .map(|u| 100.0 - u)
                });
            let resets_at = bucket
                .get("resetTime")
                .or_else(|| bucket.get("reset_time"))
                .or_else(|| bucket.get("resetAt"))
                .or_else(|| bucket.get("reset_at"))
                .and_then(|v| parse_reset_secs(v, 0));
            let name =
                first_str(bucket, &["window", "label", "description"]).unwrap_or(group_label);
            let label = if !group_label.is_empty() && !name.is_empty() && group_label != name {
                format!("{group_label} · {name}")
            } else if !name.is_empty() {
                name.to_string()
            } else {
                format!("窗口 {}", windows.len() + 1)
            };
            let id = first_str(bucket, &["id"])
                .map(String::from)
                .unwrap_or_else(|| format!("plugin-{}", windows.len() + 1));
            windows.push(make_window(id, label, remaining, resets_at, false));
        }
    }
    windows
}

/// 當 CPA 插件或 `quota_probe` 僅回傳 `summary` 數值指標（如 `credits_used` + `credit_limit`）時推導百分比窗口。
pub fn normalize_plugin_summary_windows(payload: &Value) -> Vec<QuotaWindow> {
    let Some(summary) = payload["summary"].as_array() else {
        return Vec::new();
    };
    let mut used: Option<f64> = None;
    let mut remaining: Option<f64> = None;
    let mut limit: Option<f64> = None;
    for item in summary {
        let Some(key) = first_str(item, &["key"]).map(|k| k.to_ascii_lowercase()) else {
            continue;
        };
        let Some(val) = num_val(&item["value"]) else {
            continue;
        };
        if key.contains("limit") || key.contains("total") || key.contains("quota") {
            limit = Some(val);
        } else if key.contains("remaining") || key.contains("balance") || key.contains("left") {
            remaining = Some(val);
        } else if key.contains("used") || key.contains("spent") {
            used = Some(val);
        }
    }
    let Some(lim) = limit.filter(|&l| l > 0.0) else {
        return Vec::new();
    };
    let rem_pct = if let Some(rem) = remaining {
        Some((rem / lim) * 100.0)
    } else {
        used.map(|u| ((lim - u) / lim) * 100.0)
    };
    rem_pct
        .map(|pct| {
            vec![make_window(
                "plugin-summary",
                "额度",
                Some(pct),
                None,
                pct <= 0.0,
            )]
        })
        .unwrap_or_default()
}

fn codex_window_label(window_minutes: Option<f64>, default_label: &'static str) -> &'static str {
    let Some(mins) = window_minutes.filter(|&m| m > 0.0) else {
        return default_label;
    };
    if mins <= 360.0 {
        "5 小时"
    } else if (9_000.0..=12_000.0).contains(&mins) {
        "本周"
    } else if mins >= 40_000.0 {
        "本月"
    } else {
        default_label
    }
}

/// 解析 CPA 從上游回應標頭被動記錄的 Claude／Codex 額度訊號（`entry.quota.signals`）。
pub fn parse_passive_signals(
    provider: &str,
    signals: Option<&Value>,
    now_secs: u64,
) -> Vec<QuotaWindow> {
    let Some(obj) = signals.and_then(Value::as_object) else {
        return Vec::new();
    };
    let lower: HashMap<String, &Value> = obj
        .iter()
        .map(|(k, v)| (k.to_ascii_lowercase(), v))
        .collect();
    let retry_after = lower
        .get("retry-after")
        .and_then(|v| parse_reset_secs(v, now_secs));
    let mut windows = Vec::new();

    if provider == "claude" {
        for (util_keys, reset_keys, status_key, id, label) in [
            (
                &["anthropic-ratelimit-unified-5h-utilization"][..],
                &["anthropic-ratelimit-unified-5h-reset"][..],
                "anthropic-ratelimit-unified-5h-status",
                "code-5h",
                "5 小时",
            ),
            (
                &["anthropic-ratelimit-unified-7d-utilization"][..],
                &["anthropic-ratelimit-unified-7d-reset"][..],
                "anthropic-ratelimit-unified-7d-status",
                "code-7d",
                "本周",
            ),
            (
                &[
                    "anthropic-ratelimit-unified-7d_sonnet-utilization",
                    "anthropic-ratelimit-unified-7d-sonnet-utilization",
                ][..],
                &[
                    "anthropic-ratelimit-unified-7d_sonnet-reset",
                    "anthropic-ratelimit-unified-7d-sonnet-reset",
                ][..],
                "anthropic-ratelimit-unified-7d_sonnet-status",
                "code-7d-sonnet",
                "本周 (Sonnet)",
            ),
            (
                &[
                    "anthropic-ratelimit-unified-7d_opus-utilization",
                    "anthropic-ratelimit-unified-7d-opus-utilization",
                ][..],
                &[
                    "anthropic-ratelimit-unified-7d_opus-reset",
                    "anthropic-ratelimit-unified-7d-opus-reset",
                ][..],
                "anthropic-ratelimit-unified-7d_opus-status",
                "code-7d-opus",
                "本周 (Opus)",
            ),
        ] {
            let util = util_keys
                .iter()
                .find_map(|k| lower.get(*k).and_then(|v| num_val(v)));
            let status_rejected = lower
                .get(status_key)
                .and_then(|v| v.as_str())
                .map(|s| {
                    let low = s.trim().to_ascii_lowercase();
                    low == "rejected" || low.contains("limit")
                })
                .unwrap_or(false);
            if util.is_none() && !status_rejected {
                continue;
            }
            let remaining = match util {
                Some(u) => {
                    let used = if u <= 1.0 { u * 100.0 } else { u };
                    Some(100.0 - used)
                }
                None => Some(0.0),
            };
            let resets_at = reset_keys
                .iter()
                .find_map(|k| lower.get(*k).and_then(|v| parse_reset_secs(v, now_secs)))
                .or_else(|| if status_rejected { retry_after } else { None });
            windows.push(make_window(
                id,
                label,
                remaining,
                resets_at,
                status_rejected,
            ));
        }
    } else if provider == "codex" {
        for (
            used_key,
            reset_at_key,
            reset_after_key,
            win_min_key,
            reached_key,
            id,
            default_label,
        ) in [
            (
                "x-codex-primary-used-percent",
                "x-codex-primary-reset-at",
                "x-codex-primary-reset-after-seconds",
                "x-codex-primary-window-minutes",
                "x-codex-primary-limit-reached",
                "code-5h",
                "5 小时",
            ),
            (
                "x-codex-secondary-used-percent",
                "x-codex-secondary-reset-at",
                "x-codex-secondary-reset-after-seconds",
                "x-codex-secondary-window-minutes",
                "x-codex-secondary-limit-reached",
                "code-7d",
                "本周",
            ),
        ] {
            let used = lower.get(used_key).and_then(|v| num_val(v));
            let reached = lower.get(reached_key).is_some_and(|v| bool_signal(v));
            if used.is_none() && !reached {
                continue;
            }
            let remaining = match used {
                Some(u) => Some(100.0 - u),
                None => Some(0.0),
            };
            let resets_at = lower
                .get(reset_at_key)
                .and_then(|v| parse_reset_secs(v, now_secs))
                .or_else(|| {
                    lower
                        .get(reset_after_key)
                        .and_then(|v| num_val(v))
                        .map(|s| now_secs.saturating_add(s.max(0.0).round() as u64))
                })
                .or_else(|| if reached { retry_after } else { None });
            let label = codex_window_label(
                lower.get(win_min_key).and_then(|v| num_val(v)),
                default_label,
            );
            windows.push(make_window(id, label, remaining, resets_at, reached));
        }
    }
    windows
}

fn summarize_pool(accounts: &[AccountQuota], now_secs: u64) -> PoolSummary {
    let mut summary = PoolSummary {
        total: accounts.len(),
        ..PoolSummary::default()
    };
    let mut remaining_samples = Vec::new();
    let mut disabled_next_reset_at: Option<u64> = None;
    for acc in accounts {
        if acc.disabled || acc.unavailable {
            summary.disabled += 1;
            for win in &acc.windows {
                if let Some(reset) = win.resets_at {
                    if reset > now_secs {
                        disabled_next_reset_at =
                            Some(disabled_next_reset_at.map_or(reset, |cur| cur.min(reset)));
                    }
                }
            }
            continue;
        }
        if acc.status == "exhausted" || acc.status == "cooldown" {
            summary.exhausted += 1;
        } else {
            summary.available += 1;
            if acc.risk == "warning" || acc.risk == "critical" {
                summary.warning += 1;
            }
        }
        let mut acc_min: Option<f64> = None;
        for win in &acc.windows {
            if let Some(rem) = win.remaining_percent {
                acc_min = Some(acc_min.map_or(rem, |cur| cur.min(rem)));
            }
            if let Some(reset) = win.resets_at {
                if reset > now_secs {
                    summary.next_reset_at =
                        Some(summary.next_reset_at.map_or(reset, |cur| cur.min(reset)));
                }
            }
        }
        if let Some(rem) = acc_min {
            remaining_samples.push(rem);
        }
    }
    if summary.next_reset_at.is_none() {
        summary.next_reset_at = disabled_next_reset_at;
    }
    if !remaining_samples.is_empty() {
        let min_v = remaining_samples
            .iter()
            .copied()
            .fold(f64::INFINITY, f64::min);
        let avg_v = remaining_samples.iter().sum::<f64>() / remaining_samples.len() as f64;
        summary.min_remaining_percent = Some(clamp_percent(min_v));
        summary.avg_remaining_percent = Some(clamp_percent(avg_v));
    }
    summary
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{routing::get, Router};
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn parses_v8_credentials_quota_signals_model_quotas_and_cooldown() {
        let now_secs = 1_800_000_000u64;
        let now_ms = now_secs * 1000;
        let body = json!({
            "files": [
                {
                    "auth_index": 7,
                    "provider": "codex",
                    "email": "codex@example.com",
                    "status": "active",
                    "quota": {
                        "observed_at": "2026-12-18T04:00:00Z",
                        "signals": {
                            "X-Codex-Plan-Type": "team",
                            "X-Codex-Primary-Used-Percent": "32",
                            "X-Codex-Primary-Reset-After-Seconds": "3600",
                            "X-Codex-Secondary-Used-Percent": "65",
                            "X-Codex-Secondary-Reset-At": "1800086400"
                        }
                    }
                },
                {
                    "auth_index": "cl-1",
                    "provider": "claude",
                    "email": "claude@example.com",
                    "status": "active",
                    "rate_limit_tier": "default_claude_max_5x",
                    "quota": { "signals": {} },
                    "model_quotas": {
                        "claude-sonnet-4-6": {
                            "observed_at": "2026-12-18T03:55:00Z",
                            "signals": {
                                "Anthropic-Ratelimit-Unified-5h-Utilization": "0.84",
                                "Anthropic-Ratelimit-Unified-5h-Reset": "1800003600",
                                "Anthropic-Ratelimit-Unified-7d-Utilization": "0.25"
                            }
                        }
                    }
                },
                {
                    "auth_index": "ag-1",
                    "provider": "antigravity",
                    "email": "agy@example.com",
                    "status": "error",
                    "unavailable": true,
                    "next_retry_after": now_secs + 900
                }
            ]
        });
        let accounts = parse_credentials_body(&body, now_ms);
        assert_eq!(accounts.len(), 3);

        assert_eq!(accounts[0].auth_index, "7");
        assert_eq!(accounts[0].plan_type, "team");
        assert_eq!(accounts[0].passive_windows.len(), 2);
        assert_eq!(accounts[0].passive_windows[0].label, "5 小时");
        assert_eq!(accounts[0].passive_windows[0].remaining_percent, Some(68.0));
        assert_eq!(
            accounts[0].passive_windows[0].resets_at,
            Some(now_secs + 3600)
        );
        assert_eq!(accounts[0].passive_windows[1].label, "本周");
        assert_eq!(accounts[0].passive_windows[1].remaining_percent, Some(35.0));

        assert_eq!(accounts[1].auth_index, "cl-1");
        assert_eq!(accounts[1].plan_type, "default_claude_max_5x");
        assert_eq!(accounts[1].passive_windows.len(), 2);
        assert_eq!(accounts[1].passive_windows[0].remaining_percent, Some(16.0));
        assert_eq!(accounts[1].passive_windows[0].risk, "warning");
        assert_eq!(accounts[1].passive_windows[1].remaining_percent, Some(75.0));

        assert_eq!(accounts[2].next_retry_after, Some(now_secs + 900));
    }

    #[test]
    fn normalizes_plugin_quota_groups_and_summary_metrics() {
        let payload = json!({
            "subscription": { "plan": "Pro" },
            "groups": [
                {
                    "displayName": "Gemini Pro",
                    "buckets": [
                        {
                            "window": "每日",
                            "remainingFraction": 0.4,
                            "resetTime": "2026-12-20T08:00:00Z"
                        }
                    ]
                }
            ]
        });
        let (wins, plan) = parse_quota_fetch_response(&payload);
        assert_eq!(plan.as_deref(), Some("Pro"));
        assert_eq!(wins.len(), 1);
        assert_eq!(wins[0].label, "Gemini Pro · 每日");
        assert_eq!(wins[0].remaining_percent, Some(40.0));
        assert!(wins[0].resets_at.is_some());

        let summary_only = json!({
            "summary": [
                { "key": "credits_used", "label": "Used", "value": 125.0 },
                { "key": "credit_limit", "label": "Limit", "value": 500.0 }
            ]
        });
        let (swins, _) = parse_quota_fetch_response(&summary_only);
        assert_eq!(swins.len(), 1);
        assert_eq!(swins[0].remaining_percent, Some(75.0));
    }

    #[test]
    fn cpa_root_strips_trailing_slash_and_v1() {
        assert_eq!(
            cpa_root("http://127.0.0.1:8317/v1/"),
            "http://127.0.0.1:8317"
        );
        assert_eq!(
            cpa_root("https://cpa.example.com/"),
            "https://cpa.example.com"
        );
    }

    #[test]
    fn disabled_accounts_fallback_next_reset_without_inflating_available() {
        let disabled_5h = AccountQuota {
            auth_index: "d1".into(),
            label: "paused@example.com".into(),
            provider: "codex".into(),
            plan_type: "team".into(),
            status: "disabled".into(),
            status_message: Some("5h limit".into()),
            disabled: true,
            unavailable: false,
            risk: "critical".into(),
            windows: vec![make_window(
                "code-5h",
                "5 小时",
                Some(0.0),
                Some(1800),
                true,
            )],
            reset_credits: None,
            error: None,
        };
        let only_disabled = summarize_pool(std::slice::from_ref(&disabled_5h), 1000);
        assert_eq!(only_disabled.total, 1);
        assert_eq!(only_disabled.available, 0);
        assert_eq!(only_disabled.disabled, 1);
        assert_eq!(only_disabled.avg_remaining_percent, None);
        assert_eq!(only_disabled.next_reset_at, Some(1800));

        let active_ok = AccountQuota {
            auth_index: "a1".into(),
            label: "active@example.com".into(),
            provider: "codex".into(),
            plan_type: "team".into(),
            status: "ok".into(),
            status_message: None,
            disabled: false,
            unavailable: false,
            risk: "normal".into(),
            windows: vec![make_window(
                "code-5h",
                "5 小时",
                Some(60.0),
                Some(2500),
                false,
            )],
            reset_credits: None,
            error: None,
        };
        let mixed = summarize_pool(&[active_ok, disabled_5h], 1000);
        assert_eq!(mixed.total, 2);
        assert_eq!(mixed.available, 1);
        assert_eq!(mixed.disabled, 1);
        assert_eq!(mixed.avg_remaining_percent, Some(60.0));
        assert_eq!(mixed.next_reset_at, Some(2500));
    }

    #[tokio::test]
    async fn manual_query_uses_native_cpa_endpoints_only_and_persists_across_restart() {
        let cred_hits = Arc::new(AtomicUsize::new(0));
        let plugin_hits = Arc::new(AtomicUsize::new(0));
        let api_call_hits = Arc::new(AtomicUsize::new(0));

        let c1 = Arc::clone(&cred_hits);
        let p1 = Arc::clone(&plugin_hits);
        let a1 = Arc::clone(&api_call_hits);
        let a2 = Arc::clone(&api_call_hits);

        let app = Router::new()
            .route(
                "/v8/management/credentials",
                get(move || {
                    let c = Arc::clone(&c1);
                    async move {
                        c.fetch_add(1, Ordering::SeqCst);
                        Json(json!({
                            "files": [
                                {
                                    "auth_index": "cx-1",
                                    "provider": "codex",
                                    "email": "codex-a@example.com",
                                    "status": "active",
                                    "quota": {
                                        "signals": {
                                            "X-Codex-Plan-Type": "team",
                                            "X-Codex-Primary-Used-Percent": "20",
                                            "X-Codex-Secondary-Used-Percent": "40"
                                        }
                                    }
                                },
                                {
                                    "auth_index": "pl-1",
                                    "provider": "codex",
                                    "email": "plugin-b@example.com",
                                    "status": "active",
                                    "supports_quota": true,
                                    "quota_plugin_id": "custom-codex"
                                }
                            ]
                        }))
                    }
                }),
            )
            .route(
                "/v8/management/plugins/{id}/quota",
                get(move |Path(id): Path<String>| {
                    let p = Arc::clone(&p1);
                    async move {
                        p.fetch_add(1, Ordering::SeqCst);
                        assert_eq!(id, "custom-codex");
                        Json(json!({
                            "subscription": { "plan": "Pro" },
                            "groups": [
                                {
                                    "displayName": "5 小时",
                                    "buckets": [
                                        { "window": "5 小时", "remainingFraction": 0.7 }
                                    ]
                                }
                            ]
                        }))
                    }
                }),
            )
            .route(
                "/v8/management/requests/api-call",
                axum::routing::post(move || {
                    let a = Arc::clone(&a1);
                    async move {
                        a.fetch_add(1, Ordering::SeqCst);
                        StatusCode::INTERNAL_SERVER_ERROR
                    }
                }),
            )
            .route(
                "/v0/management/api-call",
                axum::routing::post(move || {
                    let a = Arc::clone(&a2);
                    async move {
                        a.fetch_add(1, Ordering::SeqCst);
                        StatusCode::INTERNAL_SERVER_ERROR
                    }
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let root = format!("http://{addr}");
        let dir = tempfile::tempdir().unwrap();
        let store = crate::storage::Store::open(dir.path()).unwrap();
        let cfg = StoredConfig {
            enabled: true,
            url: root.clone(),
            provider: "codex".into(),
        };
        store
            .set_setting(
                &config_key("codex"),
                Some(&serde_json::to_string(&cfg).unwrap()),
            )
            .unwrap();
        store
            .set_secret_setting(&secret_key("codex"), Some("secret"))
            .unwrap();
        let cpa = Cpa::default();

        // 1. 預設讀取（refresh=0）：尚未手動查過時直接回傳 fetched_at=0，絕不發起 CPA 網路請求。
        let before = get_quota_inner(&store, &cpa, "codex", false).await.unwrap();
        assert!(before.configured && before.enabled);
        assert_eq!(before.fetched_at, 0);
        assert!(before.accounts.is_empty());
        assert_eq!(cred_hits.load(Ordering::SeqCst), 0);
        assert_eq!(plugin_hits.load(Ordering::SeqCst), 0);
        assert_eq!(api_call_hits.load(Ordering::SeqCst), 0);

        // 2. 手動查詢（refresh=1）：只呼叫 CPA 原生 credentials + plugins/{id}/quota，絕不呼叫 api-call。
        let snap = get_quota_inner(&store, &cpa, "codex", true).await.unwrap();
        assert!(snap.error.is_none());
        assert!(!snap.cached);
        assert!(snap.fetched_at > 0);
        assert_eq!(snap.accounts.len(), 2);
        assert_eq!(cred_hits.load(Ordering::SeqCst), 1);
        assert_eq!(plugin_hits.load(Ordering::SeqCst), 1);
        assert_eq!(api_call_hits.load(Ordering::SeqCst), 0);

        let by_idx: HashMap<&str, &AccountQuota> = snap
            .accounts
            .iter()
            .map(|a| (a.auth_index.as_str(), a))
            .collect();
        assert_eq!(by_idx["cx-1"].windows.len(), 2);
        assert_eq!(by_idx["cx-1"].windows[0].remaining_percent, Some(80.0));
        assert_eq!(by_idx["pl-1"].plan_type, "Pro");
        assert_eq!(by_idx["pl-1"].windows[0].remaining_percent, Some(70.0));

        // 3. 模擬服務重啟（重建 Store 與全新 Cpa 記憶體實例）：預設讀取恢復持久化快照，不請求 CPA。
        drop(store);
        let reopened = crate::storage::Store::open(dir.path()).unwrap();
        let fresh_cpa = Cpa::default();
        let restored = get_quota_inner(&reopened, &fresh_cpa, "codex", false)
            .await
            .unwrap();
        assert!(restored.cached);
        assert_eq!(restored.fetched_at, snap.fetched_at);
        assert_eq!(restored.accounts.len(), 2);
        assert_eq!(restored.summary.available, 2);
        assert_eq!(cred_hits.load(Ordering::SeqCst), 1);
        assert_eq!(plugin_hits.load(Ordering::SeqCst), 1);
        assert_eq!(api_call_hits.load(Ordering::SeqCst), 0);

        server_task.abort();
    }
}
