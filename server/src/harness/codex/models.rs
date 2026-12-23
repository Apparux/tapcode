//! Codex 的本機零聯網模型目錄：依序讀取 `config.toml` 的 `model_catalog_json`、
//! `$CODEX_HOME/models_cache.json`（Codex 正常對話時自行更新）與 `config.toml` 頂層 `model`。
//! 不啟動無頭 `codex debug models` 子程序也不連接官方接口；缺少本機快取時由內建／公開
//! `model-manifest.json` 補齊。

use crate::models::{Effort, Model, Speed};
use serde_json::Value;
use std::collections::HashSet;
use std::path::Path;

pub(crate) fn default_window(dir: &Path) -> Option<u64> {
    let config = std::fs::read_to_string(dir.join("config.toml"))
        .ok()?
        .parse::<toml::Table>()
        .ok()?;
    u64::try_from(config.get("model_context_window")?.as_integer()?)
        .ok()
        .filter(|w| *w > 0)
}

/// Codex 本機零聯網模型目錄：依序讀取 `config.toml` 的 `model_catalog_json`、`$CODEX_HOME/models_cache.json`
/// 以及 `config.toml` 頂層指定的 `model`（均不發起任何網路請求或子程序）。
pub fn cached_models(codex_dir: &Path) -> Vec<Model> {
    let config = std::fs::read_to_string(codex_dir.join("config.toml"))
        .ok()
        .and_then(|text| text.parse::<toml::Table>().ok());
    let mut out = Vec::new();
    let mut seen = HashSet::new();

    if let Some(raw_path) = config
        .as_ref()
        .and_then(|table| table.get("model_catalog_json"))
        .and_then(toml::Value::as_str)
        .map(str::trim)
        .filter(|path| !path.is_empty())
    {
        let path = Path::new(raw_path);
        let full = if path.is_absolute() {
            path.to_path_buf()
        } else {
            codex_dir.join(path)
        };
        if let Ok(text) = std::fs::read_to_string(full) {
            if let Ok(value) = serde_json::from_str::<Value>(&text) {
                for model in parse(&value) {
                    if seen.insert(model.id.clone()) {
                        out.push(model);
                    }
                }
            }
        }
    }

    if let Ok(text) = std::fs::read_to_string(codex_dir.join("models_cache.json")) {
        if let Ok(value) = serde_json::from_str::<Value>(&text) {
            for model in parse(&value) {
                if seen.insert(model.id.clone()) {
                    out.push(model);
                }
            }
        }
    }

    if let Some(model) = config
        .as_ref()
        .and_then(|table| table.get("model"))
        .and_then(toml::Value::as_str)
        .map(str::trim)
        .filter(|m| !m.is_empty())
    {
        if seen.insert(model.to_string()) {
            out.push(Model {
                context_window: default_window(codex_dir),
                id: model.to_string(),
                name: model.to_string(),
                description: Some("来自 config.toml".into()),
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

/// 只列 Codex 自己會列在 /model 選單裡的（visibility 是 list；舊的寫法沒有這一欄的也算），照它的
/// 優先順序排。
fn parse(value: &Value) -> Vec<Model> {
    let text = |value: &Value, key: &str| {
        value
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_string)
    };
    let mut listed: Vec<(i64, Model)> = value
        .get("models")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|model| {
            matches!(
                model.get("visibility").and_then(Value::as_str),
                None | Some("list")
            )
        })
        .filter_map(|model| {
            let id = text(model, "slug")?;
            let efforts = model
                .get("supported_reasoning_levels")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|level| {
                    Some(Effort {
                        id: text(level, "effort")?,
                        description: text(level, "description"),
                    })
                })
                .collect();
            // 速度：service_tiers 一個一個（id、名稱、說明），例如 priority 是 Fast。
            let speeds = model
                .get("service_tiers")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|tier| {
                    let id = text(tier, "id")?;
                    Some(Speed {
                        name: text(tier, "name").unwrap_or_else(|| id.clone()),
                        id,
                        description: text(tier, "description"),
                    })
                })
                .collect();
            let priority = model
                .get("priority")
                .and_then(Value::as_i64)
                .unwrap_or(i64::MAX);
            Some((
                priority,
                Model {
                    context_window: model["context_window"].as_u64().filter(|w| *w > 0),
                    name: text(model, "display_name").unwrap_or_else(|| id.clone()),
                    id,
                    description: text(model, "description"),
                    efforts,
                    default_effort: text(model, "default_reasoning_level"),
                    speeds,
                    default_speed: text(model, "default_service_tier"),
                    resolved: None,
                    min_cli_version: None,
                    observed_at: None,
                },
            ))
        })
        .collect();
    listed.sort_by_key(|(priority, _)| *priority);
    listed.into_iter().map(|(_, model)| model).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn default_window_only_uses_top_level_integer() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.toml");
        std::fs::write(
            &path,
            "model_context_window=450000\n[profiles.test]\nmodel_context_window=800000",
        )
        .unwrap();
        assert_eq!(default_window(dir.path()), Some(450000));
        std::fs::write(path, "[profiles.test]\nmodel_context_window=800000").unwrap();
        assert_eq!(default_window(dir.path()), None);
    }

    #[test]
    fn lists_visible_models_in_priority_order_with_their_efforts() {
        let cache = json!({
            "models": [
                {"slug": "b", "display_name": "B", "priority": 2, "visibility": "list",
                 "default_reasoning_level": "high",
                 "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high", "description": "深"}]},
                {"slug": "hidden", "display_name": "H", "priority": 0, "visibility": "hide"},
                {"slug": "a", "display_name": "A", "priority": 1, "description": "最新", "context_window": 900000,
                 "supported_reasoning_levels": []},
                {"display_name": "no slug", "priority": 3}
            ]
        });
        let models = parse(&cache);
        assert_eq!(
            models
                .iter()
                .map(|model| model.id.as_str())
                .collect::<Vec<_>>(),
            ["a", "b"]
        );
        assert_eq!(models[0].context_window, Some(900000));
        assert_eq!(models[1].context_window, None);
        assert_eq!(models[0].description.as_deref(), Some("最新"));
        assert_eq!(models[1].default_effort.as_deref(), Some("high"));
        assert_eq!(
            models[1].efforts,
            vec![
                Effort {
                    id: "low".into(),
                    description: None
                },
                Effort {
                    id: "high".into(),
                    description: Some("深".into())
                },
            ]
        );
    }

    #[test]
    fn cached_models_merges_catalog_json_models_cache_and_config_model() {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(
            directory.path().join("catalog.json"),
            r#"{"models":[{"slug":"cpa-sol","display_name":"CPA Sol","priority":1,"visibility":"list"}]}"#,
        )
        .unwrap();
        std::fs::write(
            directory.path().join("models_cache.json"),
            r#"{"models":[{"slug":"gpt-6.1-sol","priority":1,"visibility":"list"},{"slug":"cpa-sol","priority":2,"visibility":"list"}]}"#,
        )
        .unwrap();
        std::fs::write(
            directory.path().join("config.toml"),
            "model_catalog_json = \"catalog.json\"\nmodel = \"my-configured-gpt\"\nmodel_context_window = 300000\n",
        )
        .unwrap();
        let ids: Vec<String> = cached_models(directory.path())
            .into_iter()
            .map(|m| m.id)
            .collect();
        assert_eq!(ids, vec!["cpa-sol", "gpt-6.1-sol", "my-configured-gpt"]);
    }

    #[test]
    fn codex_speeds_come_from_service_tiers() {
        let cache = json!({
            "models": [
                {"slug": "gpt-6-sol", "display_name": "GPT-6-Sol", "priority": 1,
                 "service_tiers": [{"id": "priority", "name": "Fast", "description": "1.5x speed"}],
                 "default_service_tier": "priority"},
                {"slug": "deepseek", "priority": 2, "service_tiers": []}
            ]
        });
        let models = parse(&cache);
        assert_eq!(
            models[0].speeds,
            vec![Speed {
                id: "priority".into(),
                name: "Fast".into(),
                description: Some("1.5x speed".into())
            }]
        );
        assert_eq!(models[0].default_speed.as_deref(), Some("priority"));
        assert!(
            models[1].speeds.is_empty(),
            "沒有 service_tiers 的只有標準速度"
        );
        assert_eq!(models[1].default_speed, None);
    }

    #[test]
    fn missing_or_broken_cache_is_empty() {
        let directory = tempfile::tempdir().unwrap();
        assert!(cached_models(directory.path()).is_empty());
        std::fs::write(directory.path().join("models_cache.json"), "{not json").unwrap();
        assert!(cached_models(directory.path()).is_empty());
    }
}
