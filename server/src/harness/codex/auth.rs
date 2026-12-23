//! Codex 的登入狀態（`codex login status`；共用的跑法見 `crate::agents::checks`）。

use crate::agents::checks::{tail, Auth};

/// `codex login status`：「Logged in using ChatGPT」「Logged in using an API key」「Not logged in」。
/// 設了自訂的模型供應者（`provider`）時照它寫：它自己帶金鑰，沒登入也能用。
pub fn read(output: &str, provider: Option<&str>) -> Auth {
    if let Some(provider) = provider {
        return Auth {
            ok: true,
            text: format!("用 config.toml 的供应者 {provider}"),
        };
    }
    let line = output
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or_default();
    let lower = line.to_ascii_lowercase();
    if lower.starts_with("logged in") {
        let how = if lower.contains("chatgpt") {
            "ChatGPT 账号"
        } else if lower.contains("api key") {
            "API Key"
        } else {
            ""
        };
        return Auth {
            ok: true,
            text: if how.is_empty() {
                "已登录".into()
            } else {
                format!("已登录（{how}）")
            },
        };
    }
    Auth {
        ok: false,
        text: if lower.contains("not logged in") || line.is_empty() {
            "未登录".into()
        } else {
            tail(line, 120)
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn login_status_says_how_it_is_signed_in() {
        assert_eq!(
            read("Logged in using ChatGPT\n", None),
            Auth {
                ok: true,
                text: "已登录（ChatGPT 账号）".into()
            }
        );
        assert!(!read("Not logged in\n", None).ok);
        // 自訂的供應者自己帶金鑰：沒登入也能用。
        assert_eq!(
            read("Not logged in\n", Some("magpie")).text,
            "用 config.toml 的供应者 magpie"
        );
    }
}
