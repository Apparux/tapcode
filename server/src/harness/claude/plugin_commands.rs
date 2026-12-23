//! 只讀 Claude Code 已安裝且啟用的命令／技能，不列快取裡沒有啟用的版本。

use crate::commands::{self, Command};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Installation {
    install_path: PathBuf,
    scope: String,
    project_path: Option<PathBuf>,
}

fn priority(entry: &Installation, project: &Path) -> Option<u8> {
    match entry.scope.as_str() {
        "local" | "project"
            if entry
                .project_path
                .as_deref()
                .is_some_and(|root| project.starts_with(root)) =>
        {
            Some(if entry.scope == "local" { 3 } else { 2 })
        }
        "user" => Some(1),
        _ => None,
    }
}

pub(super) fn collect(config: &Path, project: &Path, found: &mut Vec<Command>, budget: &mut usize) {
    let plugins = config.join("plugins");
    let Some(registry) = commands::read_json(&plugins.join("installed_plugins.json")) else {
        return;
    };
    if registry["version"].as_u64() != Some(2) {
        return;
    }
    let Some(installed) = registry["plugins"].as_object() else {
        return;
    };
    let mut enabled = BTreeMap::<String, bool>::new();
    for path in [
        config.join("settings.json"),
        project.join(".claude/settings.json"),
        project.join(".claude/settings.local.json"),
    ] {
        let settings = commands::read_json(&path).unwrap_or_default();
        if let Some(entries) = settings["enabledPlugins"].as_object() {
            enabled.extend(
                entries
                    .iter()
                    .filter_map(|(key, value)| Some((key.clone(), value.as_bool()?))),
            );
        }
    }
    for (id, entries) in installed {
        if *budget == 0 {
            break;
        }
        if enabled.get(id) != Some(&true) {
            continue;
        }
        let Some((namespace, _)) = id.split_once('@') else {
            continue;
        };
        if !commands::valid_command_name(namespace) {
            continue;
        }
        let Ok(entries) = serde_json::from_value::<Vec<Installation>>(entries.clone()) else {
            continue;
        };
        let Some(entry) = entries
            .iter()
            .filter_map(|entry| Some((priority(entry, project)?, entry)))
            .max_by_key(|(rank, _)| *rank)
            .map(|(_, entry)| entry)
        else {
            continue;
        };
        if !entry.install_path.is_absolute() {
            continue;
        }
        let manifest = commands::plugin_resource(&entry.install_path, ".claude-plugin/plugin.json")
            .and_then(|path| commands::read_json(&path))
            .unwrap_or_default();
        let namespace = manifest["name"]
            .as_str()
            .filter(|name| commands::valid_command_name(name))
            .unwrap_or(namespace);
        let prefix = format!("/{namespace}:");
        for kind in ["commands", "skills"] {
            let field = &manifest[kind];
            let listed = match field {
                Value::String(path) => vec![path.as_str()],
                Value::Array(items) => items.iter().filter_map(Value::as_str).collect(),
                _ => vec![],
            };
            // 預設資料夾與 manifest 補充的位置都可用；仍由 API 保持同名只列一次。
            for relative in std::iter::once(kind).chain(listed) {
                if *budget == 0 {
                    return;
                }
                *budget -= 1;
                let Some(path) = commands::plugin_resource(&entry.install_path, relative) else {
                    continue;
                };
                if kind == "commands" {
                    commands::plugin_commands(&entry.install_path, &path, namespace, found, budget);
                } else {
                    commands::plugin_skills(
                        &entry.install_path,
                        &path,
                        &prefix,
                        found,
                        budget,
                        |_| false,
                    );
                }
            }
        }
    }
}
