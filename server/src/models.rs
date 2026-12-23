//! CLI 可用的模型清單（新会话頁與會話的模型選單用）的共用部分：
//! - 編譯時內建 `model-manifest.json`（可選擇從公開 GitHub 倉庫定期同步靜態檔，零帳號憑據，可關閉）。
//! - SQLite 持久化快取（僅在非官方中轉／CPA 手動刷新時更新）、真實會話被動採集與使用者自訂模型。
//! - 徹底不啟動無頭 CLI 子程序（`claude -p`、`codex debug models`、`agy models`）也不直連官方介面。
pub mod manifest;

pub use manifest::{
    models_for as manifest_models, open, spawn_auto_sync, status as manifest_status,
    sync as manifest_sync, update_settings as manifest_update_settings,
};

use crate::storage::Store;
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Effort {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// 標準以外能選的速度：Codex 模型目錄的 service_tiers（例如 priority，名稱 Fast），Claude Code 支援
/// 快速模式的模型是 fast。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Speed {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    /// 啟動參數與命令用的名稱（`codex -m <id>`、Claude Code 的 `/model <id>`）。
    pub id: String,
    pub name: String,
    /// 說明（例如別名對應的模型與用途）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// 這個模型支援的推理強度（照 CLI 的順序）。
    #[serde(default)]
    pub efforts: Vec<Effort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    /// 標準以外能選的速度；沒有的只有標準速度。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub speeds: Vec<Speed>,
    /// 不指定時用的速度（Codex 的 default_service_tier；沒有是標準）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_speed: Option<String>,
    /// 別名現在對應的模型（Claude Code 的 opus → claude-opus-5-5；agy 的標籤對應 slug）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved: Option<String>,
    /// 支援此模型所需的最低 CLI 版本（來自 `model-manifest.json`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_cli_version: Option<String>,
    /// 最後一次在真實會話裡由 CLI 實際回報的時間戳（毫秒）；只來自被動採集，清單與本機檔為 None。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observed_at: Option<u64>,
}

/// 持久化在 SQLite 設定表中的非官方中轉模型快取（重啟保留、不自動過期重查）。
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct StoredCatalog {
    #[serde(default)]
    pub models: Vec<Model>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<u64>,
    /// 來源：`"relay"`（非官方中轉 /v1/models）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

const MAX_STORED: usize = 200;
const MAX_OBSERVED: usize = 64;
const MAX_CUSTOM: usize = 64;
const MAX_MODEL_ID_CHARS: usize = 160;
const MAX_SEEN_CACHE: usize = 4096;

const OBSERVED_TOUCH_INTERVAL_MS: u64 = 60_000;

static OBSERVED_SEEN: OnceLock<Mutex<HashMap<(String, String, String), Option<u64>>>> =
    OnceLock::new();
static OBSERVED_LATEST: OnceLock<Mutex<HashMap<(String, String), String>>> = OnceLock::new();

fn cache_key(agent: &str) -> String {
    format!("agent.{agent}.models_cache")
}

fn observed_key(agent: &str) -> String {
    format!("agent.{agent}.models_observed")
}

fn custom_key(agent: &str) -> String {
    format!("agent.{agent}.models_custom")
}

fn valid_model_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.chars().count() > MAX_MODEL_ID_CHARS
        || trimmed.chars().any(char::is_control)
    {
        return None;
    }
    Some(trimmed.to_string())
}

pub fn load_cached(store: &Store, agent: &str) -> StoredCatalog {
    store
        .setting(&cache_key(agent))
        .ok()
        .flatten()
        .and_then(|text| serde_json::from_str::<StoredCatalog>(&text).ok())
        .unwrap_or_default()
}

pub fn save_cached(store: &Store, agent: &str, catalog: &StoredCatalog) -> Result<()> {
    let mut trimmed = catalog.clone();
    if trimmed.models.len() > MAX_STORED {
        trimmed.models.truncate(MAX_STORED);
    }
    let text = serde_json::to_string(&trimmed)?;
    store.set_setting(&cache_key(agent), Some(&text))
}

pub fn clear_cached(store: &Store, agent: &str) -> Result<()> {
    store.set_setting(&cache_key(agent), None)
}

pub fn load_observed(store: &Store, agent: &str) -> Vec<Model> {
    store
        .setting(&observed_key(agent))
        .ok()
        .flatten()
        .and_then(|text| serde_json::from_str::<Vec<Model>>(&text).ok())
        .unwrap_or_default()
}

/// 在真實會話讀到運作中的模型時被動記下（去重、不發任何網路請求）。
pub fn record_observed(store: &Store, agent: &str, model: &Model) {
    let Some(id) = valid_model_id(&model.id) else {
        return;
    };
    if matches!(id.to_ascii_lowercase().as_str(), "default" | "unknown") {
        return;
    }
    let db_key = store
        .0
        .lock()
        .ok()
        .and_then(|conn| conn.path().map(str::to_owned))
        .unwrap_or_default();
    if !db_key.is_empty() {
        let mut seen = OBSERVED_SEEN
            .get_or_init(|| Mutex::new(HashMap::new()))
            .lock()
            .unwrap();
        let mut latest = OBSERVED_LATEST
            .get_or_init(|| Mutex::new(HashMap::new()))
            .lock()
            .unwrap();
        let entry = (db_key.clone(), agent.to_string(), id.clone());
        let latest_key = (db_key.clone(), agent.to_string());
        let is_latest = latest.get(&latest_key).is_some_and(|last| last == &id);
        if let Some(prev) = seen.get(&entry).copied() {
            let skip = match (prev, model.observed_at) {
                (_, None) => true,
                (Some(prev_at), Some(next_at)) => {
                    next_at <= prev_at
                        || (is_latest
                            && next_at.saturating_sub(prev_at) < OBSERVED_TOUCH_INTERVAL_MS)
                }
                (None, Some(_)) => false,
            };
            if skip {
                return;
            }
        }
        if seen.len() >= MAX_SEEN_CACHE {
            seen.clear();
        }
        seen.insert(entry, model.observed_at);
        if latest.len() >= MAX_SEEN_CACHE {
            latest.clear();
        }
        latest.insert(latest_key, id.clone());
    }

    let mut list = load_observed(store, agent);
    let mut clean = model.clone();
    clean.id = id.clone();
    if clean.name.trim().is_empty() {
        clean.name = id.clone();
    }
    if let Some(pos) = list.iter().position(|item| item.id == id) {
        let existing = &mut list[pos];
        let newer_at = match (existing.observed_at, clean.observed_at) {
            (Some(a), Some(b)) => b > a,
            (None, Some(_)) => true,
            _ => false,
        };
        let changed = newer_at
            || (existing.context_window.is_none() && clean.context_window.is_some())
            || (existing.name == existing.id && clean.name != id)
            || (existing.efforts.is_empty() && !clean.efforts.is_empty())
            || (existing.resolved.is_none() && clean.resolved.is_some());
        if !changed {
            return;
        }
        if newer_at {
            existing.observed_at = clean.observed_at;
        }
        if existing.context_window.is_none() {
            existing.context_window = clean.context_window;
        }
        if existing.name == existing.id && clean.name != id {
            existing.name = clean.name;
        }
        if existing.efforts.is_empty() && !clean.efforts.is_empty() {
            existing.efforts = clean.efforts;
        }
        if existing.resolved.is_none() {
            existing.resolved = clean.resolved;
        }
        if newer_at && pos != 0 {
            let item = list.remove(pos);
            list.insert(0, item);
        }
    } else {
        list.insert(0, clean);
        if list.len() > MAX_OBSERVED {
            list.truncate(MAX_OBSERVED);
        }
    }
    if let Ok(text) = serde_json::to_string(&list) {
        let _ = store.set_setting(&observed_key(agent), Some(&text));
    }
}

pub fn load_custom(store: &Store, agent: &str) -> Vec<String> {
    store
        .setting(&custom_key(agent))
        .ok()
        .flatten()
        .and_then(|text| serde_json::from_str::<Vec<String>>(&text).ok())
        .unwrap_or_default()
        .into_iter()
        .filter_map(|raw| valid_model_id(&raw))
        .collect()
}

pub fn save_custom(store: &Store, agent: &str, raw: &[String]) -> Result<Vec<String>> {
    let mut seen = HashSet::new();
    let mut cleaned = Vec::new();
    for item in raw {
        let trimmed = item.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.chars().any(char::is_control) {
            bail!("模型名称不能包含换行或控制字符");
        }
        if trimmed.chars().count() > MAX_MODEL_ID_CHARS {
            bail!("模型名称不能超过 {MAX_MODEL_ID_CHARS} 个字符");
        }
        if seen.insert(trimmed.to_string()) {
            cleaned.push(trimmed.to_string());
        }
    }
    if cleaned.len() > MAX_CUSTOM {
        bail!("自定义模型最多添加 {MAX_CUSTOM} 个");
    }
    let text = serde_json::to_string(&cleaned)?;
    store.set_setting(&custom_key(agent), Some(&text))?;
    Ok(cleaned)
}

fn bare_id(id: &str) -> &str {
    id.rsplit('/').next().unwrap_or(id)
}

fn enrich_from_hints(model: &mut Model, hints: &[Model]) {
    let Some(hint) = hints
        .iter()
        .find(|item| item.id == model.id || bare_id(&item.id) == bare_id(&model.id))
    else {
        return;
    };
    if model.efforts.is_empty() && !hint.efforts.is_empty() {
        model.efforts = hint.efforts.clone();
        if model.default_effort.is_none() {
            model.default_effort = hint.default_effort.clone();
        }
    }
    if model.speeds.is_empty() && !hint.speeds.is_empty() {
        model.speeds = hint.speeds.clone();
        if model.default_speed.is_none() {
            model.default_speed = hint.default_speed.clone();
        }
    }
    if model.context_window.is_none() {
        model.context_window = hint.context_window;
    }
    if model.resolved.is_none() {
        model.resolved = hint.resolved.clone();
    }
    if model.min_cli_version.is_none() {
        model.min_cli_version = hint.min_cli_version.clone();
    }
}

/// 把非官方中轉 `/v1/models` 回傳的模型 ID 轉成 `Model`，若本機檔案或公開清單有同名條目則補齊元資料。
pub fn models_from_ids(ids: &[String], hints: &[Model]) -> Vec<Model> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in ids {
        let Some(id) = valid_model_id(raw) else {
            continue;
        };
        if !seen.insert(id.clone()) {
            continue;
        }
        let mut model = Model {
            context_window: None,
            name: id.clone(),
            id,
            description: None,
            efforts: Vec::new(),
            default_effort: None,
            speeds: Vec::new(),
            default_speed: None,
            resolved: None,
            min_cli_version: None,
            observed_at: None,
        };
        enrich_from_hints(&mut model, hints);
        out.push(model);
    }
    out
}

/// 依優先序合併模型目錄：中轉持久快取 → CLI 本機檔案 → 真實會話被動採集 → 公開／內建清單 → 使用者自訂模型。
pub fn merge_catalog(
    refreshed: Vec<Model>,
    local: Vec<Model>,
    observed: Vec<Model>,
    manifest: Vec<Model>,
    custom: &[String],
) -> Vec<Model> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();

    for mut model in refreshed {
        let Some(id) = valid_model_id(&model.id) else {
            continue;
        };
        model.id = id.clone();
        if !seen.insert(id) {
            continue;
        }
        enrich_from_hints(&mut model, &local);
        enrich_from_hints(&mut model, &manifest);
        out.push(model);
    }

    for mut model in local {
        let Some(id) = valid_model_id(&model.id) else {
            continue;
        };
        model.id = id.clone();
        if !seen.insert(id) {
            continue;
        }
        enrich_from_hints(&mut model, &manifest);
        out.push(model);
    }

    for mut model in observed {
        let Some(id) = valid_model_id(&model.id) else {
            continue;
        };
        model.id = id.clone();
        if !seen.insert(id.clone()) {
            // 若本機設定檔或中轉快取已有同名條目，保留較新的實際回報時間供前端挑命名寫法。
            if let Some(at) = model.observed_at {
                if let Some(existing) = out.iter_mut().find(|item| item.id == id) {
                    if existing.observed_at.is_none_or(|prev| at > prev) {
                        existing.observed_at = Some(at);
                    }
                }
            }
            continue;
        }
        enrich_from_hints(&mut model, &manifest);
        out.push(model);
    }

    for mut model in manifest {
        let Some(id) = valid_model_id(&model.id) else {
            continue;
        };
        model.id = id.clone();
        if seen.insert(id) {
            out.push(model);
        }
    }

    for raw in custom {
        let Some(id) = valid_model_id(raw) else {
            continue;
        };
        if seen.insert(id.clone()) {
            out.push(Model {
                context_window: None,
                name: id.clone(),
                id,
                description: Some("自定义模型".into()),
                efforts: Vec::new(),
                default_effort: None,
                speeds: Vec::new(),
                default_speed: None,
                resolved: None,
                min_cli_version: None,
                observed_at: None,
            });
        }
    }

    out
}

/// 啟動時把持久化、本機檔案與內建／公開清單中的模型載入各外掛記憶表（零網路、零子程序）。
pub fn seed_known(store: &Store, native: &crate::native::Native) {
    for cli in crate::harness::cli::CLIS {
        let cached = load_cached(store, cli.id());
        let local = cli.cached_models(native);
        let observed = load_observed(store, cli.id());
        let manifest = manifest_models(cli.id(), None);
        let custom = load_custom(store, cli.id());
        let merged = merge_catalog(cached.models, local, observed, manifest, &custom);
        cli.remember_models(&merged);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sqlite_catalog_manifest_observed_and_custom_models_merge_and_persist() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("data")).unwrap();

        let manifest = manifest_models("claude", None);
        let relay = models_from_ids(&["opus".into(), "relay/custom-1".into()], &manifest);
        save_cached(
            &store,
            "claude",
            &StoredCatalog {
                models: relay,
                updated_at: Some(123456),
                source: Some("relay".into()),
            },
        )
        .unwrap();

        record_observed(
            &store,
            "claude",
            &Model {
                context_window: Some(200_000),
                id: "observed-v1".into(),
                name: "Observed V1".into(),
                description: None,
                efforts: Vec::new(),
                default_effort: None,
                speeds: Vec::new(),
                default_speed: None,
                resolved: None,
                min_cli_version: None,
                observed_at: None,
            },
        );
        // 泛用名稱不記。
        record_observed(
            &store,
            "claude",
            &Model {
                context_window: None,
                id: "default".into(),
                name: "default".into(),
                description: None,
                efforts: Vec::new(),
                default_effort: None,
                speeds: Vec::new(),
                default_speed: None,
                resolved: None,
                min_cli_version: None,
                observed_at: None,
            },
        );

        let custom = save_custom(
            &store,
            "claude",
            &["  my-new-model ".into(), "".into(), "my-new-model".into()],
        )
        .unwrap();
        assert_eq!(custom, vec!["my-new-model"]);
        assert!(save_custom(&store, "claude", &["bad\nmodel".into()]).is_err());

        let loaded_cache = load_cached(&store, "claude");
        assert_eq!(loaded_cache.source.as_deref(), Some("relay"));
        assert_eq!(loaded_cache.updated_at, Some(123456));
        let merged = merge_catalog(
            loaded_cache.models,
            Vec::new(),
            load_observed(&store, "claude"),
            manifest,
            &load_custom(&store, "claude"),
        );
        let ids: Vec<&str> = merged.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids[0], "opus");
        assert_eq!(ids[1], "relay/custom-1");
        assert_eq!(ids[2], "observed-v1");
        assert!(ids.contains(&"sonnet"));
        assert_eq!(*ids.last().unwrap(), "my-new-model");
        assert_eq!(merged[0].speeds.len(), 1);
        assert_eq!(
            merged.last().unwrap().description.as_deref(),
            Some("自定义模型")
        );

        clear_cached(&store, "claude").unwrap();
        assert!(load_cached(&store, "claude").models.is_empty());
    }

    #[test]
    fn observed_models_preserve_recency_and_stay_compatible_with_legacy_rows() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("data")).unwrap();

        // 舊版 SQLite 沒有 observedAt 欄位也能照常讀出。
        store
            .set_setting(
                "agent.agy.models_observed",
                Some(
                    r#"[{"id":"Gemini 4 Neon (High)","name":"Gemini 4 Neon (High)","efforts":[]}]"#,
                ),
            )
            .unwrap();
        let legacy = load_observed(&store, "agy");
        assert_eq!(legacy.len(), 1);
        assert_eq!(legacy[0].id, "Gemini 4 Neon (High)");
        assert_eq!(legacy[0].observed_at, None);

        let make = |id: &str, at: Option<u64>| Model {
            context_window: None,
            id: id.into(),
            name: id.into(),
            description: None,
            efforts: Vec::new(),
            default_effort: None,
            speeds: Vec::new(),
            default_speed: None,
            resolved: None,
            min_cli_version: None,
            observed_at: at,
        };

        record_observed(&store, "agy", &make("Gemini Neon (High)", Some(1_000)));
        record_observed(&store, "agy", &make("Gemini 4 Neon (High)", Some(2_000)));
        // 再次回報較新寫法時更新 observed_at 並移至清單最前。
        record_observed(&store, "agy", &make("Gemini Neon (High)", Some(3_000)));
        let list = load_observed(&store, "agy");
        assert_eq!(list[0].id, "Gemini Neon (High)");
        assert_eq!(list[0].observed_at, Some(3_000));
        assert_eq!(list[1].id, "Gemini 4 Neon (High)");
        assert_eq!(list[1].observed_at, Some(2_000));

        // local 與 observed 撞名時保留 observed_at。
        let merged = merge_catalog(
            Vec::new(),
            vec![make("Gemini Neon (High)", None)],
            list,
            Vec::new(),
            &[],
        );
        assert_eq!(merged[0].id, "Gemini Neon (High)");
        assert_eq!(merged[0].observed_at, Some(3_000));
    }
}
