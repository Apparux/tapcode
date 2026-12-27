//! 通知渠道（設定 → 通知 → 通知渠道）：iOS 版收不到系統推送，後端另外把同一則通知送到使用者設的 Bark（iPhone
//! 鎖屏推送，含自己架的 bark-server）或 Webhook（通用 JSON、企業微信、釘釘、飛書的群機器人）。什麼時候送、送什麼
//! 跟系統推送同一個判斷（見 `push::Push::dispatch`）：所有裝置的頁面都不在眼前時，送「需要你」（等你確認、提問）
//! 與「一轮完成」；額度提醒（用到 80%、95% 與重置）跟系統推送一樣隨時送。內容是會話
//! 名稱與摘要，那些服務看得到明文（使用者知道）。
//!
//! 關於某個會話的通知另帶 App 的網址（`push::Message::app_link`，`tapcode://session/<會話>?server=<backendId>`）：
//! 點擊後在 Tap-Code 用戶端打開對應會話。Bark 放在 `url`（官方文件：
//! 支援 URL Scheme，其他 Scheme 直接交給系統），通用 JSON 放在 `appUrl`。群機器人照舊只送文字：企業微信的文件只寫
//! http(s) 的連結；釘釘的文件只寫 http(s) 與 `dingtalk://` 的連結；飛書卡片的超連結寫明只支援 HTTP 與 HTTPS，按鈕
//! 的各端網址沒寫支援哪些 Scheme。都查不到打得開自訂 Scheme，不放連結（不另做要公開網址的跳轉頁）。
//!
//! 網址與密鑰跟訪問凭据的值一樣用 credential.key 加密存著；日誌不寫網址、密鑰與通知內容，服務回的原因也先拿掉
//! 網址裡的金鑰（bark-server 回的錯誤帶著裝置的 key）。每一則最多等 10 秒；送出另開工作，不卡佇列。
//! 格式與簽名照各家的官方文件：Bark 的 bark-server API（JSON 送到 `<伺服器>/<key>`）、企業微信群機器人的
//! webhook（文字訊息）、釘釘自定義機器人（文字訊息，加簽：毫秒時間戳＋"\n"＋密鑰，以密鑰為 HmacSHA256 的鑰匙，
//! Base64 後放在網址的 timestamp、sign）、飛書自定義機器人（文字訊息，簽名校驗：秒數＋"\n"＋密鑰當 HmacSHA256
//! 的鑰匙、簽空字串，Base64 後放在內容的 timestamp、sign）。
//! 種類（`kind`）與格式（`format`）照字串存，以後加新的種類只要多一種值。

use crate::{
    http::ApiError,
    push::{public_origin, Event, Message},
    storage::{now, Store, StoredChannel},
    AppState,
};
use anyhow::{anyhow, bail, Context, Result};
use axum::{
    extract::{Path, State},
    http::{header, HeaderMap, StatusCode},
    Json,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::Sha256;
use std::{sync::Arc, sync::Mutex, time::Duration};

/// 每一則最多等多久（連線另有上限）。
const TIMEOUT: Duration = Duration::from_secs(10);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// 最多幾個渠道。
const LIMIT: usize = 20;
const NAME_CHARS: usize = 40;
const URL_BYTES: usize = 2048;
const SECRET_CHARS: usize = 256;
/// 服務的回應最多讀這麼多（判斷成功與否、寫原因用）。
const ANSWER_BYTES: usize = 16 * 1024;
/// 寫給設定頁、日誌的原因最多幾個字。
const REASON_CHARS: usize = 200;
/// Bark 的分組名稱：同一組的通知在 iPhone 上疊在一起。
const BARK_GROUP: &str = "Tap-Code";
/// Tap-Code 內嵌圖示的免驗證路徑（192×192 PNG，見 http.rs 的 `app_icon`）。
const BARK_ICON_PATH: &str = "/api/v1/icon.png";
/// 記在 settings 表裡的對外公開 HTTPS 來源，供 Bark 推播自動帶上 Tap-Code 圖示網址。
const PUBLIC_ORIGIN_SETTING: &str = "public_origin";
/// 可選環境變數：覆蓋 Bark 推送的圖示網址（設為 `off`/`none` 可停用）。
const BARK_ICON_ENV: &str = "TAP_CODE_BARK_ICON";
/// 群機器人的文字開頭：釘釘、飛書設了「自定义关键词」時，請使用者加上這個詞（每則都包含它）。
const KEYWORD: &str = "Tap-Code";
/// bark-server 產生的裝置 key（shortuuid：22 個字，Base57）。
const BARK_ALPHABET: &str = "23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

/// 渠道的種類。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Bark,
    Webhook,
}

impl Kind {
    fn parse(text: &str) -> Result<Self> {
        match text {
            "bark" => Ok(Self::Bark),
            "webhook" => Ok(Self::Webhook),
            _ => bail!("不支持此类通知渠道"),
        }
    }
}

/// Webhook 的格式。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Format {
    Json,
    Wecom,
    Dingtalk,
    Feishu,
}

impl Format {
    fn parse(text: &str) -> Result<Self> {
        match text {
            "json" => Ok(Self::Json),
            "wecom" => Ok(Self::Wecom),
            "dingtalk" => Ok(Self::Dingtalk),
            "feishu" => Ok(Self::Feishu),
            _ => bail!("不支持此 Webhook 格式"),
        }
    }

    /// 名稱（沒取名時的預設名稱，也寫在日誌裡）。
    fn label(self) -> &'static str {
        match self {
            Self::Json => "Webhook",
            Self::Wecom => "企业微信群机器人",
            Self::Dingtalk => "钉钉群机器人",
            Self::Feishu => "飞书群机器人",
        }
    }
}

/// 資料表 `data` 欄位的內容（不是秘密的部分）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Data {
    name: String,
    kind: Kind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    format: Option<Format>,
    enabled: bool,
    created_at: u64,
}

/// 加密存著的部分：網址（Bark 的裝置 key、群機器人的 token 都在網址裡）與簽名用的密鑰。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Secrets {
    url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    secret: Option<String>,
}

/// 最近一次送出的結果（設定頁照它寫「最近一次发送」）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Last {
    pub at: u64,
    /// 送的是哪一種（`needs_you`、`finished`、`quota`、`test`）。
    pub event: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// 一個通知渠道。
#[derive(Clone, Debug)]
pub struct Channel {
    pub id: String,
    data: Data,
    secrets: Secrets,
    last: Option<Last>,
}

impl Channel {
    fn from_stored(stored: StoredChannel) -> Result<Self> {
        Ok(Self {
            data: serde_json::from_str(&stored.data).context("通知渠道的资料已损坏")?,
            secrets: serde_json::from_str(&stored.secret).context("通知渠道的网址已损坏")?,
            last: stored
                .last
                .as_deref()
                .and_then(|last| serde_json::from_str(last).ok()),
            id: stored.id,
        })
    }

    /// 交給設定頁的樣子：網址與密鑰照實給（是使用者自己的機器，設定頁照實顯示、可以改）。
    fn view(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.data.name,
            "kind": self.data.kind,
            "format": self.data.format,
            "url": self.secrets.url,
            "secret": self.secrets.secret,
            "enabled": self.data.enabled,
            "createdAt": self.data.created_at,
            "last": self.last,
        })
    }

    fn save(&self, store: &Store) -> Result<()> {
        store.put_notify_channel(
            &self.id,
            &serde_json::to_string(&self.data)?,
            &serde_json::to_string(&self.secrets)?,
        )
    }
}

/// 所有渠道（照加入的順序）。
fn all(store: &Store) -> Result<Vec<Channel>> {
    store
        .notify_channels()?
        .into_iter()
        .map(Channel::from_stored)
        .collect()
}

/// 啟用的渠道（要送通知時取）。讀不出來時記日誌、當作沒有，不擋系統推送。
pub fn enabled(store: &Store) -> Vec<Channel> {
    match all(store) {
        Ok(channels) => channels
            .into_iter()
            .filter(|channel| channel.data.enabled)
            .collect(),
        Err(error) => {
            crate::log_warn!("读取通知渠道失败：{error:#}");
            Vec::new()
        }
    }
}

/// 照格式組好、要送出去的請求：一律是 POST 一份 JSON。
#[derive(Debug, PartialEq)]
pub struct Outgoing {
    pub url: reqwest::Url,
    pub body: Value,
}

/// 照種類與格式把通知組成那個服務收的請求。`link` 是點了要打開的 App 網址（`Message::app_link`，沒有會話時沒有），
/// `icon` 是 Bark 顯示的 Tap-Code 圖示網址（有公開 HTTPS 來源時自動帶上），`at` 是送出的時間（毫秒，簽名用）。
#[allow(clippy::too_many_arguments)]
pub fn outgoing(
    kind: Kind,
    format: Option<Format>,
    url: &str,
    secret: Option<&str>,
    message: &Message,
    link: Option<&str>,
    icon: Option<&str>,
    at: u64,
) -> Result<Outgoing> {
    if kind == Kind::Bark {
        let mut body = json!({
            "title": message.title,
            "body": message.body,
            "group": BARK_GROUP,
            // 要你處理的照系統推送的高優先級：iPhone 允許時，專注模式下也顯示。
            "level": if message.event == Event::NeedsYou { "timeSensitive" } else { "active" },
        });
        // Bark iOS 端會從這個 HTTPS 網址下載並快取 Tap-Code 圖示。
        if let Some(icon) = icon {
            body["icon"] = Value::String(icon.into());
        }
        // 點通知時 Bark 打開這個網址：tapcode:// 交給系統，打開 Tap-Code 客户端裡的那個會話。
        if let Some(link) = link {
            body["url"] = Value::String(link.into());
        }
        return Ok(Outgoing {
            url: bark_base(url)?,
            body,
        });
    }
    let mut url = parse_url(url)?;
    let secret = secret.map(str::trim).filter(|secret| !secret.is_empty());
    let text = format!("【{KEYWORD}】{}\n{}", message.title, message.body);
    let body = match format.unwrap_or(Format::Json) {
        Format::Json => generic(message, link),
        Format::Wecom => json!({"msgtype": "text", "text": {"content": text}}),
        Format::Dingtalk => {
            if let Some(secret) = secret {
                url.query_pairs_mut()
                    .append_pair("timestamp", &at.to_string())
                    .append_pair("sign", &dingtalk_sign(secret, at));
            }
            json!({"msgtype": "text", "text": {"content": text}})
        }
        Format::Feishu => {
            let mut body = json!({"msg_type": "text", "content": {"text": text}});
            if let Some(secret) = secret {
                let seconds = at / 1000;
                body["timestamp"] = Value::String(seconds.to_string());
                body["sign"] = Value::String(feishu_sign(secret, seconds));
            }
            body
        }
    };
    Ok(Outgoing { url, body })
}

/// 通用 JSON：事件種類、標題、內文、會話的 ID 與名稱、在 App 裡打開那個會話的網址、時間（毫秒與 ISO 8601）。轉來的
/// 通知另寫是哪一台。
fn generic(message: &Message, link: Option<&str>) -> Value {
    json!({
        "source": "tap-code",
        "event": message.event.key(),
        "title": message.title,
        "body": message.body,
        "session": message.session.as_ref().map(|session| json!({
            "id": session.id,
            "name": session.name,
            "cli": session.cli,
        })),
        "folder": message.folder.as_ref().map(|folder| json!({
            "id": folder.id,
            "kind": folder.kind(),
        })),
        "appUrl": link,
        "server": message.server.as_ref().map(|server| json!({"id": server.id, "name": server.name})),
        "at": message.at,
        "time": jiff::Timestamp::from_millisecond(message.at as i64)
            .map(|time| time.to_string())
            .unwrap_or_default(),
    })
}

/// 釘釘的加簽：`毫秒時間戳 + "\n" + 密鑰` 以密鑰做 HmacSHA256，再 Base64（網址編碼由呼叫的地方做）。
pub fn dingtalk_sign(secret: &str, at: u64) -> String {
    let mut mac =
        Hmac::<Sha256>::new_from_slice(secret.as_bytes()).expect("HMAC 接受任何长度的密钥");
    mac.update(format!("{at}\n{secret}").as_bytes());
    STANDARD.encode(mac.finalize().into_bytes())
}

/// 飛書的簽名校驗：`秒數 + "\n" + 密鑰` 當 HmacSHA256 的鑰匙，簽空的內容，再 Base64。
pub fn feishu_sign(secret: &str, seconds: u64) -> String {
    let mac = Hmac::<Sha256>::new_from_slice(format!("{seconds}\n{secret}").as_bytes())
        .expect("HMAC 接受任何长度的密钥");
    STANDARD.encode(mac.finalize().into_bytes())
}

/// 使用者貼上的網址：前後的空白去掉，沒寫 `https://` 的補上；只收 http 與 https。
fn parse_url(text: &str) -> Result<reqwest::Url> {
    let text = text.trim();
    if text.is_empty() {
        bail!("请输入网址");
    }
    if text.len() > URL_BYTES {
        bail!("网址过长");
    }
    if text.chars().any(char::is_whitespace) {
        bail!("网址不能包含空格或换行");
    }
    let text = if text.contains("://") {
        text.to_string()
    } else {
        format!("https://{text}")
    };
    let url = reqwest::Url::parse(&text).map_err(|_| anyhow!("网址格式有误"))?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none_or(str::is_empty) {
        bail!("网址需以 http:// 或 https:// 开头");
    }
    Ok(url)
}

fn is_bark_key(segment: &str) -> bool {
    segment.chars().count() == 22 && segment.chars().all(|letter| BARK_ALPHABET.contains(letter))
}

/// Bark App 給的網址是伺服器加上裝置的 key（`https://api.day.app/<key>/`，自己架的 bark-server 是那台的位址，可能
/// 帶著路徑），複製範例時後面還接著範例的標題與內容（`…/<key>/这里改成你自己的推送内容`）：只留到 key 為止。路徑裡
/// 找不到 bark-server 產生的那種 key 時，整段路徑都當成到 key 為止。
pub fn bark_base(text: &str) -> Result<reqwest::Url> {
    let mut url = parse_url(text)?;
    let path = url.path().to_string();
    let mut end = None;
    let mut offset = 0;
    for segment in path.split('/') {
        if is_bark_key(segment) {
            end = Some(offset + segment.len());
            break;
        }
        offset += segment.len() + 1;
    }
    let kept = match end {
        Some(end) => &path[..end],
        None => path.trim_end_matches('/'),
    };
    if kept.trim_matches('/').is_empty() {
        bail!("网址中缺少设备密钥，请粘贴 Bark 应用显示的完整网址");
    }
    let kept = kept.to_string();
    url.set_path(&kept);
    url.set_query(None);
    url.set_fragment(None);
    Ok(url)
}

/// 一次送出的結果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Delivery {
    pub ok: bool,
    pub status: Option<u16>,
    pub reason: Option<String>,
}

impl Delivery {
    fn failed(status: Option<u16>, reason: String) -> Self {
        Self {
            ok: false,
            status,
            reason: Some(reason),
        }
    }
}

/// 服務自己寫的原因：Bark 的 `message`、企業微信與釘釘的 `errmsg`、飛書的 `msg`。
fn service_text(answer: &Value) -> Option<String> {
    ["message", "errmsg", "msg", "StatusMessage", "error"]
        .iter()
        .find_map(|key| answer[*key].as_str())
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(String::from)
}

/// 不是 JSON 的回應：短的純文字照寫（第一行），網頁（HTML）不寫。
fn plain_text(body: &[u8]) -> Option<String> {
    let text = String::from_utf8_lossy(body);
    let line = text.trim().lines().next()?.trim();
    (!line.is_empty() && !line.starts_with('<')).then(|| line.to_string())
}

/// 照各家的回應判斷送到了沒有：HTTP 不是 2xx 一律失敗；2xx 時 Bark 看 `code` 是不是 200，企業微信與釘釘看 `errcode`
/// 是不是 0，飛書看 `code`（舊的是 `StatusCode`）是不是 0。通用 JSON 只看 HTTP。
pub fn judge(kind: Kind, format: Option<Format>, status: u16, body: &[u8]) -> Delivery {
    let answer: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    let text = service_text(&answer).or_else(|| match &answer {
        Value::Null => plain_text(body),
        _ => None,
    });
    if !(200..300).contains(&status) {
        return Delivery::failed(
            Some(status),
            match text {
                Some(text) => format!("HTTP {status}：{text}"),
                None => format!("HTTP {status}"),
            },
        );
    }
    let code = match (kind, format) {
        (Kind::Bark, _) => answer["code"].as_i64().filter(|code| *code != 200),
        (Kind::Webhook, Some(Format::Wecom | Format::Dingtalk)) => {
            answer["errcode"].as_i64().filter(|code| *code != 0)
        }
        (Kind::Webhook, Some(Format::Feishu)) => answer["code"]
            .as_i64()
            .or_else(|| answer["StatusCode"].as_i64())
            .filter(|code| *code != 0),
        _ => None,
    };
    match code {
        Some(code) => Delivery::failed(
            Some(status),
            format!(
                "{}（错误码 {code}）",
                text.unwrap_or_else(|| "服务返回错误".into())
            ),
        ),
        None => Delivery {
            ok: true,
            status: Some(status),
            reason: None,
        },
    }
}

/// 連不上、逾時：寫最底層的原因（網路、DNS），不寫網址。
fn connection_reason(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        return format!("请求超时（{} 秒）", TIMEOUT.as_secs());
    }
    let mut cause: &dyn std::error::Error = error;
    while let Some(next) = cause.source() {
        cause = next;
    }
    format!("无法连接：{cause}")
}

/// 原因裡不留網址、金鑰與通知內容：網址本身、路徑裡與查詢參數裡像金鑰的部分（夠長，或帶數字）、簽名的密鑰、
/// 這則通知的標題與內文都換成「***」，最多 200 個字。
pub fn redact(reason: &str, url: &str, secret: Option<&str>, message: &Message) -> String {
    let mut hidden = vec![url.trim().to_string()];
    if let Ok(parsed) = reqwest::Url::parse(url.trim()) {
        let secretish = |part: &str| {
            part.chars().count() >= 16
                || (part.chars().count() >= 8 && part.chars().any(|letter| letter.is_ascii_digit()))
        };
        hidden.extend(
            parsed
                .path_segments()
                .into_iter()
                .flatten()
                .filter(|segment| secretish(segment))
                .map(String::from),
        );
        hidden.extend(
            parsed
                .query_pairs()
                .map(|(_, value)| value.into_owned())
                .filter(|value| secretish(value)),
        );
        hidden.push(parsed.to_string());
    }
    hidden.extend(secret.map(String::from));
    hidden.push(message.title.clone());
    hidden.push(message.body.clone());
    hidden.retain(|part| part.chars().count() >= 4);
    // 長的先換：短的可能是長的一部分。
    hidden.sort_by_key(|part| std::cmp::Reverse(part.len()));
    let mut clean = reason.to_string();
    for part in &hidden {
        clean = clean.replace(part.as_str(), "***");
    }
    let clean = clean
        .chars()
        .filter(|letter| !letter.is_control())
        .collect::<String>();
    if clean.chars().count() <= REASON_CHARS {
        return clean;
    }
    let mut cut = clean.chars().take(REASON_CHARS - 1).collect::<String>();
    cut.push('…');
    cut
}

/// 從已驗證請求的標頭抽出公開 HTTPS 來源：優先讀 `Origin`（瀏覽器），其次在反向代理標明 `X-Forwarded-Proto: https`
/// 時讀 `Host`（原生 App）。不接受本機或私網位址，避免送出手機連不到的圖示網址。
fn header_public_origin(headers: &HeaderMap) -> Option<String> {
    if let Some(origin) = headers
        .get(header::ORIGIN)
        .and_then(|value| value.to_str().ok())
        .and_then(public_origin)
    {
        return Some(origin);
    }
    let https = headers
        .get("x-forwarded-proto")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.split(',').next())
        .is_some_and(|proto| proto.trim().eq_ignore_ascii_case("https"));
    if !https {
        return None;
    }
    let host = headers
        .get(header::HOST)
        .and_then(|value| value.to_str().ok())
        .map(str::trim)
        .filter(|host| !host.is_empty() && !host.chars().any(char::is_whitespace))?;
    public_origin(&format!("https://{host}"))
}

/// 解析 Bark 圖示網址：若設了環境變數 `TAP_CODE_BARK_ICON` 則照它（`off`/`none` 表示不帶圖示）；
/// 否則以公開 HTTPS 來源組合本機內嵌的 `/api/v1/icon.png`。
fn resolve_bark_icon(override_env: Option<&str>, origin: Option<&str>) -> Option<String> {
    if let Some(raw) = override_env {
        let trimmed = raw.trim();
        if trimmed.is_empty()
            || trimmed.eq_ignore_ascii_case("off")
            || trimmed.eq_ignore_ascii_case("none")
        {
            return None;
        }
        return parse_url(trimmed).ok().map(|url| url.to_string());
    }
    let origin = origin.and_then(public_origin)?;
    Some(format!("{origin}{BARK_ICON_PATH}"))
}

/// 通知渠道的送法：自己的 HTTP 用戶端（不跟著轉址，轉址當成失敗寫出來）；改渠道的接口一次一個。
pub struct Channels {
    client: reqwest::Client,
    edits: Mutex<()>,
    /// 已知的對外公開 HTTPS 來源快取（與 settings 表同步，避免每次請求寫入 SQLite）。
    origin: Mutex<Option<String>>,
}

impl Channels {
    pub fn new() -> Result<Self> {
        Self::with_timeout(TIMEOUT)
    }

    pub fn open(store: &Store) -> Result<Self> {
        let channels = Self::new()?;
        if let Some(saved) = store
            .setting(PUBLIC_ORIGIN_SETTING)
            .ok()
            .flatten()
            .and_then(|value| public_origin(&value))
        {
            *channels.origin.lock().unwrap() = Some(saved);
        }
        Ok(channels)
    }

    fn with_timeout(timeout: Duration) -> Result<Self> {
        let client = crate::net_proxy::apply_env_proxy(
            reqwest::Client::builder()
                .connect_timeout(CONNECT_TIMEOUT.min(timeout))
                .timeout(timeout)
                .redirect(reqwest::redirect::Policy::none())
                .user_agent(concat!("Tap-Code/", env!("CARGO_PKG_VERSION"))),
        )
        .build()
        .context("通知渠道的客户端初始化失败")?;
        Ok(Self {
            client,
            edits: Mutex::new(()),
            origin: Mutex::new(None),
        })
    }

    /// 啟動時若尚未記住對外來源，從設定的 `--origin` 補抓第一個公開 HTTPS 來源。
    pub fn seed_origins(&self, origins: &[String]) {
        for candidate in origins {
            if let Some(valid) = public_origin(candidate) {
                self.seed_origin(&valid);
                break;
            }
        }
    }

    pub fn seed_origin(&self, origin: &str) {
        let Some(valid) = public_origin(origin) else {
            return;
        };
        let mut slot = self.origin.lock().unwrap();
        if slot.is_none() {
            *slot = Some(valid);
        }
    }

    /// 記下通過驗證請求的公開 HTTPS 來源，只在首次取得或網域變更時寫入 SQLite。
    pub fn remember_headers(&self, store: &Store, headers: &HeaderMap) {
        let Some(found) = header_public_origin(headers) else {
            return;
        };
        let mut slot = self.origin.lock().unwrap();
        if slot.as_deref() == Some(found.as_str()) {
            return;
        }
        *slot = Some(found.clone());
        drop(slot);
        let _ = store.set_setting(PUBLIC_ORIGIN_SETTING, Some(&found));
    }

    /// 這台伺服器給 Bark 用的 Tap-Code 圖示網址：優先記憶體／設定表，沒有時退回現有推送訂閱記過的公開來源。
    pub fn bark_icon(&self, store: &Store) -> Option<String> {
        let env_override = std::env::var(BARK_ICON_ENV).ok();
        let origin = self
            .origin
            .lock()
            .unwrap()
            .clone()
            .or_else(|| {
                store
                    .setting(PUBLIC_ORIGIN_SETTING)
                    .ok()
                    .flatten()
                    .and_then(|value| public_origin(&value))
            })
            .or_else(|| {
                store
                    .push_subscriptions()
                    .ok()?
                    .into_iter()
                    .find_map(|sub| sub.origin.as_deref().and_then(public_origin))
            });
        resolve_bark_icon(env_override.as_deref(), origin.as_deref())
    }

    /// 送一則到一個渠道（`link` 與 `icon` 見 `outgoing`）；原因已經拿掉網址與金鑰。
    pub async fn send(
        &self,
        channel: &Channel,
        message: &Message,
        link: Option<&str>,
        icon: Option<&str>,
    ) -> Delivery {
        let delivery = self.attempt(channel, message, link, icon).await;
        Delivery {
            reason: delivery.reason.map(|reason| {
                redact(
                    &reason,
                    &channel.secrets.url,
                    channel.secrets.secret.as_deref(),
                    message,
                )
            }),
            ..delivery
        }
    }

    async fn attempt(
        &self,
        channel: &Channel,
        message: &Message,
        link: Option<&str>,
        icon: Option<&str>,
    ) -> Delivery {
        let request = match outgoing(
            channel.data.kind,
            channel.data.format,
            &channel.secrets.url,
            channel.secrets.secret.as_deref(),
            message,
            link,
            icon,
            now(),
        ) {
            Ok(request) => request,
            Err(error) => return Delivery::failed(None, error.to_string()),
        };
        let response = self
            .client
            .post(request.url)
            .header(
                reqwest::header::CONTENT_TYPE,
                "application/json; charset=utf-8",
            )
            .body(request.body.to_string())
            .send()
            .await;
        let mut response = match response {
            Ok(response) => response,
            Err(error) => return Delivery::failed(None, connection_reason(&error)),
        };
        let status = response.status().as_u16();
        let mut body = Vec::new();
        loop {
            match response.chunk().await {
                Ok(Some(chunk)) if body.len() < ANSWER_BYTES => body.extend_from_slice(&chunk),
                Ok(Some(_)) | Ok(None) => break,
                // 讀到一半斷了：照已經讀到的判斷。
                Err(error) if body.is_empty() && !(200..300).contains(&status) => {
                    return Delivery::failed(Some(status), connection_reason(&error))
                }
                Err(_) => break,
            }
        }
        body.truncate(ANSWER_BYTES);
        judge(channel.data.kind, channel.data.format, status, &body)
    }

    /// 同時送到每一個渠道，記下各自的結果。
    pub async fn deliver(&self, store: &Store, channels: &[Channel], message: &Message) {
        let link = app_link(store, message);
        let icon = self.bark_icon(store);
        let deliveries = futures_util::future::join_all(
            channels
                .iter()
                .map(|channel| self.send(channel, message, link.as_deref(), icon.as_deref())),
        )
        .await;
        for (channel, delivery) in channels.iter().zip(deliveries) {
            settle(store, channel, message, &delivery);
        }
    }
}

/// 這則通知在 App 裡打開那個會話的網址：照這台的 backendId（讀不到時不帶網址，通知照送）。
fn app_link(store: &Store, message: &Message) -> Option<String> {
    message.app_link(&store.backend_id().ok()?)
}

/// 記下最近一次的結果；失敗的寫進日誌（只寫渠道的名稱與已拿掉金鑰的原因）。
fn settle(store: &Store, channel: &Channel, message: &Message, delivery: &Delivery) -> Last {
    let last = Last {
        at: now(),
        event: message.event.key().into(),
        ok: delivery.ok,
        status: delivery.status,
        reason: delivery.reason.clone(),
    };
    if let Ok(text) = serde_json::to_string(&last) {
        let _ = store.set_notify_channel_last(&channel.id, &text);
    }
    if !delivery.ok {
        crate::log_warn!(
            "通知渠道「{}」发送失败：{}",
            channel.data.name,
            delivery.reason.as_deref().unwrap_or("原因不明")
        );
    }
    last
}

/// 名稱：沒填時用種類的名稱；最多 40 個字，不能換行。
fn clean_name(name: &str, kind: Kind, format: Option<Format>) -> Result<String> {
    let name = name.trim();
    if name.chars().any(char::is_control) {
        bail!("名称不能包含换行");
    }
    if name.chars().count() > NAME_CHARS {
        bail!("名称不能超过 {NAME_CHARS} 个字");
    }
    Ok(match (name, kind) {
        ("", Kind::Bark) => "Bark".into(),
        ("", Kind::Webhook) => format.unwrap_or(Format::Json).label().into(),
        (name, _) => name.into(),
    })
}

/// 網址：Bark 存到 key 為止的那一段（設定頁照它顯示，看得出送到哪裡），Webhook 照填的（補上 https://）。
fn clean_url(url: &str, kind: Kind) -> Result<String> {
    Ok(match kind {
        Kind::Bark => bark_base(url)?.to_string(),
        Kind::Webhook => parse_url(url)?.to_string(),
    })
}

fn clean_secret(secret: &str) -> Result<Option<String>> {
    let secret = secret.trim();
    if secret.chars().any(char::is_whitespace) {
        bail!("密钥不能包含空格或换行");
    }
    if secret.chars().count() > SECRET_CHARS {
        bail!("密钥过长");
    }
    Ok((!secret.is_empty()).then(|| secret.to_string()))
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "未找到该通知渠道".into())
}

fn text_field<'a>(body: &'a Value, key: &str) -> Result<Option<&'a str>, ApiError> {
    match &body[key] {
        Value::Null => Ok(None),
        Value::String(text) => Ok(Some(text)),
        _ => Err(ApiError::bad("请求格式有误")),
    }
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, ApiError> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(ApiError::bad)?
}

/// 所有渠道的頁面視圖（供 HTTP 清單與事件連線推送共用）。
pub fn list_views(store: &Store) -> Result<Vec<Value>> {
    Ok(all(store)?.iter().map(Channel::view).collect())
}

/// 所有渠道。
pub async fn list(State(state): State<Arc<AppState>>) -> Result<Json<Value>, ApiError> {
    blocking(move || {
        let channels = list_views(&state.store).map_err(ApiError::bad)?;
        Ok(Json(json!({ "channels": channels })))
    })
    .await
}

/// 加一個渠道：種類、格式、網址（必填）、簽名的密鑰與名稱（可以不填）。加好就啟用。
pub async fn create(
    State(state): State<Arc<AppState>>,
    Json(body): Json<Value>,
) -> Result<(StatusCode, Json<Value>), ApiError> {
    let kind =
        Kind::parse(text_field(&body, "kind")?.unwrap_or_default()).map_err(ApiError::bad)?;
    let format = match (kind, text_field(&body, "format")?) {
        (Kind::Bark, _) => None,
        (Kind::Webhook, None) => Some(Format::Json),
        (Kind::Webhook, Some(format)) => Some(Format::parse(format).map_err(ApiError::bad)?),
    };
    let name = clean_name(text_field(&body, "name")?.unwrap_or_default(), kind, format)
        .map_err(ApiError::bad)?;
    let url =
        clean_url(text_field(&body, "url")?.unwrap_or_default(), kind).map_err(ApiError::bad)?;
    let secret = match kind {
        Kind::Bark => None,
        Kind::Webhook => {
            clean_secret(text_field(&body, "secret")?.unwrap_or_default()).map_err(ApiError::bad)?
        }
    };
    let channel = Channel {
        id: uuid::Uuid::new_v4().to_string(),
        data: Data {
            name,
            kind,
            format,
            enabled: true,
            created_at: now(),
        },
        secrets: Secrets { url, secret },
        last: None,
    };
    blocking(move || {
        let _edit = state.push.channels.edits.lock().unwrap();
        if all(&state.store).map_err(ApiError::bad)?.len() >= LIMIT {
            return Err(ApiError::bad(format!("通知渠道最多 {LIMIT} 个")));
        }
        channel.save(&state.store).map_err(ApiError::bad)?;
        crate::log_info!("已添加通知渠道「{}」", channel.data.name);
        Ok((StatusCode::CREATED, Json(channel.view())))
    })
    .await
}

/// 改一個渠道：名稱、網址、格式（只有 Webhook）、密鑰（空的是不加簽）、啟用與停用；沒給的不動。種類不能改。
pub async fn update(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> Result<Json<Value>, ApiError> {
    let name = text_field(&body, "name")?.map(String::from);
    let url = text_field(&body, "url")?.map(String::from);
    let format = text_field(&body, "format")?
        .map(Format::parse)
        .transpose()
        .map_err(ApiError::bad)?;
    let secret = text_field(&body, "secret")?.map(String::from);
    let enabled = match &body["enabled"] {
        Value::Null => None,
        Value::Bool(enabled) => Some(*enabled),
        _ => return Err(ApiError::bad("请求格式有误")),
    };
    blocking(move || {
        let _edit = state.push.channels.edits.lock().unwrap();
        let mut channel = all(&state.store)
            .map_err(ApiError::bad)?
            .into_iter()
            .find(|channel| channel.id == id)
            .ok_or_else(not_found)?;
        let kind = channel.data.kind;
        if let Some(format) = format {
            if kind != Kind::Webhook {
                return Err(ApiError::bad("Bark 没有可选的格式"));
            }
            // 沒取過名的跟著格式換名稱。
            if channel.data.name == channel.data.format.unwrap_or(Format::Json).label() {
                channel.data.name = format.label().into();
            }
            channel.data.format = Some(format);
        }
        if let Some(name) = name {
            channel.data.name =
                clean_name(&name, kind, channel.data.format).map_err(ApiError::bad)?;
        }
        if let Some(url) = url {
            channel.secrets.url = clean_url(&url, kind).map_err(ApiError::bad)?;
        }
        if let Some(secret) = secret {
            if kind != Kind::Webhook {
                return Err(ApiError::bad("Bark 不需要密钥"));
            }
            channel.secrets.secret = clean_secret(&secret).map_err(ApiError::bad)?;
        }
        if let Some(enabled) = enabled {
            channel.data.enabled = enabled;
        }
        channel.save(&state.store).map_err(ApiError::bad)?;
        Ok(Json(channel.view()))
    })
    .await
}

pub async fn remove(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    blocking(move || {
        let _edit = state.push.channels.edits.lock().unwrap();
        let channel = all(&state.store)
            .map_err(ApiError::bad)?
            .into_iter()
            .find(|channel| channel.id == id)
            .ok_or_else(not_found)?;
        state
            .store
            .remove_notify_channel(&id)
            .map_err(ApiError::bad)?;
        crate::log_info!("已删除通知渠道「{}」", channel.data.name);
        Ok(Json(json!({"ok": true})))
    })
    .await
}

/// 「发送测试通知」：送一則測試通知到這個渠道（停用的也送），把結果交給設定頁，也記成最近一次的結果。
pub async fn test(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&state.store);
    let channel = blocking(move || {
        all(&store)
            .map_err(ApiError::bad)?
            .into_iter()
            .find(|channel| channel.id == id)
            .ok_or_else(not_found)
    })
    .await?;
    let message = Message::channel_test(now());
    let icon = state.push.channels.bark_icon(&state.store);
    let delivery = state
        .push
        .channels
        .send(
            &channel,
            &message,
            app_link(&state.store, &message).as_deref(),
            icon.as_deref(),
        )
        .await;
    let last = settle(&state.store, &channel, &message, &delivery);
    Ok(Json(json!({
        "ok": delivery.ok,
        "status": delivery.status,
        "reason": delivery.reason,
        "last": last,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::push::{Detail, Notice, ServerRef, SessionRef};

    const KEY: &str = "ynJ5Ft4atkMkWeo2PAvFhF";

    fn needs_you() -> Message {
        Message::notice(
            SessionRef {
                id: "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60".into(),
                name: "修复登录".into(),
                cli: "Claude Code".into(),
            },
            &Notice::NeedsYou {
                detail: None,
                waiting: true,
                bell: false,
            },
            &Detail {
                asking: Some("等你批准 · 运行 npm ci".into()),
                said: None,
            },
            1,
            1_764_000_000_123,
        )
    }

    #[test]
    fn bark_urls_keep_the_server_and_the_key() {
        let base = |text: &str| bark_base(text).map(|url| url.to_string());
        let official = format!("https://api.day.app/{KEY}");
        assert_eq!(
            base(&format!("https://api.day.app/{KEY}/")).unwrap(),
            official
        );
        assert_eq!(
            base(&format!(" https://api.day.app/{KEY} ")).unwrap(),
            official
        );
        // 複製範例時帶著範例的標題與內容（中文會被編碼）。
        assert_eq!(
            base(&format!(
                "https://api.day.app/{KEY}/%E6%8E%A8%E9%80%81%E6%A0%87%E9%A2%98/这里改成你自己的推送内容"
            ))
            .unwrap(),
            official
        );
        assert_eq!(
            base(&format!("https://api.day.app/{KEY}/Title/Body?sound=bell")).unwrap(),
            official
        );
        // 沒寫 https://。
        assert_eq!(base(&format!("api.day.app/{KEY}")).unwrap(), official);
        // 自己架的 bark-server：可能在某個路徑底下、用 http 與連接埠。
        assert_eq!(
            base(&format!("http://192.168.1.8:8080/bark/{KEY}/")).unwrap(),
            format!("http://192.168.1.8:8080/bark/{KEY}")
        );
        // 不是 bark-server 產生的 key（自己改過資料庫的）：整段路徑都留著。
        assert_eq!(
            base("https://bark.example.com/my-key/").unwrap(),
            "https://bark.example.com/my-key"
        );
        assert_eq!(
            base("https://api.day.app/").unwrap_err().to_string(),
            "网址中缺少设备密钥，请粘贴 Bark 应用显示的完整网址"
        );
        assert_eq!(base("").unwrap_err().to_string(), "请输入网址");
        assert_eq!(
            base("ftp://api.day.app/x").unwrap_err().to_string(),
            "网址需以 http:// 或 https:// 开头"
        );
        assert_eq!(
            base("https://api.day.app/a b").unwrap_err().to_string(),
            "网址不能包含空格或换行"
        );
    }

    #[test]
    fn signatures_follow_the_official_samples() {
        // 釘釘：hmac.new(secret, f"{timestamp}\n{secret}", sha256) 再 Base64；飛書：hmac.new(f"{timestamp}\n{secret}",
        // b"", sha256) 再 Base64。預期值用 Python 的 hmac 照官方範例算的。
        assert_eq!(
            dingtalk_sign("SECd0b6f0c3ab8e6a2c", 1_764_000_000_123),
            "I7gs9ax/hG7fi3f6Cz8oSWzpiuDVV6Wh7du7N+ED/jo="
        );
        assert_eq!(
            feishu_sign("hEtAa3hE5uQ0nIfp3yvLdb", 1_764_000_000),
            "q/g48eVEzcidN4Cw4oDOomDlYzY1GyDGRB1D7AOvzis="
        );
    }

    /// 這台的 backendId（測試用的）與這則「需要你」在 App 裡打開的網址。
    const BACKEND: &str = "0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b";
    const LINK: &str = "tapcode://session/6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60?server=0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b";

    #[test]
    fn requests_follow_each_service() {
        let message = needs_you();
        let at = 1_764_000_000_123;
        let link = message.app_link(BACKEND);
        assert_eq!(link.as_deref(), Some(LINK));
        let icon = Some("https://tap.example.com/api/v1/icon.png");
        let request = |kind, format, url: &str, secret| {
            outgoing(
                kind,
                format,
                url,
                secret,
                &message,
                link.as_deref(),
                icon,
                at,
            )
            .unwrap()
        };
        let text = "【Tap-Code】修复登录 · Claude Code\n等你批准 · 运行 npm ci";

        // Bark：點通知打開 App 裡的那個會話（url），並帶上 Tap-Code 圖示（icon）。
        let bark = request(
            Kind::Bark,
            None,
            &format!("https://api.day.app/{KEY}/"),
            None,
        );
        assert_eq!(bark.url.as_str(), format!("https://api.day.app/{KEY}"));
        assert_eq!(
            bark.body,
            json!({
                "title":"修复登录 · Claude Code",
                "body":"等你批准 · 运行 npm ci",
                "group":"Tap-Code",
                "level":"timeSensitive",
                "icon":"https://tap.example.com/api/v1/icon.png",
                "url":LINK
            })
        );

        // 通用 JSON：網址放在 appUrl。
        let generic = request(
            Kind::Webhook,
            Some(Format::Json),
            "https://example.com/hook",
            None,
        );
        assert_eq!(generic.url.as_str(), "https://example.com/hook");
        assert_eq!(
            generic.body,
            json!({
                "source": "tap-code",
                "event": "needs_you",
                "title": "修复登录 · Claude Code",
                "body": "等你批准 · 运行 npm ci",
                "session": {"id": "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60", "name": "修复登录", "cli": "Claude Code"},
                "folder": null,
                "appUrl": LINK,
                "server": null,
                "at": 1_764_000_000_123u64,
                "time": "2025-11-24T16:00:00.123Z",
            })
        );

        // 群機器人照舊只有文字：查不到各家打得開自訂 Scheme 的連結（見檔頭）。
        let wecom = request(
            Kind::Webhook,
            Some(Format::Wecom),
            "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=693a91f6-7xxx",
            None,
        );
        assert_eq!(
            wecom.url.as_str(),
            "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=693a91f6-7xxx"
        );
        assert_eq!(
            wecom.body,
            json!({"msgtype":"text","text":{"content":text}})
        );

        // 釘釘：沒加簽時網址照填的；加簽時網址多 timestamp 與網址編碼過的 sign。
        let ding_url = "https://oapi.dingtalk.com/robot/send?access_token=ab12cd34";
        let plain = request(Kind::Webhook, Some(Format::Dingtalk), ding_url, None);
        assert_eq!(plain.url.as_str(), ding_url);
        assert_eq!(
            plain.body,
            json!({"msgtype":"text","text":{"content":text}})
        );
        let signed = request(
            Kind::Webhook,
            Some(Format::Dingtalk),
            ding_url,
            Some(" SECd0b6f0c3ab8e6a2c "),
        );
        assert_eq!(
            signed.url.as_str(),
            format!(
                "{ding_url}&timestamp={at}&sign=I7gs9ax%2FhG7fi3f6Cz8oSWzpiuDVV6Wh7du7N%2BED%2Fjo%3D"
            )
        );
        let pairs = signed
            .url
            .query_pairs()
            .map(|(key, value)| (key.into_owned(), value.into_owned()))
            .collect::<Vec<_>>();
        assert_eq!(pairs[2].1, dingtalk_sign("SECd0b6f0c3ab8e6a2c", at));

        // 飛書：加簽時內容多秒數的 timestamp（字串）與 sign。
        let lark = request(
            Kind::Webhook,
            Some(Format::Feishu),
            "https://open.feishu.cn/open-apis/bot/v2/hook/0d4b0e2c-1111",
            Some("hEtAa3hE5uQ0nIfp3yvLdb"),
        );
        assert_eq!(
            lark.body,
            json!({"msg_type":"text","content":{"text":text},"timestamp":"1764000000","sign":"q/g48eVEzcidN4Cw4oDOomDlYzY1GyDGRB1D7AOvzis="})
        );
        let unsigned = request(
            Kind::Webhook,
            Some(Format::Feishu),
            "https://open.feishu.cn/open-apis/bot/v2/hook/0d4b0e2c-1111",
            Some("  "),
        );
        assert_eq!(
            unsigned.body,
            json!({"msg_type":"text","content":{"text":text}})
        );

        // 做完了的照一般的優先級；轉來的通知寫是哪一台，網址另帶會話所在那台的 backendId。
        let relayed = Message::relayed(
            ServerRef {
                id: "srv".into(),
                name: "Mac mini".into(),
                backend: Some("5c6d7e8f-0a1b-4c2d-8e3f-9a0b1c2d3e4f".into()),
            },
            &json!({"title":"修复登录 · Codex","body":"完成了 · 已修好","tag":"s9","url":"/#/s/s9?result",
                "event":"finished","session":{"id":"s9","name":"修复登录","cli":"Codex"}}),
            0,
            at,
        );
        let link = relayed.app_link(BACKEND);
        let relayed_link = "tapcode://session/s9?server=0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b&origin=5c6d7e8f-0a1b-4c2d-8e3f-9a0b1c2d3e4f";
        assert_eq!(link.as_deref(), Some(relayed_link));
        let bark = outgoing(
            Kind::Bark,
            None,
            &format!("https://api.day.app/{KEY}"),
            None,
            &relayed,
            link.as_deref(),
            None,
            at,
        )
        .unwrap();
        assert_eq!(bark.body["level"], "active");
        assert_eq!(bark.body["title"], "Mac mini · 修复登录 · Codex");
        assert_eq!(bark.body["url"], relayed_link);
        assert!(bark.body.get("icon").is_none());
        let generic = outgoing(
            Kind::Webhook,
            None,
            "https://example.com/hook",
            None,
            &relayed,
            link.as_deref(),
            None,
            at,
        )
        .unwrap();
        assert_eq!(generic.body["event"], "finished");
        assert_eq!(
            generic.body["server"],
            json!({"id":"srv","name":"Mac mini"})
        );
        assert_eq!(generic.body["session"]["id"], "s9");
        assert_eq!(generic.body["appUrl"], relayed_link);

        // 額度提醒：跟系統推送同一份標題與內容，沒有會話也就沒有網址（Bark 不帶 url，通用 JSON 的 appUrl 是 null）。
        let quota = Message::quota(
            "Claude Code 5 小时额度已用 82%".into(),
            "2 小时 10 分后重置".into(),
            "quota:claude:five_hour".into(),
            at,
        );
        assert!(quota.event.for_channels());
        let link = quota.app_link(BACKEND);
        assert_eq!(link, None);
        let bark = outgoing(
            Kind::Bark,
            None,
            &format!("https://api.day.app/{KEY}"),
            None,
            &quota,
            link.as_deref(),
            None,
            at,
        )
        .unwrap();
        assert_eq!(
            bark.body,
            json!({"title":"Claude Code 5 小时额度已用 82%","body":"2 小时 10 分后重置","group":"Tap-Code","level":"active"})
        );
        let generic = outgoing(
            Kind::Webhook,
            None,
            "https://example.com/hook",
            None,
            &quota,
            link.as_deref(),
            None,
            at,
        )
        .unwrap();
        assert_eq!(
            (
                generic.body["event"].as_str(),
                &generic.body["session"],
                &generic.body["appUrl"]
            ),
            (Some("quota"), &Value::Null, &Value::Null)
        );
        let wecom = outgoing(
            Kind::Webhook,
            Some(Format::Wecom),
            "https://example.com/x",
            None,
            &quota,
            link.as_deref(),
            None,
            at,
        )
        .unwrap();
        assert_eq!(
            wecom.body,
            json!({"msgtype":"text","text":{"content":"【Tap-Code】Claude Code 5 小时额度已用 82%\n2 小时 10 分后重置"}})
        );

        // 群機器人的文字一律帶著「Tap-Code」：設了自定义关键词也收得到。
        let test = Message::channel_test(at);
        for format in [Format::Wecom, Format::Dingtalk, Format::Feishu] {
            let body = outgoing(
                Kind::Webhook,
                Some(format),
                "https://example.com/x",
                None,
                &test,
                None,
                None,
                at,
            )
            .unwrap()
            .body
            .to_string();
            assert!(body.contains("【Tap-Code】Tap-Code"), "{body}");
        }
        let generic = outgoing(
            Kind::Webhook,
            None,
            "https://example.com/x",
            None,
            &test,
            None,
            None,
            at,
        )
        .unwrap();
        assert_eq!(
            (generic.body["event"].as_str(), &generic.body["session"]),
            (Some("test"), &Value::Null)
        );
    }

    #[test]
    fn answers_are_judged_per_service() {
        let ok = |kind, format, status, body: &str| judge(kind, format, status, body.as_bytes()).ok;
        let reason = |kind, format, status, body: &str| {
            judge(kind, format, status, body.as_bytes())
                .reason
                .unwrap_or_default()
        };
        assert!(ok(
            Kind::Bark,
            None,
            200,
            r#"{"code":200,"message":"success","timestamp":1}"#
        ));
        assert_eq!(
            reason(
                Kind::Bark,
                None,
                400,
                r#"{"code":400,"message":"failed to get device token: failed to get [abc] device token from database"}"#
            ),
            "HTTP 400：failed to get device token: failed to get [abc] device token from database"
        );
        assert!(ok(
            Kind::Webhook,
            Some(Format::Wecom),
            200,
            r#"{"errcode":0,"errmsg":"ok"}"#
        ));
        assert_eq!(
            reason(
                Kind::Webhook,
                Some(Format::Wecom),
                200,
                r#"{"errcode":93000,"errmsg":"invalid webhook url"}"#
            ),
            "invalid webhook url（错误码 93000）"
        );
        assert_eq!(
            reason(
                Kind::Webhook,
                Some(Format::Dingtalk),
                200,
                r#"{"errcode":310000,"errmsg":"keywords not in content"}"#
            ),
            "keywords not in content（错误码 310000）"
        );
        assert!(ok(
            Kind::Webhook,
            Some(Format::Feishu),
            200,
            r#"{"code":0,"msg":"success","data":{}}"#
        ));
        assert!(ok(
            Kind::Webhook,
            Some(Format::Feishu),
            200,
            r#"{"StatusCode":0,"StatusMessage":"success"}"#
        ));
        assert_eq!(
            reason(
                Kind::Webhook,
                Some(Format::Feishu),
                200,
                r#"{"code":19021,"msg":"sign match fail or timestamp is not within one hour from current time"}"#
            ),
            "sign match fail or timestamp is not within one hour from current time（错误码 19021）"
        );
        assert_eq!(
            reason(
                Kind::Webhook,
                Some(Format::Feishu),
                200,
                r#"{"code":19024}"#
            ),
            "服务返回错误（错误码 19024）"
        );
        // 通用 JSON 只看 HTTP：2xx 都算送到。
        assert!(ok(Kind::Webhook, Some(Format::Json), 204, ""));
        assert!(ok(
            Kind::Webhook,
            Some(Format::Json),
            200,
            r#"{"errcode":5}"#
        ));
        assert_eq!(
            reason(
                Kind::Webhook,
                Some(Format::Json),
                500,
                "<html><body>Bad</body></html>"
            ),
            "HTTP 500"
        );
        assert_eq!(
            reason(Kind::Webhook, Some(Format::Json), 404, "Not Found\nmore"),
            "HTTP 404：Not Found"
        );
        assert_eq!(judge(Kind::Bark, None, 301, b"").status, Some(301));
    }

    #[test]
    fn reasons_never_carry_the_key_the_url_or_the_notice() {
        let message = needs_you();
        let url = format!("https://bark.example.com/{KEY}");
        let reason = format!(
            "HTTP 400：failed to get device token: failed to get [{KEY}] device token from database"
        );
        let clean = redact(&reason, &url, None, &message);
        assert_eq!(
            clean,
            "HTTP 400：failed to get device token: failed to get [***] device token from database"
        );
        // 群機器人的 token 在查詢參數裡；密鑰、整個網址與通知的內容都不留。
        let url =
            "https://oapi.dingtalk.com/robot/send?access_token=0123456789abcdef0123456789abcdef";
        let reason = format!(
            "posted to {url}: token 0123456789abcdef0123456789abcdef secret SECd0b6f0c3ab8e6a2c body 等你批准 · 运行 npm ci"
        );
        let clean = redact(&reason, url, Some("SECd0b6f0c3ab8e6a2c"), &message);
        assert!(!clean.contains("0123456789abcdef"), "{clean}");
        assert!(!clean.contains("SECd0b6f0c3ab8e6a2c"), "{clean}");
        assert!(!clean.contains("运行 npm ci"), "{clean}");
        assert!(!clean.contains("dingtalk.com/robot"), "{clean}");
        // 短的一般字照留；很長的截短。
        assert_eq!(
            redact(
                "HTTP 404：Not Found",
                "https://example.com/hook",
                None,
                &message
            ),
            "HTTP 404：Not Found"
        );
        assert_eq!(
            redact(
                &"长".repeat(500),
                "https://example.com/hook",
                None,
                &message
            )
            .chars()
            .count(),
            REASON_CHARS
        );
    }

    #[test]
    fn names_urls_and_secrets_are_checked() {
        assert_eq!(clean_name("", Kind::Bark, None).unwrap(), "Bark");
        assert_eq!(
            clean_name("  ", Kind::Webhook, Some(Format::Dingtalk)).unwrap(),
            "钉钉群机器人"
        );
        assert_eq!(clean_name("", Kind::Webhook, None).unwrap(), "Webhook");
        assert_eq!(
            clean_name(" 我的 iPhone ", Kind::Bark, None).unwrap(),
            "我的 iPhone"
        );
        assert_eq!(
            clean_name("第一行\n第二行", Kind::Bark, None)
                .unwrap_err()
                .to_string(),
            "名称不能包含换行"
        );
        assert!(clean_name(&"名".repeat(41), Kind::Bark, None).is_err());
        assert_eq!(
            clean_url(
                &format!("https://api.day.app/{KEY}/这里改成你自己的推送内容"),
                Kind::Bark
            )
            .unwrap(),
            format!("https://api.day.app/{KEY}")
        );
        assert_eq!(
            clean_url("example.com/hook?x=1", Kind::Webhook).unwrap(),
            "https://example.com/hook?x=1"
        );
        assert_eq!(
            clean_url(
                &format!("https://example.com/{}", "a".repeat(2100)),
                Kind::Webhook
            )
            .unwrap_err()
            .to_string(),
            "网址过长"
        );
        assert_eq!(clean_secret("  ").unwrap(), None);
        assert_eq!(clean_secret(" SEC1 ").unwrap().as_deref(), Some("SEC1"));
        assert!(clean_secret("SEC 1").is_err());
    }

    /// 本機的假接收端：照路徑回應（`slow` 等 2 秒，`bad` 回 Bark 式的 400，其他 200）。
    async fn receiver() -> String {
        use axum::{routing::post, Router};
        let app = Router::new()
            .route(
                "/slow",
                post(|| async {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    "{}"
                }),
            )
            .route(
                "/bad/{key}",
                post(|Path(key): Path<String>| async move {
                    (
                        StatusCode::BAD_REQUEST,
                        format!(r#"{{"code":400,"message":"failed to get device token: failed to get [{key}] device token from database"}}"#),
                    )
                }),
            )
            .route("/ok/{key}", post(|| async { r#"{"code":200,"message":"success"}"# }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await });
        format!("http://{address}")
    }

    fn channel(kind: Kind, url: String) -> Channel {
        Channel {
            id: "c".into(),
            data: Data {
                name: "测试".into(),
                kind,
                format: (kind == Kind::Webhook).then_some(Format::Json),
                enabled: true,
                created_at: 1,
            },
            secrets: Secrets { url, secret: None },
            last: None,
        }
    }

    #[tokio::test]
    async fn sends_are_bounded_in_time_and_report_why_they_failed() {
        let base = receiver().await;
        let channels = Channels::with_timeout(Duration::from_millis(400)).unwrap();
        let message = needs_you();
        let delivered = channels
            .send(
                &channel(Kind::Bark, format!("{base}/ok/{KEY}")),
                &message,
                None,
                None,
            )
            .await;
        assert_eq!(
            delivered,
            Delivery {
                ok: true,
                status: Some(200),
                reason: None
            }
        );
        // 等太久：照上限放棄。
        let slow = channels
            .send(
                &channel(Kind::Webhook, format!("{base}/slow")),
                &message,
                None,
                None,
            )
            .await;
        assert!(!slow.ok);
        assert_eq!(slow.reason.as_deref(), Some("请求超时（10 秒）"));
        // 服務拒絕：原因裡的 key 換掉。
        let rejected = channels
            .send(
                &channel(Kind::Bark, format!("{base}/bad/{KEY}")),
                &message,
                None,
                None,
            )
            .await;
        assert_eq!(rejected.status, Some(400));
        assert_eq!(
            rejected.reason.as_deref(),
            Some("HTTP 400：failed to get device token: failed to get [***] device token from database")
        );
        // 連不上。
        let closed = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            drop(listener);
            port
        };
        let refused = channels
            .send(
                &channel(Kind::Webhook, format!("http://127.0.0.1:{closed}/hook")),
                &message,
                None,
                None,
            )
            .await;
        assert!(!refused.ok);
        assert!(refused.reason.unwrap().starts_with("无法连接："));
    }

    #[test]
    fn bark_icon_url_derives_from_public_https_origin_or_env_override() {
        assert_eq!(
            resolve_bark_icon(None, Some("https://tap.example.com")).as_deref(),
            Some("https://tap.example.com/api/v1/icon.png")
        );
        assert_eq!(
            resolve_bark_icon(None, Some("https://my-host.tail1234.ts.net:8443")).as_deref(),
            Some("https://my-host.tail1234.ts.net:8443/api/v1/icon.png")
        );
        // 本機與非 HTTPS 不送無效圖示網址給手機。
        assert_eq!(resolve_bark_icon(None, Some("http://127.0.0.1:3001")), None);
        assert_eq!(
            resolve_bark_icon(None, Some("http://tap.example.com")),
            None
        );
        assert_eq!(resolve_bark_icon(None, None), None);
        // 環境變數覆蓋與停用。
        assert_eq!(
            resolve_bark_icon(
                Some("https://cdn.example.com/custom.png"),
                Some("https://tap.example.com")
            )
            .as_deref(),
            Some("https://cdn.example.com/custom.png")
        );
        assert_eq!(
            resolve_bark_icon(Some("off"), Some("https://tap.example.com")),
            None
        );

        // 從請求標頭抽出公開來源：優先 Origin，其次反代 X-Forwarded-Proto: https + Host。
        let mut headers = HeaderMap::new();
        headers.insert(header::ORIGIN, "https://tap.example.com".parse().unwrap());
        assert_eq!(
            header_public_origin(&headers).as_deref(),
            Some("https://tap.example.com")
        );
        let mut forwarded = HeaderMap::new();
        forwarded.insert(header::HOST, "tap-app.example.com".parse().unwrap());
        forwarded.insert("x-forwarded-proto", "https".parse().unwrap());
        assert_eq!(
            header_public_origin(&forwarded).as_deref(),
            Some("https://tap-app.example.com")
        );
        forwarded.insert("x-forwarded-proto", "http".parse().unwrap());
        assert_eq!(header_public_origin(&forwarded), None);

        // 持久化到 settings 後重新開啟仍記得住。
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let channels = Channels::open(&store).unwrap();
        channels.remember_headers(&store, &headers);
        assert_eq!(
            store.setting(PUBLIC_ORIGIN_SETTING).unwrap().as_deref(),
            Some("https://tap.example.com")
        );
        let reopened = Channels::open(&store).unwrap();
        assert_eq!(
            reopened.bark_icon(&store).as_deref(),
            Some("https://tap.example.com/api/v1/icon.png")
        );
    }
}
