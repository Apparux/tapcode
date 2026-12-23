//! Claude Code 的登入狀態（`claude auth status --json`；共用的跑法見 `crate::agents::checks`）。

use crate::agents::checks::Auth;
use serde_json::Value;

/// `claude auth status --json`：登入了沒有、用什麼方式（訂閱帳號、長期令牌、API Key），經哪裡
/// （Bedrock、Vertex 這類第三方）。
pub fn read(stdout: &str) -> Option<Auth> {
    let value: Value = serde_json::from_str(stdout.trim()).ok()?;
    let logged = value["loggedIn"].as_bool()?;
    if !logged {
        return Some(Auth {
            ok: false,
            text: "未登录".into(),
        });
    }
    let method = match value["authMethod"].as_str().unwrap_or_default() {
        "oauth_token" => "长期令牌".to_string(),
        "claude.ai" | "claudeai" | "oauth" => "Claude 账号".to_string(),
        "api_key" | "apiKey" | "api-key" => "API Key".to_string(),
        "" => String::new(),
        other => other.to_string(),
    };
    let provider = match value["apiProvider"].as_str().unwrap_or("firstParty") {
        "firstParty" => String::new(),
        "bedrock" => "经 Amazon Bedrock".into(),
        "vertex" => "经 Google Vertex".into(),
        "foundry" => "经 Microsoft Foundry".into(),
        other => format!("经 {other}"),
    };
    let detail = [method, provider]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("，");
    Some(Auth {
        ok: true,
        text: if detail.is_empty() {
            "已登录".into()
        } else {
            format!("已登录（{detail}）")
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn login_status_says_how_it_is_signed_in() {
        let claude =
            read(r#"{"loggedIn":true,"authMethod":"oauth_token","apiProvider":"firstParty"}"#)
                .unwrap();
        assert_eq!(
            claude,
            Auth {
                ok: true,
                text: "已登录（长期令牌）".into()
            }
        );
        assert_eq!(
            read(r#"{"loggedIn":true,"authMethod":"api_key","apiProvider":"bedrock"}"#)
                .unwrap()
                .text,
            "已登录（API Key，经 Amazon Bedrock）"
        );
        assert!(!read(r#"{"loggedIn":false}"#).unwrap().ok);
        assert_eq!(read("not json"), None);
    }
}
