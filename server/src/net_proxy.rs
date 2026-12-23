//! 後端對外 HTTP 連線的代理與繞過規則。
//!
//! `reqwest` 預設啟用的底層環境變數代理比對不會自動繞過未寫進 `NO_PROXY` 的 `127.0.0.1`、區域網或
//! Tailscale（`100.64.0.0/10`）位址，且遇到 `ALL_PROXY=socks5://…`（本專案未開啟 `socks` 功能）會令請求失敗。
//! 此模組統一關閉底層預設代理，改以明確的 `http`／`https` 代理搭配預置本機與內網網段的 `NoProxy` 清單。

/// 永遠繞過代理的本機、回環、RFC1918 區域網、鏈路本地、Tailscale CGNAT 與 IPv6 本地網段。
pub const LOCAL_NO_PROXY: &str = "localhost,.localhost,127.0.0.0/8,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10,fe80::/10,fc00::/7,.local";

enum NoProxyRule {
    BypassAll,
    List(String),
}

fn build_no_proxy_rule(env: &dyn Fn(&str) -> Option<String>) -> NoProxyRule {
    let raw = [env("no_proxy"), env("NO_PROXY")];
    if raw
        .iter()
        .flatten()
        .any(|val| val.split([',', ';']).any(|token| token.trim() == "*"))
    {
        return NoProxyRule::BypassAll;
    }
    let mut merged = String::from(LOCAL_NO_PROXY);
    for val in raw.iter().flatten() {
        for token in val.split([',', ';']) {
            let trimmed = token.trim();
            if !trimmed.is_empty() {
                merged.push(',');
                merged.push_str(trimmed);
            }
        }
    }
    NoProxyRule::List(merged)
}

/// 依程序環境變數建立合併本機／內網網段後的 `reqwest::NoProxy`（若 `NO_PROXY=*` 則傳回萬用繞過）。
pub(crate) fn env_no_proxy() -> Option<reqwest::NoProxy> {
    match build_no_proxy_rule(&|name| std::env::var(name).ok()) {
        NoProxyRule::BypassAll => reqwest::NoProxy::from_string("*"),
        NoProxyRule::List(merged) => reqwest::NoProxy::from_string(&merged),
    }
}

/// 是否為本專案未啟用支援、應靜默忽略而不阻斷連線的代理協定（如 `socks5://`、`socks5h://`、`socks4://`）。
pub(crate) fn is_unsupported_proxy_scheme(raw: &str) -> bool {
    raw.trim()
        .split_once("://")
        .is_some_and(|(scheme, _)| scheme.to_ascii_lowercase().starts_with("socks"))
}

/// 正規化代理位址：將裸 `host:port` 補為 `http://host:port`，僅接受合法的 `http://` 與 `https://` 位址，
/// 並靜默忽略 `socks*://` 等不支援的協定。
pub(crate) fn normalize_proxy_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_control) {
        return None;
    }
    if let Some((scheme, rest)) = trimmed.split_once("://") {
        if !(scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
            || rest.trim().is_empty()
        {
            return None;
        }
        let parsed = reqwest::Url::parse(trimmed).ok()?;
        return parsed.host_str().is_some().then(|| trimmed.to_owned());
    }
    if trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let candidate = format!("http://{trimmed}");
    let parsed = reqwest::Url::parse(&candidate).ok()?;
    parsed.host_str().is_some().then_some(candidate)
}

fn first_valid_proxy(env: &dyn Fn(&str) -> Option<String>, keys: &[&str]) -> Option<String> {
    keys.iter()
        .find_map(|key| env(key).and_then(|val| normalize_proxy_url(&val)))
}

/// 依目前程序的環境變數套用代理與本機／區域網／Tailscale 自動繞過規則。
pub fn apply_env_proxy(builder: reqwest::ClientBuilder) -> reqwest::ClientBuilder {
    apply_proxy_from(builder, |name| std::env::var(name).ok())
}

/// 依自訂環境變數查詢函式套用代理與本機／區域網／Tailscale 自動繞過規則。
pub fn apply_proxy_from(
    builder: reqwest::ClientBuilder,
    env: impl Fn(&str) -> Option<String>,
) -> reqwest::ClientBuilder {
    let mut builder = builder.no_proxy();
    let merged_no_proxy = match build_no_proxy_rule(&env) {
        NoProxyRule::BypassAll => return builder,
        NoProxyRule::List(list) => list,
    };

    let http = first_valid_proxy(&env, &["http_proxy", "HTTP_PROXY"]);
    let https = first_valid_proxy(&env, &["https_proxy", "HTTPS_PROXY"]);
    let all = first_valid_proxy(&env, &["all_proxy", "ALL_PROXY"]);

    if let Some(url) = http.as_deref().or(all.as_deref()) {
        if let Ok(proxy) = reqwest::Proxy::http(url) {
            builder =
                builder.proxy(proxy.no_proxy(reqwest::NoProxy::from_string(&merged_no_proxy)));
        }
    }
    if let Some(url) = https.as_deref().or(all.as_deref()) {
        if let Ok(proxy) = reqwest::Proxy::https(url) {
            builder =
                builder.proxy(proxy.no_proxy(reqwest::NoProxy::from_string(&merged_no_proxy)));
        }
    }
    builder
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn normalizes_bare_host_port_and_ignores_socks_schemes() {
        assert_eq!(
            normalize_proxy_url("127.0.0.1:7890").as_deref(),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            normalize_proxy_url(" [::1]:7890 ").as_deref(),
            Some("http://[::1]:7890")
        );
        assert_eq!(
            normalize_proxy_url("http://proxy.example:8080").as_deref(),
            Some("http://proxy.example:8080")
        );
        assert_eq!(
            normalize_proxy_url("HTTPS://proxy.example:8443").as_deref(),
            Some("HTTPS://proxy.example:8443")
        );
        for ignored in [
            "",
            "   ",
            "socks5://127.0.0.1:1080",
            "socks5h://127.0.0.1:1080",
            "socks4://127.0.0.1:1080",
            "ftp://127.0.0.1:21",
        ] {
            assert_eq!(normalize_proxy_url(ignored), None, "{ignored:?}");
        }
        assert!(is_unsupported_proxy_scheme("socks5://127.0.0.1:1080"));
        assert!(!is_unsupported_proxy_scheme("http://127.0.0.1:7890"));
    }

    #[tokio::test]
    async fn local_loopback_bypasses_bogus_http_proxy_and_ignores_socks_all_proxy() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = [0u8; 1024];
                let _ = sock.read(&mut buf).await.unwrap();
                sock.write_all(
                    b"HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
                )
                .await
                .unwrap();
            }
        });

        // 1. 即使設定指向不可達埠（127.0.0.1:1）的 HTTP_PROXY，連向 127.0.0.1 仍自動繞過代理直連成功。
        let client = apply_proxy_from(reqwest::Client::builder(), |name| match name {
            "HTTP_PROXY" => Some("http://127.0.0.1:1".into()),
            "HTTPS_PROXY" => Some("127.0.0.1:1".into()),
            _ => None,
        })
        .build()
        .unwrap();
        let resp = client
            .get(format!("http://{addr}/healthz"))
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status().as_u16(), 200);
        assert_eq!(resp.text().await.unwrap(), "ok");

        // 2. 設定 ALL_PROXY=socks5://... 時靜默略過，不因未啟用 socks 功能而報錯。
        let socks_client = apply_proxy_from(reqwest::Client::builder(), |name| match name {
            "ALL_PROXY" => Some("socks5://127.0.0.1:1080".into()),
            _ => None,
        })
        .build()
        .unwrap();
        let resp2 = socks_client
            .get(format!("http://{addr}/healthz"))
            .send()
            .await
            .unwrap();
        assert_eq!(resp2.status().as_u16(), 200);

        server.await.unwrap();
    }

    #[tokio::test]
    async fn external_hosts_use_normalized_proxy_unless_listed_in_no_proxy_or_wildcard() {
        let proxy_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap();
        let proxy_task = tokio::spawn(async move {
            let (mut sock, _) = proxy_listener.accept().await.unwrap();
            let mut buf = vec![0u8; 2048];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]).into_owned();
            sock.write_all(
                b"HTTP/1.1 200 OK\r\ncontent-length: 7\r\nconnection: close\r\n\r\nproxied",
            )
            .await
            .unwrap();
            req
        });

        // 裸 host:port 自動補上 http://，外部網域正常走代理。
        let proxied_client = apply_proxy_from(reqwest::Client::builder(), |name| match name {
            "HTTP_PROXY" => Some(proxy_addr.to_string()),
            _ => None,
        })
        .build()
        .unwrap();
        let resp = proxied_client
            .get("http://external.example.invalid/v1/models")
            .send()
            .await
            .unwrap();
        assert_eq!(resp.text().await.unwrap(), "proxied");
        let seen_req = proxy_task.await.unwrap();
        assert!(
            seen_req.starts_with("GET http://external.example.invalid/v1/models "),
            "{seen_req}"
        );

        // NO_PROXY=* 時完全停用代理。
        if let NoProxyRule::BypassAll = build_no_proxy_rule(&|name| match name {
            "NO_PROXY" => Some("localhost, *".into()),
            _ => None,
        }) {
        } else {
            panic!("NO_PROXY=* 應判定為全部繞過");
        }
    }
}
