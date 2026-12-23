//! CLI 自己的設定檔裡現在寫了什麼，整理成幾項，以及服務的環境變數裡跟它有關的幾個：配置的表單寫
//! 「当前：…」、標出會被蓋過的變數、列出供應者。這裡是共用的寫法與金鑰的處理；各 CLI 的設定檔怎麼讀在
//! 它的外掛（harness/ 的 `Cli::current`：Claude Code 的 settings.json 見 `harness/claude/current.rs`，
//! Codex 的 config.toml 見 `harness/codex/current.rs`）。設定檔本身在「设置」裡直接改（見 files.rs）；
//! 這裡照實給值，不遮。

use super::{masked, secret_name};
use serde::Serialize;
use std::path::Path;

/// 讀的是哪個檔。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileInfo {
    /// 家目錄寫成 `~`。
    pub path: String,
    pub exists: bool,
    /// 最後修改的時間（毫秒）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<u64>,
}

/// 整理過的一項：標籤、值，以及從哪裡讀到的（設定的鍵或環境變數）。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub id: &'static str,
    pub label: &'static str,
    pub value: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
}

/// 一個環境變數：金鑰的值只留最後四個字。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Var {
    pub name: String,
    pub value: String,
    pub secret: bool,
}

/// Codex 的模型供應者（config.toml 的 `[model_providers.<id>]`）。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Provider {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// 接到哪裡（主機）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wire_api: Option<String>,
    /// 金鑰從哪裡來：環境變數的名稱，或寫在設定裡的（遮過）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bearer_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requires_openai_auth: Option<bool>,
    /// 表單不覆蓋命令或 OAuth 驗證；仍可編輯名稱與地址。
    pub auth_managed: bool,
    /// config.toml 選的就是它。
    pub active: bool,
}

/// 一個 CLI 現在的設定。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Current {
    pub file: FileInfo,
    pub items: Vec<Item>,
    /// 設定檔裡的環境變數（Claude Code 的 settings.json `env`）：會蓋過配置裡同名的。
    pub env: Vec<Var>,
    /// 服務的環境變數裡跟這個 CLI 有關的：每個會話都帶著，配置裡同名的蓋過它們。
    pub inherited: Vec<Var>,
    pub providers: Vec<Provider>,
    /// Codex 自己的 profiles（`[profiles.<名稱>]`）。
    pub profiles: Vec<String>,
    /// 設定檔讀不懂時的原因。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 看起來是金鑰的設定鍵：環境變數的寫法（`*_TOKEN`、`*_KEY`…），或名稱裡有 token、secret、
/// password、authorization（例如 `experimental_bearer_token`、`http_headers` 的 `Authorization`）。
pub(crate) fn secret_key(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    // apiKeyHelper 是取金鑰的命令；env_key 寫的是環境變數的名稱。
    if lower.ends_with("helper") || lower.ends_with("env_key") {
        return false;
    }
    secret_name(key)
        || lower.ends_with("-key")
        || [
            "token",
            "secret",
            "password",
            "authorization",
            "apikey",
            "api_key",
            "api-key",
        ]
        .iter()
        .any(|word| lower.contains(word))
}

/// 值本身看起來是金鑰（`Bearer …`、`sk-…`）。
fn secret_value(value: &str) -> bool {
    // 常見的金鑰開頭：OpenAI／Anthropic 的 sk-、GitHub 的 ghp_／github_pat_、GitLab、Slack、AWS、Google。
    const PREFIXES: [&str; 10] = [
        "Bearer ",
        "sk-",
        "ghp_",
        "gho_",
        "github_pat_",
        "glpat-",
        "xoxb-",
        "xoxp-",
        "AKIA",
        "AIza",
    ];
    let value = value.trim();
    PREFIXES.iter().any(|prefix| value.starts_with(prefix))
}

/// 照實的一個環境變數（標出像不像金鑰，值不遮）。
pub fn plain(name: &str, value: &str) -> Var {
    Var {
        name: name.to_string(),
        value: value.to_string(),
        secret: secret_name(name) || secret_value(value),
    }
}

/// 一個環境變數給配置卡片看：像金鑰的（名稱或值）只留最後四個字；網址裡的帳號密碼（`user:密碼@`）
/// 把密碼遮起來。
pub fn var(name: &str, value: &str) -> Var {
    let secret = secret_name(name) || secret_value(value);
    Var {
        name: name.to_string(),
        value: if secret {
            masked(value)
        } else {
            without_password(value)
        },
        secret,
    }
}

/// `https://user:pw@host/…` 寫成 `https://user:••••@host/…`；不是這種網址的照原樣。
fn without_password(value: &str) -> String {
    let Some((scheme, rest)) = value.split_once("://") else {
        return value.to_string();
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    let Some((userinfo, host)) = authority.rsplit_once('@') else {
        return value.to_string();
    };
    let Some((user, _)) = userinfo.split_once(':') else {
        return value.to_string();
    };
    format!("{scheme}://{user}:••••@{host}{}", &rest[authority.len()..])
}

pub(crate) fn file_info(path: &Path, home: Option<&Path>) -> FileInfo {
    let shown = home
        .and_then(|home| path.strip_prefix(home).ok())
        .map_or_else(
            || path.display().to_string(),
            |rest| format!("~/{}", rest.display()),
        );
    let modified = std::fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|time| time.as_millis() as u64);
    FileInfo {
        path: shown,
        exists: path.is_file(),
        modified,
    }
}

/// 服務的環境變數裡，名稱照 `prefixes` 開頭的（加上代理）：每個會話都會帶上。
pub fn inherited(vars: impl Iterator<Item = (String, String)>, prefixes: &[&str]) -> Vec<Var> {
    const PROXIES: [&str; 8] = [
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "https_proxy",
        "http_proxy",
        "all_proxy",
        "no_proxy",
    ];
    let mut list: Vec<Var> = vars
        .filter(|(name, _)| {
            !name.starts_with("TAP_CODE_")
                && (PROXIES.contains(&name.as_str())
                    || prefixes.iter().any(|prefix| name.starts_with(prefix)))
        })
        .map(|(name, value)| plain(&name, &value))
        .collect();
    list.sort_by(|a, b| a.name.cmp(&b.name));
    list
}
