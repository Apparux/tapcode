//! Claude Code 的 settings.json 現在寫了什麼（共用的寫法見 `crate::agents::current`）。
//!
//! Claude Code 啟動時把 settings.json 的 `env` 寫進自己的環境變數，蓋過啟動時帶進來的同名變數
//! （實測：同時給兩個 ANTHROPIC_BASE_URL，連的是 settings.json 那個）。所以配置裡跟它同名的
//! 變數不會生效，畫面上照這份清單標出來。

use crate::agents::{
    current::{file_info, plain, Current, Item, Var},
    host_of,
};
use serde_json::{Map, Value};
use std::path::Path;

/// Claude Code 的 settings.json：認證、接到哪裡、模型與模型對應、代理、權限、更新頻道，以及
/// `env` 的每一個變數。
pub fn read(dir: &Path, home: Option<&Path>, service: Vec<Var>) -> Current {
    let path = dir.join("settings.json");
    let mut current = Current {
        file: file_info(&path, home),
        items: Vec::new(),
        env: Vec::new(),
        inherited: service,
        providers: Vec::new(),
        profiles: Vec::new(),
        error: None,
    };
    let settings = match std::fs::read_to_string(&path) {
        Ok(text) => match serde_json::from_str::<Value>(&text) {
            Ok(value) if value.is_object() => value,
            Ok(_) => {
                current.error = Some("settings.json 不是一个 JSON 对象".into());
                return current;
            }
            Err(error) => {
                current.error = Some(format!("settings.json 读不懂：{error}"));
                return current;
            }
        },
        Err(_) => Value::Object(Map::new()),
    };
    let env: Vec<(String, String)> = settings["env"]
        .as_object()
        .map(|env| {
            env.iter()
                .map(|(name, value)| {
                    let value = match value {
                        Value::String(text) => text.clone(),
                        other => other.to_string(),
                    };
                    (name.clone(), value)
                })
                .collect()
        })
        .unwrap_or_default();
    current.env = env.iter().map(|(name, value)| plain(name, value)).collect();
    // 一個變數：先看 settings.json 的 env（它蓋過別的），再看服務的環境變數。
    let lookup = |name: &str| -> Option<(String, String)> {
        env.iter()
            .find(|(key, value)| key == name && !value.trim().is_empty())
            .map(|(_, value)| (value.clone(), format!("env {name}")))
            .or_else(|| {
                current
                    .inherited
                    .iter()
                    .find(|item| item.name == name)
                    .map(|item| (item.value.clone(), format!("服务的环境变量 {name}")))
            })
    };
    let mut items = Vec::new();
    let mut push = |id: &'static str, label: &'static str, value: String, from: Option<String>| {
        items.push(Item {
            id,
            label,
            value,
            from,
        })
    };
    // 認證：Claude Code 依序看 Auth Token、API Key、apiKeyHelper、長期令牌，最後是 /login 的帳號。
    let auth = [
        ("ANTHROPIC_AUTH_TOKEN", "Auth Token"),
        ("ANTHROPIC_API_KEY", "API Key"),
    ]
    .iter()
    .find_map(|(name, label)| lookup(name).map(|(value, from)| (label.to_string(), value, from)))
    .map(|(label, _, from)| (label, Some(from)))
    .or_else(|| {
        settings["apiKeyHelper"].as_str().map(|command| {
            (
                "apiKeyHelper 命令".to_string(),
                Some(format!("apiKeyHelper {command}")),
            )
        })
    })
    .or_else(|| {
        lookup("CLAUDE_CODE_OAUTH_TOKEN").map(|(_, from)| ("长期令牌".to_string(), Some(from)))
    })
    .unwrap_or_else(|| ("登录的账号（/login）".into(), None));
    push("auth", "认证", auth.0, auth.1);
    match lookup("ANTHROPIC_BASE_URL") {
        Some((url, from)) => push("endpoint", "API 地址", url, Some(from)),
        None => push("endpoint", "API 地址", "官方".into(), None),
    }
    let model = settings["model"]
        .as_str()
        .map(|model| (model.to_string(), Some("model".to_string())))
        .or_else(|| lookup("ANTHROPIC_MODEL").map(|(model, from)| (model, Some(from))))
        .unwrap_or_else(|| ("默认".into(), None));
    push("model", "模型", model.0, model.1);
    for (id, label, name) in [
        ("opus", "Opus 对应", "ANTHROPIC_DEFAULT_OPUS_MODEL"),
        ("sonnet", "Sonnet 对应", "ANTHROPIC_DEFAULT_SONNET_MODEL"),
        ("haiku", "Haiku 对应", "ANTHROPIC_DEFAULT_HAIKU_MODEL"),
        ("fable", "Fable 对应", "ANTHROPIC_DEFAULT_FABLE_MODEL"),
        ("subagent", "子代理模型", "CLAUDE_CODE_SUBAGENT_MODEL"),
    ] {
        if let Some((value, from)) = lookup(name) {
            push(id, label, value, Some(from));
        }
    }
    if let Some((value, from)) = ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "ALL_PROXY"]
        .iter()
        .find_map(|name| lookup(name))
    {
        push("proxy", "代理", host_of(&value), Some(from));
    }
    let permissions = &settings["permissions"];
    if permissions.is_object() {
        let count = |key: &str| permissions[key].as_array().map_or(0, Vec::len);
        let mut parts = Vec::new();
        if let Some(mode) = permissions["defaultMode"].as_str() {
            parts.push(format!("默认 {mode}"));
        }
        for (key, label) in [("allow", "允许"), ("ask", "询问"), ("deny", "拒绝")] {
            if count(key) > 0 {
                parts.push(format!("{label} {} 条", count(key)));
            }
        }
        if !parts.is_empty() {
            push(
                "permissions",
                "权限",
                parts.join(" · "),
                Some("permissions".into()),
            );
        }
    }
    push(
        "channel",
        "更新频道",
        settings["autoUpdatesChannel"]
            .as_str()
            .unwrap_or("latest")
            .to_string(),
        settings["autoUpdatesChannel"]
            .is_string()
            .then(|| "autoUpdatesChannel".to_string()),
    );
    // 其他設定只寫鍵名（主題、插件、狀態列…，跟連到哪裡無關）。
    let known = [
        "env",
        "model",
        "permissions",
        "autoUpdatesChannel",
        "apiKeyHelper",
        "$schema",
    ];
    let others: Vec<&str> = settings
        .as_object()
        .map(|map| {
            map.keys()
                .map(String::as_str)
                .filter(|key| !known.contains(key))
                .collect()
        })
        .unwrap_or_default();
    if !others.is_empty() {
        push("others", "其他设置", others.join("、"), None);
    }
    current.items = items;
    current
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::current::{inherited, var};

    fn write(dir: &Path, name: &str, text: &str) {
        std::fs::write(dir.join(name), text).unwrap();
    }

    #[test]
    fn claude_settings_are_listed_with_secrets_cut() {
        let dir = tempfile::tempdir().unwrap();
        write(
            dir.path(),
            "settings.json",
            r#"{"model":"opus","env":{"CLAUDE_CODE_OAUTH_TOKEN":"sk-ant-oat01-abcdefgh9876","ANTHROPIC_DEFAULT_HAIKU_MODEL":"glm-4.6-air","DISABLE_TELEMETRY":"1"},
               "permissions":{"defaultMode":"acceptEdits","allow":["Bash(ls)"]},"theme":"dark","apiKeyHelper":"/usr/bin/key-helper"}"#,
        );
        let service = inherited(
            [
                (
                    "ANTHROPIC_BASE_URL".to_string(),
                    "https://relay.example/v1".to_string(),
                ),
                ("HOME".to_string(), "/root".to_string()),
                ("TAP_CODE_DATA".to_string(), "/x".to_string()),
            ]
            .into_iter(),
            &["ANTHROPIC_", "CLAUDE_"],
        );
        let current = read(dir.path(), Some(dir.path().parent().unwrap()), service);
        let item = |id: &str| {
            current
                .items
                .iter()
                .find(|item| item.id == id)
                .map(|item| item.value.clone())
        };
        // apiKeyHelper 排在長期令牌前面（Claude Code 先用它）。
        assert_eq!(item("auth").as_deref(), Some("apiKeyHelper 命令"));
        // 地址是服務的環境變數給的。
        assert_eq!(
            item("endpoint").as_deref(),
            Some("https://relay.example/v1")
        );
        assert_eq!(item("model").as_deref(), Some("opus"));
        assert_eq!(item("haiku").as_deref(), Some("glm-4.6-air"));
        assert_eq!(
            item("permissions").as_deref(),
            Some("默认 acceptEdits · 允许 1 条")
        );
        assert_eq!(item("channel").as_deref(), Some("latest"));
        assert_eq!(item("others").as_deref(), Some("theme"));
        assert_eq!(current.inherited.len(), 1);
        let token = current
            .env
            .iter()
            .find(|var| var.name == "CLAUDE_CODE_OAUTH_TOKEN")
            .unwrap();
        // 照實給值，只標出像金鑰。
        assert!(token.secret);
        assert_eq!(token.value, "sk-ant-oat01-abcdefgh9876");
        assert!(current.file.path.ends_with("settings.json"));
        // 配置卡片上的才遮：名稱看不出來、值是常見金鑰開頭的也遮起來。
        assert_eq!(var("GH_PAT", "ghp_abcdefghijklmnop").value, "••••mnop");
        assert_eq!(var("DB_PASSWORD", "hunter2-long-pass").value, "••••pass");
    }

    #[test]
    fn claude_without_settings_follows_the_login() {
        let dir = tempfile::tempdir().unwrap();
        let current = read(dir.path(), None, Vec::new());
        assert!(!current.file.exists);
        assert_eq!(current.items[0].value, "登录的账号（/login）");
        assert_eq!(current.items[1].value, "官方");
        write(dir.path(), "settings.json", "{not json");
        assert!(read(dir.path(), None, Vec::new())
            .error
            .unwrap()
            .starts_with("settings.json 读不懂"));
    }
}
