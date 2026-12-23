//! Claude Code 的本機模型設定：讀取 `settings.json` 中的預設模型、快速模式、上下文上限與別名覆寫
//! 環境變數（`ANTHROPIC_DEFAULT_*_MODEL`）。完整別名清單來自內建／公開 `model-manifest.json`，
//! 不啟動無頭 `claude -p` 子程序也不連接官方接口。

use crate::models::{Effort, Model, Speed};
use serde_json::Value;
use std::path::Path;

/// Claude Code 新會話不指定時用的設定（settings.json）：模型（`model`，`/model` 存的別名或完整名稱）與速度
/// （開著 fastMode 是快速；設了 fastModePerSessionOptIn 時每個會話都從標準開始）。沒設的是 None。
#[derive(Debug, Default, PartialEq)]
pub struct Defaults {
    pub context_window: Option<u64>,
    pub model: Option<String>,
    pub speed: Option<String>,
}

pub fn defaults(claude_dir: &Path) -> Defaults {
    let Some(settings) = std::fs::read_to_string(claude_dir.join("settings.json"))
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
    else {
        return Defaults::default();
    };
    let speed = if settings["fastModePerSessionOptIn"] == true {
        Some("standard".into())
    } else {
        settings["fastMode"]
            .as_bool()
            .map(|on| if on { "fast" } else { "standard" }.to_string())
    };
    Defaults {
        context_window: if settings["env"]["CLAUDE_CODE_DISABLE_1M_CONTEXT"] == "1" {
            Some(200_000)
        } else {
            ["tapCodeContextWindow", "autocompact"]
                .iter()
                .find_map(|key| settings[*key].as_u64().filter(|n| *n > 0))
        },
        model: settings["model"]
            .as_str()
            .map(str::trim)
            .filter(|model| !model.is_empty())
            .map(str::to_string),
        speed,
    }
}

/// 本機 `settings.json` 中明確覆寫的別名與自訂預設模型（其餘預設別名由 `model-manifest.json` 提供）。
pub fn local_models(claude_dir: &Path) -> Vec<Model> {
    let Some(settings) = std::fs::read_to_string(claude_dir.join("settings.json"))
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
    else {
        return Vec::new();
    };
    let env_val = |key: &str| -> Option<String> {
        settings["env"][key]
            .as_str()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_string)
    };
    let disable_1m = env_val("CLAUDE_CODE_DISABLE_1M_CONTEXT").as_deref() == Some("1");
    let large_window = if disable_1m { 200_000 } else { 1_000_000 };
    let efforts = || -> Vec<Effort> {
        ["low", "medium", "high", "xhigh", "max"]
            .into_iter()
            .map(|id| Effort {
                id: id.into(),
                description: None,
            })
            .collect()
    };
    let fast_speed = || {
        vec![Speed {
            id: "fast".into(),
            name: "Fast".into(),
            description: None,
        }]
    };

    let mut out = Vec::new();
    // 只有當 settings.json 明確設定別名對應環境變數（或禁用 1M 上下文）時，以本機設定覆寫 manifest 的同名別名。
    let overrides = [
        (
            "opus",
            "Opus",
            "适合复杂推理",
            "ANTHROPIC_DEFAULT_OPUS_MODEL",
            large_window,
            true,
        ),
        (
            "sonnet",
            "Sonnet",
            "适合日常编码",
            "ANTHROPIC_DEFAULT_SONNET_MODEL",
            large_window,
            false,
        ),
        (
            "haiku",
            "Haiku",
            "快速、省用量，适合简单任务",
            "ANTHROPIC_DEFAULT_HAIKU_MODEL",
            200_000,
            false,
        ),
        (
            "fable",
            "Fable",
            "适合最难、耗时最长的任务",
            "ANTHROPIC_DEFAULT_FABLE_MODEL",
            large_window,
            false,
        ),
    ];
    for (id, name, note, env_name, window, has_fast) in overrides {
        let resolved = env_val(env_name);
        if resolved.is_some() || (disable_1m && id != "haiku") {
            let description = match &resolved {
                Some(target) => format!("{target} · {note}"),
                None => format!("{name} · {note}"),
            };
            out.push(Model {
                context_window: Some(window),
                id: id.into(),
                name: name.into(),
                description: Some(description),
                efforts: efforts(),
                default_effort: None,
                speeds: if has_fast { fast_speed() } else { Vec::new() },
                default_speed: None,
                resolved,
                min_cli_version: None,
                observed_at: None,
            });
        }
    }

    if let Some(configured) = settings["model"]
        .as_str()
        .map(str::trim)
        .filter(|m| !m.is_empty())
    {
        if !matches!(
            configured,
            "default" | "opus" | "sonnet" | "haiku" | "fable"
        ) && !out.iter().any(|item| item.id == configured)
        {
            let window = if disable_1m {
                200_000
            } else {
                inferred_window(&[configured])
            };
            out.push(Model {
                context_window: Some(window),
                id: configured.into(),
                name: configured.into(),
                description: Some("来自 settings.json".into()),
                efforts: efforts(),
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

pub(super) fn inferred_window(labels: &[&str]) -> u64 {
    let name = labels.join(" ").to_ascii_lowercase();
    if !name.contains("200k")
        && [
            "[1m]",
            "1m context",
            "claude-opus-4-6",
            "claude-opus-5",
            "claude-sonnet-5",
        ]
        .iter()
        .any(|marker| name.contains(marker))
    {
        1_000_000
    } else {
        200_000
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_follow_settings() {
        let directory = tempfile::tempdir().unwrap();
        assert_eq!(
            defaults(directory.path()),
            Defaults::default(),
            "沒有 settings.json"
        );
        let write =
            |text: &str| std::fs::write(directory.path().join("settings.json"), text).unwrap();
        write(r#"{"tapCodeContextWindow":400000,"env":{"CLAUDE_CODE_DISABLE_1M_CONTEXT":"1"}}"#);
        assert_eq!(defaults(directory.path()).context_window, Some(200000));
        write(r#"{"autocompact":400000}"#);
        assert_eq!(defaults(directory.path()).context_window, Some(400000));
        let speed = |text: &str| {
            write(text);
            defaults(directory.path()).speed
        };
        assert_eq!(speed(r#"{"fastMode":true}"#).as_deref(), Some("fast"));
        assert_eq!(speed(r#"{"fastMode":false}"#).as_deref(), Some("standard"));
        assert_eq!(
            speed(r#"{"fastMode":true,"fastModePerSessionOptIn":true}"#).as_deref(),
            Some("standard"),
            "每個會話都從標準開始"
        );
        write(r#"{"model":"opus"}"#);
        assert_eq!(
            defaults(directory.path()),
            Defaults {
                model: Some("opus".into()),
                speed: None,
                context_window: None
            }
        );
    }

    #[test]
    fn local_models_reads_settings_overrides_without_spawning_cli() {
        let directory = tempfile::tempdir().unwrap();
        assert!(local_models(directory.path()).is_empty());
        std::fs::write(
            directory.path().join("settings.json"),
            r#"{"model":"relay/claude-custom","env":{"ANTHROPIC_DEFAULT_OPUS_MODEL":"relay-opus-5"}}"#,
        )
        .unwrap();
        let list = local_models(directory.path());
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].id, "opus");
        assert_eq!(list[0].resolved.as_deref(), Some("relay-opus-5"));
        assert_eq!(list[1].id, "relay/claude-custom");
    }
}
