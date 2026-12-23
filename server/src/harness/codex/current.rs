//! Codex 的 config.toml 現在寫了什麼（共用的寫法見 `crate::agents::current`）。

use crate::agents::{
    current::{file_info, secret_key, Current, Item, Provider, Var},
    host_of, masked,
};
use std::path::Path;

fn string(table: &toml::Table, key: &str) -> Option<String> {
    table
        .get(key)
        .and_then(toml::Value::as_str)
        .map(str::to_string)
}

/// Codex 的 config.toml：用哪個供應者、模型、推理強度、審批與沙箱、自己的 profiles、MCP 服務。
pub fn read(dir: &Path, home: Option<&Path>, service: Vec<Var>) -> Current {
    let path = dir.join("config.toml");
    let mut current = Current {
        file: file_info(&path, home),
        items: Vec::new(),
        env: Vec::new(),
        inherited: service,
        providers: Vec::new(),
        profiles: Vec::new(),
        error: None,
    };
    let text = std::fs::read_to_string(&path).unwrap_or_default();
    let config: toml::Table = match text.parse() {
        Ok(table) => table,
        Err(error) => {
            current.error = Some(format!("config.toml 读不懂：{}", error.message()));
            return current;
        }
    };
    let active_profile = string(&config, "profile");
    let profiles = config.get("profiles").and_then(toml::Value::as_table);
    current.profiles = profiles
        .map(|table| table.keys().cloned().collect())
        .unwrap_or_default();
    // profile 裡寫的蓋過最上層的。
    let setting = |key: &str| -> Option<(String, String)> {
        active_profile
            .as_deref()
            .and_then(|name| {
                profiles
                    .and_then(|table| table.get(name))
                    .and_then(toml::Value::as_table)
                    .and_then(|table| string(table, key))
                    .map(|value| (value, format!("profiles.{name}.{key}")))
            })
            .or_else(|| string(&config, key).map(|value| (value, key.to_string())))
    };
    let chosen = setting("model_provider");
    let chosen_id = chosen
        .as_ref()
        .map_or("openai".to_string(), |(id, _)| id.clone());
    if let Some(providers) = config
        .get("model_providers")
        .and_then(toml::Value::as_table)
    {
        for (id, provider) in providers {
            let Some(table) = provider.as_table() else {
                continue;
            };
            let header = table
                .get("http_headers")
                .and_then(toml::Value::as_table)
                .and_then(|headers| {
                    headers
                        .iter()
                        .find(|(name, _)| secret_key(name))
                        .and_then(|(name, value)| Some((name.clone(), value.as_str()?.to_string())))
                });
            // 清單上的「金鑰從哪裡來」只露最後四個字；表單要的原文另在 bearer_token。
            let key = string(table, "env_key")
                .map(|name| format!("环境变量 {name}"))
                .or_else(|| string(table, "experimental_bearer_token").map(|token| masked(&token)))
                .or_else(|| header.map(|(name, value)| format!("{name} {}", masked(&value))));
            current.providers.push(Provider {
                id: id.clone(),
                name: string(table, "name"),
                host: string(table, "base_url").map(|url| host_of(&url)),
                wire_api: string(table, "wire_api"),
                key,
                base_url: string(table, "base_url"),
                env_key: string(table, "env_key"),
                bearer_token: string(table, "experimental_bearer_token"),
                requires_openai_auth: table
                    .get("requires_openai_auth")
                    .and_then(toml::Value::as_bool),
                auth_managed: table.contains_key("auth")
                    || table.contains_key("gateway_oauth")
                    || ["http_headers", "env_http_headers"].iter().any(|key| {
                        table
                            .get(*key)
                            .and_then(toml::Value::as_table)
                            .is_some_and(|headers| headers.keys().any(|name| secret_key(name)))
                    }),
                active: *id == chosen_id,
            });
        }
    }
    let mut items = Vec::new();
    let mut push = |id: &'static str, label: &'static str, value: String, from: Option<String>| {
        items.push(Item {
            id,
            label,
            value,
            from,
        })
    };
    let provider_text = match current.providers.iter().find(|provider| provider.active) {
        Some(provider) => {
            let mut text = provider.name.clone().unwrap_or_else(|| provider.id.clone());
            if let Some(host) = &provider.host {
                text.push_str(&format!(" · {host}"));
            }
            text
        }
        None if chosen_id == "openai" => "OpenAI（官方）".into(),
        None => chosen_id.clone(),
    };
    push(
        "provider",
        "供应者",
        provider_text,
        chosen.map(|(_, from)| from),
    );
    if let Some((url, from)) = setting("openai_base_url") {
        push("endpoint", "API 地址", url, Some(from));
    }
    let model = setting("model");
    push(
        "model",
        "模型",
        model
            .as_ref()
            .map_or("默认".into(), |(model, _)| model.clone()),
        model.map(|(_, from)| from),
    );
    for (id, label, key) in [
        ("effort", "推理强度", "model_reasoning_effort"),
        ("approval", "审批", "approval_policy"),
        ("sandbox", "沙箱", "sandbox_mode"),
    ] {
        if let Some((value, from)) = setting(key) {
            push(id, label, value, Some(from));
        }
    }
    if let Some(network) = config
        .get("sandbox_workspace_write")
        .and_then(toml::Value::as_table)
        .and_then(|table| table.get("network_access"))
        .and_then(toml::Value::as_bool)
    {
        push(
            "network",
            "沙箱联网",
            if network { "允许" } else { "不允许" }.into(),
            Some("sandbox_workspace_write.network_access".into()),
        );
    }
    if let Some(name) = &active_profile {
        push(
            "profile",
            "选用的 profile",
            name.clone(),
            Some("profile".into()),
        );
    }
    if let Some(servers) = config.get("mcp_servers").and_then(toml::Value::as_table) {
        if !servers.is_empty() {
            push(
                "mcp",
                "MCP 服务",
                servers.keys().cloned().collect::<Vec<_>>().join("、"),
                Some("mcp_servers".into()),
            );
        }
    }
    if let Some((catalog, from)) = setting("model_catalog_json") {
        push("catalog", "模型目录", catalog, Some(from));
    }
    let known = [
        "model",
        "model_provider",
        "model_providers",
        "model_reasoning_effort",
        "approval_policy",
        "sandbox_mode",
        "sandbox_workspace_write",
        "profile",
        "profiles",
        "mcp_servers",
        "model_catalog_json",
        "openai_base_url",
        "projects",
    ];
    let others: Vec<&str> = config
        .keys()
        .map(String::as_str)
        .filter(|key| !known.contains(key))
        .collect();
    if !others.is_empty() {
        push("others", "其他设置", others.join("、"), None);
    }
    current.items = items;
    current
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, name: &str, text: &str) {
        std::fs::write(dir.join(name), text).unwrap();
    }

    #[test]
    fn codex_config_lists_the_providers() {
        let dir = tempfile::tempdir().unwrap();
        write(
            dir.path(),
            "config.toml",
            r#"model = "gpt-6.1-sol"
model_provider = "magpie"
model_reasoning_effort = "high" # 推理
approval_policy = "on-request"

[model_providers.magpie]
name = "Magpie"
base_url = "https://magpie.example/v1"
wire_api = "responses"
experimental_bearer_token = "mp-secret-token-1234"
http_headers = { "X-Api-Key" = "hk-abcdefghijkl", "X-Client" = "tap" }

[model_providers.backup]
base_url = "https://backup.example"
env_key = "BACKUP_KEY"

[profiles.fast]
model = "gpt-6-luna"

[mcp_servers.docs]
command = "docs-mcp"

[projects."/srv/projects/demo"]
trust_level = "trusted"
"#,
        );
        let current = read(dir.path(), None, Vec::new());
        assert!(current.error.is_none(), "{:?}", current.error);
        let item = |id: &str| {
            current
                .items
                .iter()
                .find(|item| item.id == id)
                .map(|item| item.value.clone())
        };
        assert_eq!(item("provider").as_deref(), Some("Magpie · magpie.example"));
        assert_eq!(item("model").as_deref(), Some("gpt-6.1-sol"));
        assert_eq!(item("effort").as_deref(), Some("high"));
        assert_eq!(item("approval").as_deref(), Some("on-request"));
        assert_eq!(item("mcp").as_deref(), Some("docs"));
        assert_eq!(current.profiles, ["fast"]);
        let magpie = current.providers.iter().find(|p| p.id == "magpie").unwrap();
        assert!(magpie.active);
        assert_eq!(magpie.key.as_deref(), Some("••••1234"));
        assert_eq!(
            magpie.base_url.as_deref(),
            Some("https://magpie.example/v1")
        );
        assert_eq!(magpie.bearer_token.as_deref(), Some("mp-secret-token-1234"));
        assert!(magpie.auth_managed);
        let backup = current.providers.iter().find(|p| p.id == "backup").unwrap();
        assert_eq!(backup.key.as_deref(), Some("环境变量 BACKUP_KEY"));
        assert_eq!(backup.env_key.as_deref(), Some("BACKUP_KEY"));
        assert!(!backup.auth_managed);
    }

    #[test]
    fn a_selected_codex_profile_overrides_the_top_level() {
        let dir = tempfile::tempdir().unwrap();
        write(
            dir.path(),
            "config.toml",
            "model = \"gpt-6.1-sol\"\nprofile = \"fast\"\n[profiles.fast]\nmodel = \"gpt-6-luna\"\nmodel_provider = \"backup\"\n",
        );
        let current = read(dir.path(), None, Vec::new());
        let model = current
            .items
            .iter()
            .find(|item| item.id == "model")
            .unwrap();
        assert_eq!(model.value, "gpt-6-luna");
        assert_eq!(model.from.as_deref(), Some("profiles.fast.model"));
        let provider = current
            .items
            .iter()
            .find(|item| item.id == "provider")
            .unwrap();
        assert_eq!(provider.value, "backup");
        write(dir.path(), "config.toml", "model = \n");
        assert!(read(dir.path(), None, Vec::new()).error.is_some());
    }
}
