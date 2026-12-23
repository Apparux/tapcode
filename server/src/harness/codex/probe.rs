//! Codex 的「测试」連到哪裡（共用的測法見 `crate::agents::probe`）。

use crate::agents::probe::{present, Api, Key, Target};

/// 內建的 openai 供應者用 API 金鑰時的地址，與 ChatGPT 帳號的地址。
const OPENAI: &str = "https://api.openai.com/v1";
const CHATGPT: &str = "https://chatgpt.com/backend-api/codex";

/// 一個表裡的字串對照（`http_headers`、`query_params`）。
fn string_pairs(value: Option<&toml::Value>) -> Vec<(String, String)> {
    value
        .and_then(toml::Value::as_table)
        .map(|table| {
            table
                .iter()
                .filter_map(|(name, value)| Some((name.clone(), value.as_str()?.to_string())))
                .collect()
        })
        .unwrap_or_default()
}

/// Codex：`config` 是 config.toml 的內容，`provider` 是選定的供應者（`None` 是內建的 openai），`env` 是它
/// 啟動時看到的環境變數。
pub fn target(
    config: &str,
    provider: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Target {
    let table = config.parse::<toml::Table>().unwrap_or_default();
    let Some(id) = provider.filter(|id| *id != "openai") else {
        let base = table
            .get("openai_base_url")
            .and_then(toml::Value::as_str)
            .map(str::to_string)
            .or_else(|| present(env("OPENAI_BASE_URL")))
            .unwrap_or_else(|| OPENAI.into());
        return match present(env("OPENAI_API_KEY")) {
            Some(key) => Target::Listing {
                api: Api::OpenAi,
                base,
                key: Key::Bearer(key),
                headers: Vec::new(),
                query: Vec::new(),
            },
            // ChatGPT 帳號（或 `codex login --api-key` 存在 auth.json 的）：照帳號的方式看。
            None => Target::Account {
                base: CHATGPT.into(),
            },
        };
    };
    let Some(settings) = table
        .get("model_providers")
        .and_then(|providers| providers.get(id))
        .and_then(toml::Value::as_table)
    else {
        return Target::Broken(format!("config.toml 中未定义供应者 {id}"));
    };
    let text = |name: &str| {
        settings
            .get(name)
            .and_then(toml::Value::as_str)
            .map(str::to_string)
    };
    if settings
        .get("requires_openai_auth")
        .and_then(toml::Value::as_bool)
        == Some(true)
    {
        return Target::Account {
            base: text("base_url").unwrap_or_else(|| CHATGPT.into()),
        };
    }
    let Some(base) = present(text("base_url")) else {
        return Target::Broken(format!("供应者 {id} 未设置 base_url"));
    };
    let key = if let Some(token) = present(text("experimental_bearer_token")) {
        Key::Bearer(token)
    } else if let Some(name) = present(text("env_key")) {
        match present(env(&name)) {
            Some(key) => Key::Bearer(key),
            None => return Target::Broken(format!("未设置环境变量 {name}（供应者 {id} 的密钥）")),
        }
    } else {
        Key::None
    };
    let mut headers = string_pairs(settings.get("http_headers"));
    for (header, name) in string_pairs(settings.get("env_http_headers")) {
        if let Some(value) = present(env(&name)) {
            headers.push((header, value));
        }
    }
    Target::Listing {
        api: Api::OpenAi,
        base,
        key,
        headers,
        query: string_pairs(settings.get("query_params")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let map: HashMap<String, String> = pairs
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect();
        move |name: &str| map.get(name).cloned()
    }

    #[test]
    fn codex_follows_the_provider_in_its_config() {
        let config = r#"
model_provider = "magpie"
[model_providers.magpie]
name = "magpie"
base_url = "http://127.0.0.1:3425/v1"
wire_api = "responses"
experimental_bearer_token = "tok"
http_headers = { "X-Client" = "codex" }
[model_providers.keyed]
base_url = "https://relay.example/v1"
env_key = "RELAY_KEY"
query_params = { "api-version" = "2025-01-01" }
env_http_headers = { "X-Team" = "TEAM_ID" }
[model_providers.account]
base_url = "https://chatgpt.com/backend-api/codex"
requires_openai_auth = true
"#;
        assert_eq!(
            target(config, Some("magpie"), env(&[])),
            Target::Listing {
                api: Api::OpenAi,
                base: "http://127.0.0.1:3425/v1".into(),
                key: Key::Bearer("tok".into()),
                headers: vec![("X-Client".into(), "codex".into())],
                query: Vec::new(),
            }
        );
        assert_eq!(
            target(
                config,
                Some("keyed"),
                env(&[("RELAY_KEY", "k"), ("TEAM_ID", "t")])
            ),
            Target::Listing {
                api: Api::OpenAi,
                base: "https://relay.example/v1".into(),
                key: Key::Bearer("k".into()),
                headers: vec![("X-Team".into(), "t".into())],
                query: vec![("api-version".into(), "2025-01-01".into())],
            }
        );
        assert_eq!(
            target(config, Some("keyed"), env(&[])),
            Target::Broken("未设置环境变量 RELAY_KEY（供应者 keyed 的密钥）".into())
        );
        assert!(matches!(
            target(config, Some("account"), env(&[])),
            Target::Account { .. }
        ));
        assert_eq!(
            target(config, Some("nope"), env(&[])),
            Target::Broken("config.toml 中未定义供应者 nope".into())
        );
        // 內建的 openai：有 OPENAI_API_KEY 就問清單，沒有就是 ChatGPT 帳號。
        assert!(matches!(
            target("", None, env(&[("OPENAI_API_KEY", "sk")])),
            Target::Listing { ref base, .. } if base == OPENAI
        ));
        assert_eq!(
            target("", None, env(&[])),
            Target::Account {
                base: CHATGPT.into()
            }
        );
    }
}
