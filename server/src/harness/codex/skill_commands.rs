//! Codex 的技能與外掛引用以 `$` 送進對話，不當成 CLI 的 `/` 命令執行。

use crate::commands::{self, Command};
use serde_json::Value;
use std::path::{Path, PathBuf};

pub(super) fn collect(
    home: &Path,
    user: Option<&Path>,
    project: &Path,
    found: &mut Vec<Command>,
    budget: &mut usize,
) {
    let config = commands::read_config(&home.join("config.toml"))
        .and_then(|text| text.parse::<toml::Table>().ok())
        .unwrap_or_default();
    let disabled = config
        .get("skills")
        .and_then(|skills| skills.get("config"))
        .and_then(toml::Value::as_array)
        .into_iter()
        .flatten()
        .filter(|entry| entry.get("enabled").and_then(toml::Value::as_bool) == Some(false))
        .filter_map(|entry| entry.get("path").and_then(toml::Value::as_str))
        .map(|entry| {
            entry
                .strip_prefix("~/")
                .and_then(|relative| user.map(|base| base.join(relative)))
                .unwrap_or_else(|| PathBuf::from(entry))
        })
        .filter_map(|path| path.canonicalize().ok())
        .collect::<std::collections::HashSet<_>>();
    let is_disabled = |file: &Path| {
        !disabled.is_empty()
            && file
                .canonicalize()
                .is_ok_and(|file| disabled.contains(&file))
    };
    // 工作目錄向上到工作區根；不跨越 Git 根或登入者自己的家目錄。
    let mut roots = project.ancestors().take(24);
    for root in &mut roots {
        if Some(root) == user || root.parent().is_none() || *budget == 0 {
            break;
        }
        commands::filtered_skills(
            &root.join(".agents/skills"),
            "$",
            found,
            budget,
            is_disabled,
        );
        if root.join(".git").exists() {
            break;
        }
    }
    if let Some(user) = user {
        commands::filtered_skills(
            &user.join(".agents/skills"),
            "$",
            found,
            budget,
            is_disabled,
        );
    }
    let legacy = home.join("skills");
    commands::filtered_skills(&legacy, "$", found, budget, is_disabled);
    commands::filtered_skills(&legacy.join(".system"), "$", found, budget, is_disabled);
    if let Some(plugins) = config.get("plugins").and_then(toml::Value::as_table) {
        for (id, data) in plugins {
            if *budget == 0 {
                break;
            }
            *budget -= 1;
            if data.get("enabled").and_then(toml::Value::as_bool) != Some(true) {
                continue;
            }
            let Some((name, market)) = id.split_once('@') else {
                continue;
            };
            if !commands::valid_command_name(name) || !commands::valid_command_name(market) {
                continue;
            }
            let cache = home.join("plugins/cache").join(market).join(name);
            let Some((root, manifest)) = latest_plugin(&cache, name, budget) else {
                continue;
            };
            // Codex 的選單把短名綁到完整 ID；經 PTY 送文字時使用 Codex 接受的具名連結。
            found.push(Command {
                name: format!("${id}"),
                insert_text: Some(format!("[@{name}](plugin://{id})")),
                description: manifest
                    .pointer("/interface/shortDescription")
                    .or(manifest.get("description"))
                    .and_then(Value::as_str)
                    .map(|description| crate::transcript::keep_head(description, 160)),
                argument_hint: None,
                source: "plugin",
            });
            let skills = &manifest["skills"];
            let relatives = match skills {
                Value::String(path) => vec![path.as_str()],
                Value::Array(paths) => paths.iter().filter_map(Value::as_str).collect(),
                _ => vec!["skills"],
            };
            for relative in relatives {
                if *budget == 0 {
                    break;
                }
                *budget -= 1;
                if let Some(path) = commands::plugin_resource(&root, relative) {
                    commands::plugin_skills(&root, &path, "$", found, budget, is_disabled);
                }
            }
        }
    }
}

fn latest_plugin(cache: &Path, name: &str, budget: &mut usize) -> Option<(PathBuf, Value)> {
    let mut versions = commands::sorted_entries(cache);
    // 一般的版本號按數字比較，不讓 1.9 蓋掉 1.10；非版本命名保持可排序。
    versions.sort_by_cached_key(|path| {
        let label = path
            .file_name()
            .and_then(|label| label.to_str())
            .unwrap_or_default();
        let version = label
            .split('.')
            .map(str::parse::<u64>)
            .collect::<Result<Vec<_>, _>>()
            .ok();
        (version, label.to_string())
    });
    for root in versions.into_iter().rev() {
        if *budget == 0 {
            return None;
        }
        *budget -= 1;
        let Some(manifest) = commands::plugin_resource(&root, ".codex-plugin/plugin.json")
            .and_then(|path| commands::read_json(&path))
        else {
            continue;
        };
        if manifest["name"].as_str() == Some(name) {
            return Some((root, manifest));
        }
    }
    None
}
