//! Claude Code 的「测试」連到哪裡（共用的測法見 `crate::agents::probe`）。

use crate::agents::probe::{present, truthy, Api, Key, Target};

/// 官方的地址（沒設 ANTHROPIC_BASE_URL 時）。
const ANTHROPIC: &str = "https://api.anthropic.com";

/// Claude Code：`env` 是它啟動時看到的環境變數（settings.json 的 env 蓋過配置的，配置的蓋過服務的）。
/// 第三方 > `ANTHROPIC_AUTH_TOKEN` > `ANTHROPIC_API_KEY` > 帳號（長期令牌、訂閱登入、apiKeyHelper）。
pub fn target(env: impl Fn(&str) -> Option<String>) -> Target {
    for (name, label) in [
        ("CLAUDE_CODE_USE_BEDROCK", "Amazon Bedrock"),
        ("CLAUDE_CODE_USE_VERTEX", "Google Vertex"),
        ("CLAUDE_CODE_USE_FOUNDRY", "Microsoft Foundry"),
    ] {
        if truthy(env(name)) {
            return Target::ThirdParty(label.into());
        }
    }
    let base = present(env("ANTHROPIC_BASE_URL")).unwrap_or_else(|| ANTHROPIC.into());
    let key = if let Some(token) = present(env("ANTHROPIC_AUTH_TOKEN")) {
        Key::Bearer(token)
    } else if let Some(key) = present(env("ANTHROPIC_API_KEY")) {
        Key::ApiKey(key)
    } else {
        return Target::Account { base };
    };
    Target::Listing {
        api: Api::Anthropic,
        base,
        key,
        headers: Vec::new(),
        query: Vec::new(),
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
    fn claude_follows_the_variables_it_would_start_with() {
        assert_eq!(
            target(env(&[
                ("ANTHROPIC_BASE_URL", "https://relay.example/api"),
                ("ANTHROPIC_AUTH_TOKEN", "tok"),
                ("ANTHROPIC_API_KEY", "sk-ant"),
            ])),
            Target::Listing {
                api: Api::Anthropic,
                base: "https://relay.example/api".into(),
                key: Key::Bearer("tok".into()),
                headers: Vec::new(),
                query: Vec::new(),
            }
        );
        assert!(matches!(
            target(env(&[("ANTHROPIC_API_KEY", "sk-ant")])),
            Target::Listing { key: Key::ApiKey(_), ref base, .. } if base == ANTHROPIC
        ));
        // 長期令牌、訂閱登入：只看連不連得上官方地址。
        assert_eq!(
            target(env(&[("CLAUDE_CODE_OAUTH_TOKEN", "oat")])),
            Target::Account {
                base: ANTHROPIC.into()
            }
        );
        assert_eq!(
            target(env(&[("CLAUDE_CODE_USE_BEDROCK", "1")])),
            Target::ThirdParty("Amazon Bedrock".into())
        );
        // 空的變數不算。
        assert!(matches!(
            target(env(&[("ANTHROPIC_AUTH_TOKEN", "  ")])),
            Target::Account { .. }
        ));
    }
}
