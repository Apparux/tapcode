//! 設定 → Agent 的「测试」：不送任何內容給模型，只問自訂中轉／相容供應者連不連得上、有哪些模型。
//!
//! - 用中轉或第三方相容地址：照 CLI 啟動時會用的地址與金鑰查模型清單（Anthropic 的 `GET /v1/models`、
//!   OpenAI 相容的 `GET /models`），連得上、金鑰有效、有哪些模型一次知道。
//! - 指向官方網域（API 金鑰或帳號登入）：為降低風控，後端不直接以 `reqwest` 探測官方介面，只由 CLI 檢查
//!   登入狀態與模型清單（見 `sessions/checks.rs`）。
//! - Bedrock、Vertex 這類第三方：這裡不測連線，只看 CLI 的登入狀態。
//!
//! 各 CLI 照它的設定連到哪裡、用哪個金鑰在它的外掛（harness/ 的 `Cli::probe_target`：Claude Code 見
//! `harness/claude/probe.rs`，Codex 見 `harness/codex/probe.rs`）；這裡是共用的測法。

use serde_json::Value;
use std::time::{Duration, Instant};

const CONNECT: Duration = Duration::from_secs(10);
const TOTAL: Duration = Duration::from_secs(20);
/// 錯誤說明最多留幾個字（供應者回的訊息可能很長）。
const MESSAGE_CHARS: usize = 200;
/// 官方供應商網域：為降低風控，後端不直接用 `reqwest` 探測這些主機。
const OFFICIAL_DOMAINS: &[&str] = &[
    "anthropic.com",
    "claude.ai",
    "claude.com",
    "openai.com",
    "chatgpt.com",
    "googleapis.com",
    "antigravity.google",
];

/// 金鑰怎麼帶：Anthropic 的 API key 放 `x-api-key`，其他（令牌、OpenAI 相容的金鑰）放 `Authorization: Bearer`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Key {
    ApiKey(String),
    Bearer(String),
    None,
}

/// 模型清單照哪一種寫法問。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Api {
    Anthropic,
    OpenAi,
}

/// 照設定與環境變數算出來的：測試要連到哪裡、怎麼測。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    /// 用金鑰問模型清單。
    Listing {
        api: Api,
        base: String,
        key: Key,
        headers: Vec<(String, String)>,
        query: Vec<(String, String)>,
    },
    /// 帳號登入：只看連不連得上 `base`。
    Account { base: String },
    /// 第三方（Bedrock、Vertex…）：不測連線。
    ThirdParty(String),
    /// 設定本身有問題（找不到供應者、沒設金鑰的環境變數）：照實說。
    Broken(String),
}

pub(crate) fn truthy(value: Option<String>) -> bool {
    value.is_some_and(|value| matches!(value.trim(), "1" | "true" | "yes" | "on"))
}

pub(crate) fn present(value: Option<String>) -> Option<String> {
    value
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// 網址的主機（給頁面寫「已连上 …」）。
pub fn host(base: &str) -> String {
    let rest = base.split_once("://").map_or(base, |(_, rest)| rest);
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    authority
        .rsplit_once('@')
        .map_or(authority, |(_, host)| host)
        .to_string()
}

fn hostname(base: &str) -> Option<String> {
    let trimmed = base.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 沒有 scheme 的 `host:port/path` 直接交給 Url::parse 會把 host 誤當 scheme，先補上 https://。
    let candidate = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    reqwest::Url::parse(&candidate)
        .ok()?
        .host_str()
        .map(|value| value.trim_end_matches('.').to_ascii_lowercase())
        .filter(|value| !value.is_empty())
}

/// 目標位址是否為官方供應商網域（含子網域）。命中時後端不發起直連 HTTP 探測以降低風控。
pub fn is_official_host(base: &str) -> bool {
    let Some(host) = hostname(base) else {
        return false;
    };
    OFFICIAL_DOMAINS.iter().any(|domain| {
        host == *domain
            || host
                .strip_suffix(domain)
                .is_some_and(|prefix| prefix.ends_with('.'))
    })
}

/// 模型清單的網址：Anthropic 是 `<base>/v1/models`（base 已經以 /v1 結尾的不重複），OpenAI 相容的是
/// `<base>/models`（Codex 的 base_url 本來就寫到 /v1）。
pub fn models_url(api: Api, base: &str) -> String {
    let base = base.trim_end_matches('/');
    match api {
        Api::Anthropic if base.ends_with("/v1") => format!("{base}/models?limit=1000"),
        Api::Anthropic => format!("{base}/v1/models?limit=1000"),
        Api::OpenAi => format!("{base}/models"),
    }
}

/// 回應裡的模型（`data` 或 `models` 陣列，每一個的 `id`；沒有 `id` 的看 `slug`、`name`）。
pub fn parse_models(body: &str) -> Option<Vec<String>> {
    let value: Value = serde_json::from_str(body).ok()?;
    let list = value["data"]
        .as_array()
        .or_else(|| value["models"].as_array())
        .or_else(|| value.as_array())?;
    let mut models: Vec<String> = list
        .iter()
        .filter_map(|model| {
            ["id", "slug", "name"]
                .into_iter()
                .find_map(|key| model[key].as_str())
                .map(str::to_string)
        })
        .filter(|id| !id.is_empty())
        .collect();
    models.dedup();
    Some(models)
}

/// 錯誤回應裡的說明（`error.message`、`message`、`detail`），太長的截掉；不是 JSON 的不放（多半是網頁）。
fn error_message(body: &str) -> Option<String> {
    let value: Value = serde_json::from_str(body).ok()?;
    let text = [
        &value["error"]["message"],
        &value["error"],
        &value["message"],
        &value["detail"],
    ]
    .into_iter()
    .find_map(Value::as_str)?
    .trim()
    .to_string();
    (!text.is_empty()).then(|| text.chars().take(MESSAGE_CHARS).collect())
}

/// 問模型清單的結果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Listed {
    pub ok: bool,
    pub text: String,
    pub ms: u64,
    pub models: Vec<String>,
    /// 能用但要注意的（不提供模型清單時，金鑰是否有效還不知道）。
    pub warning: Option<String>,
}

/// 照 HTTP 狀態與內容整理成結果。
pub fn listed(status: u16, body: &str, ms: u64) -> Listed {
    let message = error_message(body);
    let with = |text: String| match &message {
        Some(message) => format!("{text}：{message}"),
        None => text,
    };
    match status {
        200..=299 => match parse_models(body) {
            Some(models) => Listed {
                ok: true,
                text: "连接正常".into(),
                ms,
                models,
                warning: None,
            },
            None => Listed {
                ok: true,
                text: "连接正常".into(),
                ms,
                models: Vec::new(),
                warning: Some("模型列表的格式无法识别".into()),
            },
        },
        401 | 403 => Listed {
            ok: false,
            text: with(format!("密钥无效或无权访问（HTTP {status}）")),
            ms,
            models: Vec::new(),
            warning: None,
        },
        404 | 405 => Listed {
            ok: true,
            text: "已连上".into(),
            ms,
            models: Vec::new(),
            warning: Some(format!(
                "该地址不提供模型列表（HTTP {status}），尚未确认密钥是否有效"
            )),
        },
        _ => Listed {
            ok: false,
            text: with(format!("供应者返回错误（HTTP {status}）")),
            ms,
            models: Vec::new(),
            warning: None,
        },
    }
}

/// 連不上時的說明。
fn unreachable(host: &str, error: &reqwest::Error) -> String {
    let reason = if error.is_timeout() {
        "连接超时".to_string()
    } else if error.is_connect() {
        // 拒絕連線、找不到主機、憑證不對都在這裡，原因照最底層的錯誤寫。
        let mut source: &dyn std::error::Error = error;
        while let Some(next) = source.source() {
            source = next;
        }
        format!("无法建立连接（{source}）")
    } else {
        error.to_string()
    };
    format!("无法连接 {host}：{reason}")
}

/// 測試用的連線：照 CLI 會用的代理（`env` 裡的 HTTPS_PROXY、ALL_PROXY、HTTP_PROXY 與 NO_PROXY），
/// 並自動繞過本機、區域網與 Tailscale 位址。
pub fn client(env: impl Fn(&str) -> Option<String>) -> reqwest::Client {
    let builder = reqwest::Client::builder()
        .connect_timeout(CONNECT)
        .timeout(TOTAL);
    crate::net_proxy::apply_proxy_from(builder, env)
        .build()
        .unwrap_or_default()
}

/// 用金鑰問模型清單（不送任何內容給模型）；目標為官方網域時直接略過，不發出請求。
pub async fn list(
    client: &reqwest::Client,
    api: Api,
    base: &str,
    key: &Key,
    headers: &[(String, String)],
    query: &[(String, String)],
) -> Listed {
    if is_official_host(base) {
        return Listed {
            ok: true,
            text: "已跳过官方直连探测".into(),
            ms: 0,
            models: Vec::new(),
            warning: Some(
                "为降低风控，后端不直接探测官方接口，请使用中转地址或在会话中由 CLI 连接".into(),
            ),
        };
    }
    let mut request = client.get(models_url(api, base)).query(query);
    request = match (api, key) {
        (_, Key::ApiKey(key)) => request.header("x-api-key", key),
        (_, Key::Bearer(token)) => request.bearer_auth(token),
        (_, Key::None) => request,
    };
    if api == Api::Anthropic {
        request = request.header("anthropic-version", "2023-06-01");
    }
    for (name, value) in headers {
        request = request.header(name, value);
    }
    let start = Instant::now();
    match request.send().await {
        Ok(response) => {
            let status = response.status().as_u16();
            let body = response.text().await.unwrap_or_default();
            listed(status, &body, start.elapsed().as_millis() as u64)
        }
        Err(error) => Listed {
            ok: false,
            text: unreachable(&host(base), &error),
            ms: start.elapsed().as_millis() as u64,
            models: Vec::new(),
            warning: None,
        },
    }
}

/// 連不連得上（不帶金鑰，任何 HTTP 回應都算連上）：只對非官方自訂位址使用，官方網域一律拒絕直連。
pub async fn reach(client: &reqwest::Client, base: &str) -> Result<u64, String> {
    if is_official_host(base) {
        return Err("为降低风控，后端不直接探测官方接口".into());
    }
    let start = Instant::now();
    match client.get(base).send().await {
        Ok(_) => Ok(start.elapsed().as_millis() as u64),
        Err(error) => Err(unreachable(&host(base), &error)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_lists_and_errors_are_read_from_the_response() {
        assert_eq!(
            models_url(Api::Anthropic, "https://api.anthropic.com/"),
            "https://api.anthropic.com/v1/models?limit=1000"
        );
        assert_eq!(
            models_url(Api::Anthropic, "https://relay.example/v1"),
            "https://relay.example/v1/models?limit=1000"
        );
        assert_eq!(
            models_url(Api::OpenAi, "http://127.0.0.1:3425/v1"),
            "http://127.0.0.1:3425/v1/models"
        );
        let anthropic = r#"{"data":[{"type":"model","id":"claude-opus-5-5","display_name":"Claude Opus 5.5"},{"type":"model","id":"claude-haiku-5-5"}],"has_more":false}"#;
        let ok = listed(200, anthropic, 120);
        assert!(ok.ok && ok.warning.is_none());
        assert_eq!(ok.models, ["claude-opus-5-5", "claude-haiku-5-5"]);
        assert_eq!(
            listed(200, r#"{"object":"list","data":[{"id":"gpt-6.1-sol"}]}"#, 1).models,
            ["gpt-6.1-sol"]
        );
        assert_eq!(
            listed(200, r#"{"models":[{"slug":"sub2/gpt-6.1-sol"}]}"#, 1).models,
            ["sub2/gpt-6.1-sol"]
        );
        let denied = listed(
            401,
            r#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#,
            1,
        );
        assert!(!denied.ok);
        assert_eq!(
            denied.text,
            "密钥无效或无权访问（HTTP 401）：invalid x-api-key"
        );
        // 不提供清單：連上了，但金鑰還沒確認。
        let missing = listed(404, "<html>not found</html>", 1);
        assert!(missing.ok && missing.models.is_empty());
        assert_eq!(missing.text, "已连上");
        assert!(missing.warning.unwrap().contains("HTTP 404"));
        assert_eq!(
            listed(502, r#"{"error":"upstream down"}"#, 1).text,
            "供应者返回错误（HTTP 502）：upstream down"
        );
        assert!(listed(200, "not json", 1).warning.is_some());
    }

    #[test]
    fn hosts_are_shown_without_paths_or_passwords() {
        assert_eq!(host("http://127.0.0.1:3425/v1"), "127.0.0.1:3425");
        assert_eq!(host("https://user:pw@relay.example/api"), "relay.example");
        assert_eq!(host("relay.example"), "relay.example");
    }

    #[tokio::test]
    async fn official_hosts_are_detected_and_never_probed_directly() {
        for url in [
            "https://api.anthropic.com",
            "https://api.anthropic.com./v1",
            "https://claude.ai/api",
            "https://api.claude.com/v1",
            "https://API.OPENAI.COM:443/v1",
            "https://chatgpt.com/backend-api/codex",
            "https://generativelanguage.googleapis.com/v1beta",
            "https://antigravity.google",
            "api.anthropic.com:443/v1",
            "https://user:pw@api.openai.com/v1",
        ] {
            assert!(is_official_host(url), "應識別為官方網域：{url}");
        }
        for url in [
            "http://127.0.0.1:8317/v1",
            "http://localhost:3425/v1",
            "https://relay.example/v1",
            "https://cpa.example.com/v1",
            "https://myanthropic.com/v1",
            "https://openai.com.relay.example/v1",
            "",
        ] {
            assert!(!is_official_host(url), "不應誤判為官方網域：{url}");
        }

        let http = client(|_| None);
        let skipped = list(
            &http,
            Api::Anthropic,
            "https://api.anthropic.com",
            &Key::ApiKey("sk-ant".into()),
            &[],
            &[],
        )
        .await;
        assert!(skipped.ok);
        assert_eq!(skipped.text, "已跳过官方直连探测");
        assert!(skipped
            .warning
            .as_deref()
            .unwrap_or_default()
            .contains("风控"));

        let blocked = reach(&http, "https://chatgpt.com/backend-api/codex").await;
        assert!(blocked.is_err());
    }

    #[tokio::test]
    async fn a_listing_sends_the_key_and_no_content() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = vec![0u8; 4096];
            let read = socket.read(&mut request).await.unwrap();
            let body = r#"{"data":[{"id":"gpt-6.1-sol"},{"id":"gpt-5.5"}]}"#;
            let reply = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(reply.as_bytes()).await.unwrap();
            String::from_utf8_lossy(&request[..read]).into_owned()
        });
        let client = client(|_| None);
        let result = list(
            &client,
            Api::OpenAi,
            &format!("http://{address}/v1"),
            &Key::Bearer("tok".into()),
            &[("X-Client".into(), "codex".into())],
            &[],
        )
        .await;
        let request = server.await.unwrap();
        assert!(result.ok, "{result:?}");
        assert_eq!(result.models, ["gpt-6.1-sol", "gpt-5.5"]);
        // 只問清單：GET、帶著金鑰與設定的標頭，沒有要模型回話的內容。
        assert!(request.starts_with("GET /v1/models HTTP/1.1"), "{request}");
        assert!(request
            .to_ascii_lowercase()
            .contains("authorization: bearer tok"));
        assert!(request.to_ascii_lowercase().contains("x-client: codex"));
        // 連不上的照實說是哪個主機。
        let refused = list(
            &client,
            Api::OpenAi,
            "http://127.0.0.1:9/v1",
            &Key::None,
            &[],
            &[],
        )
        .await;
        assert!(!refused.ok);
        assert!(
            refused.text.starts_with("无法连接 127.0.0.1:9："),
            "{}",
            refused.text
        );
    }
}
