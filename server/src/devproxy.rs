//! 頁面已不再使用，供舊用戶端相容，待內建瀏覽器方案決定去留。
//!
//! 開發伺服器預覽：在手機上看會話開起來的開發伺服器（例如 Vite 的 5173），不必部署。
//!
//! - 預覽用另一個主機名稱：Tap-Code 是 `tap-app.cdn.example`，5173 的預覽是 `tap-app-5173.cdn.example`
//!   （萬用的 DNS 與憑證已經涵蓋，反向代理把這種主機名稱整個交給後端，見 docs/deployment.md）；
//!   本機測試時是 `p5173.localhost:<port>`。跟 Tap-Code 不同源：預覽的頁面（你的專案、它的套件）
//!   讀不到 Tap-Code 存在瀏覽器裡的登入。
//! - 從 Tap-Code 打開（`open`）：用登入換一張 60 秒、只能用一次的票，帶著票打開預覽網址；後端把票
//!   換成只在那個主機名稱有效的 cookie（HttpOnly，一小時，一直在用就延長），之後的請求憑 cookie 轉給
//!   本機的那個連接埠（HTTP 與 WebSocket，熱更新照樣能用）。Host 改成 `localhost:<port>`，開發伺服器的
//!   主機檢查才會過。
//! - 只能在 Tap-Code 的頁面裡用（`embedded`，每個請求都看）：預覽的網址只是讓預覽的頁面跟 Tap-Code
//!   不同源（同源的話，預覽的專案與它的套件讀得到 Tap-Code 的登入），請求一樣進 Tap-Code 的後端，由
//!   它替你去連本機的那個連接埠。換頁只能在框裡（Tap-Code 帶著票進來，或預覽自己的頁面換頁），直接
//!   在分頁打開、別的頁面嵌進去都不行；其他請求只收預覽自己的頁面發的（Fetch Metadata，WebSocket 看
//!   Origin），別的網頁（包括另一個預覽）拿不到它的 cookie 能做的事。
//! - 連接埠：會話開起來的會列出來；也可以自己輸入本機的任何連接埠（1024 以上，Tap-Code 自己的不行）。
//! - 列出會話開起來的連接埠（`ports`）：會話程序樹裡、或同一個終端工作階段裡（在背景開、父程序已經
//!   結束的）的程序正在聽的 TCP 連接埠。
//! - 標注（你在預覽裡按「标注」、同意之後才開）：打開預覽時帶上 `bridge`，這個預覽的 HTML 頁面
//!   會多載入一段標注腳本（`/__tap/bridge.js`，bridge/ 建置的 tap-bridge.js；前面另有一支一載入就記報錯的
//!   `/__tap/early.js`，見 `inject_script`）。它只用 postMessage 跟打開預覽的那個 Tap-Code 頁面說話
//!   （經「服务器」轉過來的照轉過來的頁面來源，見 `opener_of`）：你點選元素時回傳元素的描述，按截圖時回傳
//!   這一屏的圖。Tap-Code 讀不到預覽頁的 DOM，預覽頁也拿不到 Tap-Code 的登入；沒開標注的預覽什麼都不注入。

use crate::{
    system::{self, Listening},
    AppState,
};
use axum::{
    body::Body,
    extract::{Request, State},
    http::{header, HeaderMap, HeaderValue, StatusCode, Uri},
    middleware::Next,
    response::{IntoResponse, Response},
};
use hyper_util::rt::TokioIo;
use serde::Serialize;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

const COOKIE: &str = "__tap_dev";
const TICKET_MS: u64 = 60_000;
/// cookie 有效多久（一直在用就一直延長）。
const SESSION_MS: u64 = 3_600_000;

#[derive(Default)]
pub struct DevProxy {
    /// 票：值 → 那張票打開的預覽。
    tickets: Mutex<HashMap<String, Visit>>,
    /// cookie：值 → 那個 cookie 打開的預覽（一直在用就一直延長）。
    cookies: Mutex<HashMap<String, Visit>>,
    /// 每個連接埠最後打開的頁面（路徑與查詢）：開標注要重新載入時回到同一頁，不必回首頁。
    /// 單頁應用在頁面裡換的路由後端看不到，記的是最後一次整頁載入的那一頁。
    pages: Mutex<HashMap<u16, String>>,
}

/// 一個打開的預覽：哪個連接埠、到期，與開了標注時打開它的 Tap-Code 頁面的來源（標注腳本只跟它說話）。
#[derive(Clone)]
struct Visit {
    port: u16,
    expires: u64,
    bridge: Option<String>,
}

/// 經「服务器」轉過來的請求（servers.rs 的 `forward`）帶著打開它的頁面的來源：頁面的 Origin 是本機的，
/// 不能照樣帶過去（這台的來源檢查只收自己的），本機驗證過之後改寫在這個標頭裡。
pub(crate) const RELAYED_ORIGIN: &str = "x-tap-code-origin";

/// 請求的 Origin，限乾淨的來源（見 [`clean_origin`]）。
pub(crate) fn origin_of(headers: &HeaderMap) -> Option<String> {
    clean_origin(headers.get(header::ORIGIN)?.to_str().ok()?)
}

/// 標注腳本只回應這個來源：`https://tap.example.com`、`http://127.0.0.1:3299` 這種，不收別的字元。
fn clean_origin(origin: &str) -> Option<String> {
    let rest = origin
        .strip_prefix("https://")
        .or_else(|| origin.strip_prefix("http://"))?;
    let plain = !rest.is_empty()
        && rest
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-:[]".contains(&byte));
    plain.then(|| origin.to_string())
}

/// 開了標注的預覽要跟哪個 Tap-Code 頁面說話：請求自己的 Origin（瀏覽器與 App 直接連這台）；沒有 Origin 時
/// 照經「服务器」轉過來的 [`RELAYED_ORIGIN`]（連到這台的那台後端驗證過頁面的 Origin 才帶上）。帶了 Origin 的
/// 請求不看那個標頭：頁面不能另外指定標注腳本跟誰說話。只在要憑據的路由用：能把這個標頭送到這裡的，是拿著這台
/// 發的憑據的用戶端（例如配對過的那台後端），它本來就能開終端、讀檔案，指定這個來源不會多拿到什麼。
pub(crate) fn opener_of(headers: &HeaderMap) -> Option<String> {
    if headers.contains_key(header::ORIGIN) {
        return origin_of(headers);
    }
    clean_origin(headers.get(RELAYED_ORIGIN)?.to_str().ok()?)
}

fn now() -> u64 {
    crate::storage::now()
}

fn secret() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// 預覽的主機名稱裡的連接埠：`tap-app-5173.cdn.example`、`p5173.localhost`；不是預覽的主機是 None。
pub fn dev_port(host: &str) -> Option<u16> {
    let name = host.rsplit_once(':').map_or(host, |(name, port)| {
        if port.bytes().all(|byte| byte.is_ascii_digit()) {
            name
        } else {
            host
        }
    });
    let name = name.to_ascii_lowercase();
    let (first, _) = name.split_once('.')?;
    // 本機測試的 p5173.localhost，或一般的 <名稱>-<連接埠>.<網域>。
    let digits = match first.strip_prefix('p') {
        Some(digits) if name.ends_with(".localhost") && digits.parse::<u16>().is_ok() => digits,
        _ => first.rsplit_once('-')?.1,
    };
    if !(2..=5).contains(&digits.len()) || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    digits.parse::<u16>().ok().filter(|port| *port >= 1024)
}

/// Tap-Code 的主機名稱換成某個連接埠的預覽主機名稱。
pub fn dev_host(host: &str, port: u16) -> Option<String> {
    let (name, suffix) = match host.rsplit_once(':') {
        Some((name, number)) if number.bytes().all(|byte| byte.is_ascii_digit()) => {
            (name, format!(":{number}"))
        }
        _ => (host, String::new()),
    };
    if name == "localhost" || name.parse::<std::net::IpAddr>().is_ok() {
        return Some(format!("p{port}.localhost{suffix}"));
    }
    let (first, rest) = name.split_once('.')?;
    Some(format!("{first}-{port}.{rest}{suffix}"))
}

fn secure(headers: &HeaderMap, host: &str) -> bool {
    match headers
        .get("x-forwarded-proto")
        .and_then(|value| value.to_str().ok())
    {
        Some(proto) => proto.eq_ignore_ascii_case("https"),
        None => {
            !(host.starts_with("localhost")
                || host.starts_with("127.")
                || host.contains(".localhost"))
        }
    }
}

impl DevProxy {
    /// 用登入換一張票，傳回帶著票的預覽網址。`bridge`：這個預覽開標注（見模組說明），標注腳本跟打開它的
    /// 頁面說話（[`opener_of`]：經「服务器」轉過來的請求照轉過來的頁面來源）。
    pub fn open(&self, headers: &HeaderMap, port: u16, path: &str, bridge: bool) -> Option<String> {
        let host = headers.get(header::HOST)?.to_str().ok()?;
        let target = dev_host(host, port)?;
        let bridge = if bridge {
            Some(opener_of(headers)?)
        } else {
            None
        };
        let ticket = secret();
        let at = now();
        let mut tickets = self.tickets.lock().unwrap();
        tickets.retain(|_, visit| visit.expires > at);
        tickets.insert(
            ticket.clone(),
            Visit {
                port,
                expires: at + TICKET_MS,
                bridge,
            },
        );
        let scheme = if secure(headers, host) {
            "https"
        } else {
            "http"
        };
        let next: String = url_encode(if path.starts_with('/') { path } else { "/" });
        Some(format!(
            "{scheme}://{target}/__tap/enter?ticket={ticket}&next={next}"
        ))
    }

    fn enter(&self, port: u16, ticket: &str) -> Option<String> {
        let at = now();
        let visit = self.tickets.lock().unwrap().remove(ticket)?;
        if visit.port != port || visit.expires <= at {
            return None;
        }
        let cookie = secret();
        let mut cookies = self.cookies.lock().unwrap();
        cookies.retain(|_, visit| visit.expires > at);
        cookies.insert(
            cookie.clone(),
            Visit {
                expires: at + SESSION_MS,
                ..visit
            },
        );
        Some(cookie)
    }

    /// 這個連接埠最後打開的頁面；沒打開過是 None。
    pub fn last_page(&self, port: u16) -> Option<String> {
        self.pages.lock().unwrap().get(&port).cloned()
    }

    fn visited(&self, port: u16, uri: &Uri) {
        let Some(path) = uri.path_and_query().map(|path| path.as_str()) else {
            return;
        };
        if path.starts_with("/__tap/") || path.len() > 2048 {
            return;
        }
        self.pages.lock().unwrap().insert(port, path.to_string());
    }

    /// 這個請求帶的 cookie 能不能看這個連接埠；能的話傳回那個預覽（開了標注沒有）。
    fn allowed(&self, port: u16, headers: &HeaderMap) -> Option<Visit> {
        let value = cookie(headers)?;
        let at = now();
        let mut cookies = self.cookies.lock().unwrap();
        let visit = cookies.get_mut(&value)?;
        if visit.port != port || visit.expires <= at {
            return None;
        }
        visit.expires = at + SESSION_MS;
        Some(visit.clone())
    }
}

fn url_encode(text: &str) -> String {
    text.bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => {
                (byte as char).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

fn url_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let hex = |byte: u8| (byte as char).to_digit(16);
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let byte = bytes[index];
        if byte == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) = (hex(bytes[index + 1]), hex(bytes[index + 2])) {
                out.push((high * 16 + low) as u8);
                index += 3;
                continue;
            }
        }
        out.push(if byte == b'+' { b' ' } else { byte });
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn query(uri: &Uri, key: &str) -> Option<String> {
    uri.query()?.split('&').find_map(|pair| {
        let (name, value) = pair.split_once('=')?;
        (name == key).then(|| url_decode(value))
    })
}

/// 請求帶的預覽 cookie。
fn cookie(headers: &HeaderMap) -> Option<String> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(';'))
        .find_map(|pair| {
            let (name, value) = pair.trim().split_once('=')?;
            (name == COOKIE).then(|| value.to_string())
        })
}

/// 轉給開發伺服器的 Cookie 拿掉 Tap-Code 自己的那一個。
fn strip_cookie(headers: &mut HeaderMap) {
    let rest: Vec<String> = headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(';'))
        .map(str::trim)
        .filter(|pair| !pair.is_empty() && !pair.starts_with(&format!("{COOKIE}=")))
        .map(String::from)
        .collect();
    headers.remove(header::COOKIE);
    if !rest.is_empty() {
        if let Ok(value) = HeaderValue::from_str(&rest.join("; ")) {
            headers.insert(header::COOKIE, value);
        }
    }
}

fn page(status: StatusCode, title: &str, message: &str) -> Response {
    let html = format!(
        "<!doctype html><html lang=\"zh-CN\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>{title}</title><body style=\"font:15px/1.6 -apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;margin:0;display:grid;place-items:center;min-height:100vh;background:#fafafa;color:#27272a\"><main style=\"max-width:340px;padding:24px;text-align:center\"><h1 style=\"font-size:17px;margin:0 0 8px\">{title}</h1><p style=\"margin:0;color:#71717a\">{message}</p></main></body></html>"
    );
    (
        status,
        [
            (header::CONTENT_TYPE, "text/html; charset=utf-8"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        html,
    )
        .into_response()
}

/// Tap-Code 自己在聽的連接埠（後端實際聽的位址）：預覽不開自己。允許的來源裡預設的
/// `http://localhost:5173` 只是本機開發時 Vite 的位址，不算——5173 是別的程式（大多數 Vite 專案的
/// 預設），Tap-Code 自己前端的開發伺服器也可以在預覽裡看。
pub fn own_port(state: &AppState, port: u16) -> bool {
    state.listening.iter().any(|address| address.port() == port)
}

/// 這個請求是不是在 Tap-Code 的頁面裡、由預覽自己發的（見模組說明）。`own`：預覽自己的來源
/// （`https://tap-app-5173.cdn.…`）；`enter`：Tap-Code 帶著票打開預覽的那一下（票本身證明是 Tap-Code
/// 開的，只看它是不是在框裡）。
fn embedded(headers: &HeaderMap, own: &str, enter: bool) -> bool {
    let get = |name: &str| {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .map(str::to_ascii_lowercase)
    };
    let origin = get("origin");
    // WebSocket（熱更新）：一定帶著 Origin，要是預覽自己的頁面。
    if headers.contains_key(header::UPGRADE) {
        return origin.as_deref() == Some(own);
    }
    let Some(site) = get("sec-fetch-site") else {
        // 不送 Fetch Metadata 的舊瀏覽器：看 Origin、Referer 是不是預覽自己。
        if enter {
            return true;
        }
        let referer = get("referer");
        return origin.as_deref() == Some(own)
            || referer
                .is_some_and(|referer| referer == own || referer.starts_with(&format!("{own}/")));
    };
    if get("sec-fetch-mode").as_deref() == Some("navigate") {
        // 換頁只能在框裡：Tap-Code 帶著票進來，或預覽自己的頁面換頁（連結、重新整理）。
        let framed = matches!(get("sec-fetch-dest").as_deref(), Some("iframe" | "frame"));
        framed && (enter || site == "same-origin")
    } else {
        site == "same-origin"
    }
}

/// 換好 cookie 之後由這一頁自己換到要看的那一頁：這樣那一次換頁是預覽自己發的（同源），不是
/// Tap-Code 的頁面（轉址的話還算 Tap-Code 發的，見 `embedded`）。
fn enter_page(next: &str, cookie: String) -> Response {
    // 放進 <script> 的字串：JSON 編碼，`<` 換成 \u003c，關不掉 script 標籤。
    let target = serde_json::to_string(next)
        .unwrap_or_else(|_| "\"/\"".into())
        .replace('<', "\\u003c");
    let body = format!(
        "<!doctype html><meta charset=\"utf-8\"><title>Tap-Code</title><script>location.replace({target})</script>"
    );
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/html; charset=utf-8")
        .header(header::SET_COOKIE, cookie)
        .header(header::CACHE_CONTROL, "no-store")
        .header(header::REFERRER_POLICY, "no-referrer")
        .body(Body::from(body))
        .unwrap_or_default()
}

/// 最外層：預覽的主機名稱整個轉給開發伺服器（包括 /api 這些路徑），其他照常交給 Tap-Code。
pub async fn route(State(state): State<Arc<AppState>>, request: Request, next: Next) -> Response {
    let host = request
        .headers()
        .get(header::HOST)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default();
    let Some(port) = dev_port(host) else {
        return next.run(request).await;
    };
    let proxy = &state.devproxy;
    let own = format!(
        "{}://{}",
        if secure(request.headers(), host) {
            "https"
        } else {
            "http"
        },
        host.to_ascii_lowercase()
    );
    if request.uri().path() == "/__tap/enter" {
        // 只能在 Tap-Code 的頁面裡打開（直接在分頁開不行；票不用掉）。
        if !embedded(request.headers(), &own, true) {
            return page(
                StatusCode::FORBIDDEN,
                "只能在 Tap-Code 里打开",
                "预览只在 Tap-Code 的页面里显示，不能在别的分页或网页里打开。",
            );
        }
        let secure = secure(request.headers(), host);
        let ticket = query(request.uri(), "ticket").unwrap_or_default();
        let next = query(request.uri(), "next")
            .filter(|path| path.starts_with('/') && !path.starts_with("//"))
            .unwrap_or_else(|| "/".into());
        let Some(value) = proxy.enter(port, &ticket) else {
            return page(
                StatusCode::FORBIDDEN,
                "预览链接已失效",
                "请回到 Tap-Code 重新打开这个预览。",
            );
        };
        let cookie = format!(
            "{COOKIE}={value}; Path=/; HttpOnly; SameSite=Lax; Max-Age={}{}",
            SESSION_MS / 1000,
            if secure { "; Secure" } else { "" }
        );
        return enter_page(&next, cookie);
    }
    let Some(visit) = proxy.allowed(port, request.headers()) else {
        return page(
            StatusCode::UNAUTHORIZED,
            "需要从 Tap-Code 打开",
            "这是 Tap-Code 的开发服务器预览，请在 Tap-Code 的会话里打开。",
        );
    };
    // 每個請求都看：只收 Tap-Code 頁面裡、預覽自己發的請求。
    if !embedded(request.headers(), &own, false) {
        return page(
            StatusCode::FORBIDDEN,
            "只能在 Tap-Code 里打开",
            "预览只在 Tap-Code 的页面里显示，不能在别的分页或网页里打开。",
        );
    }
    if let Some(file) = request
        .uri()
        .path()
        .strip_prefix("/__tap/")
        .and_then(bridge_file)
    {
        return bridge_script(file, visit.bridge.is_some());
    }
    if wants_page(request.headers()) {
        proxy.visited(port, request.uri());
    }
    forward(port, request, visit.bridge).await
}

/// 標注用的腳本：預覽頁裡 `__tap/` 後面的名稱對到 bridge/ 建置的檔（標注腳本、插在它前面的記錄腳本，見
/// [`inject_script`]）；別的名稱是 None（交給開發伺服器、檔案預覽的相對資源）。
pub(crate) fn bridge_file(name: &str) -> Option<&'static str> {
    match name {
        "bridge.js" => Some("tap-bridge.js"),
        "early.js" => Some("tap-bridge-early.js"),
        _ => None,
    }
}

/// 標注用的腳本（[`bridge_file`] 的檔）：只給開了標注的預覽。
pub(crate) fn bridge_script(file: &str, enabled: bool) -> Response {
    let script = enabled
        .then(|| crate::update::annotation_script(file))
        .flatten();
    match script {
        Some(bytes) => (
            [
                (header::CONTENT_TYPE, "text/javascript; charset=utf-8"),
                (header::CACHE_CONTROL, "no-cache"),
            ],
            bytes,
        )
            .into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

/// 開了標注的預覽：HTML 頁面最多讀這麼多來加標注腳本。
const PAGE_LIMIT: usize = 8 * 1024 * 1024;

/// 在 HTML 的 `<head>` 後面加上標注腳本，告訴它只跟哪個來源說話。沒有 `<head>` 時放在 `<html>`
/// 或 `<!doctype>` 後面：放到 doctype 前面，瀏覽器會改用相容模式排版，整個頁面都會變樣。
pub fn inject_bridge(html: &[u8], parent: &str) -> Vec<u8> {
    inject_script(html, "/__tap/early.js", "/__tap/bridge.js", parent)
}

/// 同上，兩支腳本從 `early`、`bridge` 載入（檔案預覽在它自己的路徑底下，見 preview.rs）。標注腳本是 defer（不擋頁面
/// 解析，頁面的 DOM 好了才掛上），頁面在 `<head>` 裡同步執行的腳本比它先跑：前面先放一支很小、不 defer 的記錄腳本，
/// 一載入就開始記報錯，標注腳本載入後接手（bridge/src/watchErrors.ts）。兩支都是同源的外部檔：頁面的 CSP 常常只
/// 允許同源的腳本（`script-src 'self'`），inline 的會被擋下。
pub fn inject_script(html: &[u8], early: &str, bridge: &str, parent: &str) -> Vec<u8> {
    let tag = format!(
        "<script src=\"{early}\"></script><script src=\"{bridge}\" data-tap-parent=\"{parent}\" defer></script>"
    );
    let lower = html.to_ascii_lowercase();
    let after = |opening: &[u8]| {
        memchr::memmem::find(&lower, opening)
            .and_then(|start| memchr::memchr(b'>', &lower[start..]).map(|end| start + end + 1))
    };
    let at = after(b"<head")
        .or_else(|| after(b"<html"))
        .or_else(|| after(b"<!doctype"))
        .unwrap_or(0);
    let mut out = Vec::with_capacity(html.len() + tag.len());
    out.extend_from_slice(&html[..at]);
    out.extend_from_slice(tag.as_bytes());
    out.extend_from_slice(&html[at..]);
    out
}

/// 請求要的是一個頁面（瀏覽器打開網址、iframe 載入），不是腳本、圖片或 API。
fn wants_page(headers: &HeaderMap) -> bool {
    let dest = headers
        .get("sec-fetch-dest")
        .and_then(|value| value.to_str().ok());
    match dest {
        Some(dest) => matches!(dest, "document" | "iframe"),
        None => headers
            .get(header::ACCEPT)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|accept| accept.starts_with("text/html")),
    }
}

async fn connect(port: u16) -> std::io::Result<tokio::net::TcpStream> {
    let attempt = |address: &'static str| async move {
        tokio::time::timeout(
            Duration::from_secs(3),
            tokio::net::TcpStream::connect((address, port)),
        )
        .await
        .unwrap_or_else(|_| Err(std::io::ErrorKind::TimedOut.into()))
    };
    match attempt("127.0.0.1").await {
        Ok(stream) => Ok(stream),
        Err(_) => attempt("::1").await,
    }
}

/// 逐跳的標頭（不轉給下一站）；WebSocket 升級時留著 Connection 與 Upgrade。
fn scrub(headers: &mut HeaderMap, upgrade: bool) {
    let listed: Vec<String> = headers
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .map(|name| name.trim().to_ascii_lowercase())
        .filter(|name| !name.is_empty() && name != "upgrade")
        .collect();
    for name in listed {
        headers.remove(name.as_str());
    }
    for name in [
        "keep-alive",
        "proxy-connection",
        "te",
        "trailer",
        "transfer-encoding",
    ] {
        headers.remove(name);
    }
    if !upgrade {
        headers.remove(header::CONNECTION);
        headers.remove(header::UPGRADE);
    }
}

async fn forward(port: u16, mut request: Request, bridge: Option<String>) -> Response {
    let upgrade = request.headers().contains_key(header::UPGRADE);
    // 開了標注、要的是頁面：請開發伺服器不要壓縮，才加得進標注腳本。
    let bridge = bridge.filter(|_| !upgrade && wants_page(request.headers()));
    if bridge.is_some() {
        request.headers_mut().remove(header::ACCEPT_ENCODING);
    }
    let client_upgrade = upgrade
        .then(|| {
            request
                .extensions_mut()
                .remove::<hyper::upgrade::OnUpgrade>()
        })
        .flatten();
    let stream = match connect(port).await {
        Ok(stream) => stream,
        Err(_) => {
            return page(
                StatusCode::BAD_GATEWAY,
                "开发服务器没有在运行",
                &format!("本机的 {port} 端口连不上，可能已经停了。"),
            )
        }
    };
    let Ok((mut sender, connection)) = hyper::client::conn::http1::Builder::new()
        .handshake(TokioIo::new(stream))
        .await
    else {
        return page(
            StatusCode::BAD_GATEWAY,
            "开发服务器没有回应",
            "请稍后再试。",
        );
    };
    tokio::spawn(async move {
        let _ = connection.with_upgrades().await;
    });
    let (mut parts, body) = request.into_parts();
    let forwarded_host = parts
        .headers
        .get(header::HOST)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default()
        .to_string();
    parts.uri = parts
        .uri
        .path_and_query()
        .map(|path| path.as_str())
        .unwrap_or("/")
        .parse()
        .unwrap_or_else(|_| Uri::from_static("/"));
    scrub(&mut parts.headers, upgrade);
    strip_cookie(&mut parts.headers);
    let local = format!("localhost:{port}");
    if let Ok(value) = HeaderValue::from_str(&local) {
        parts.headers.insert(header::HOST, value);
    }
    // 開發伺服器（Vite 的 WebSocket）會檢查 Origin：改成它自己的。
    if parts.headers.contains_key(header::ORIGIN) {
        if let Ok(value) = HeaderValue::from_str(&format!("http://{local}")) {
            parts.headers.insert(header::ORIGIN, value);
        }
    }
    if let Ok(value) = HeaderValue::from_str(&forwarded_host) {
        parts.headers.insert("x-forwarded-host", value);
    }
    let outgoing = hyper::Request::from_parts(parts, body);
    let mut response = match sender.send_request(outgoing).await {
        Ok(response) => response,
        Err(_) => {
            return page(
                StatusCode::BAD_GATEWAY,
                "开发服务器没有回应",
                "请稍后再试。",
            );
        }
    };
    if response.status() == StatusCode::SWITCHING_PROTOCOLS {
        let upstream = hyper::upgrade::on(&mut response);
        if let Some(client) = client_upgrade {
            tokio::spawn(async move {
                if let (Ok(client), Ok(upstream)) = (client.await, upstream.await) {
                    let mut client = TokioIo::new(client);
                    let mut upstream = TokioIo::new(upstream);
                    let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                }
            });
        }
        let (parts, _) = response.into_parts();
        return Response::from_parts(parts, Body::empty());
    }
    let (mut parts, body) = response.into_parts();
    scrub(&mut parts.headers, false);
    let html = parts
        .headers
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|kind| kind.starts_with("text/html"));
    let plain = parts
        .headers
        .get(header::CONTENT_ENCODING)
        .is_none_or(|value| value.as_bytes().eq_ignore_ascii_case(b"identity"));
    if let (Some(parent), true, true, true) = (bridge, html, plain, parts.status.is_success()) {
        let Ok(bytes) = axum::body::to_bytes(Body::new(body), PAGE_LIMIT).await else {
            return page(
                StatusCode::BAD_GATEWAY,
                "页面太大，没法加上标注",
                "关掉标注再打开预览就能照常看。",
            );
        };
        let page = inject_bridge(&bytes, &parent);
        parts.headers.remove(header::ETAG);
        parts
            .headers
            .insert(header::CONTENT_LENGTH, HeaderValue::from(page.len()));
        return Response::from_parts(parts, Body::from(page));
    }
    Response::from_parts(parts, Body::new(body))
}

/// 一個正在聽的 TCP 連接埠。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Port {
    pub port: u16,
    pub pid: u32,
    /// 程序的名稱（node、python3…）。
    pub command: String,
}

/// 程序的名稱：命令與它跑的腳本（`node vite.js`、`python3 manage.py`），讀不到時用短名稱（comm）。
fn command_of(pid: u32) -> String {
    let base = |arg: &str| arg.rsplit('/').next().unwrap_or(arg).to_string();
    if let Some(args) = system::args(pid) {
        if let Some(first) = args.first() {
            let mut name = base(first);
            if let Some(script) = args.get(1).filter(|arg| !arg.starts_with('-')) {
                name = format!("{name} {}", base(script));
            }
            return name;
        }
    }
    system::name(pid).unwrap_or_default()
}

/// Tap-Code 自己的後端（測試用的、另一份 Tap-Code）：不算開發伺服器。它有自己的登入，這裡的登入
/// 與配對碼在那裡都用不了，列出來只會讓人打開另一個 Tap-Code 的登入頁。
fn tap_code_backend(command: &str) -> bool {
    let first = command.split(' ').next().unwrap_or("");
    first.eq_ignore_ascii_case("tap-code-server")
        || first.eq_ignore_ascii_case("tap-code-server.exe")
}

/// 這幾個程序各自在聽的連接埠（1024 以上；「这台机器」那一頁寫在程序旁邊）。
pub fn ports_of(pids: &[u32]) -> HashMap<u32, Vec<u16>> {
    let listening = Listening::now();
    pids.iter()
        .filter_map(|pid| {
            let ports: Vec<u16> = listening
                .ports(*pid)
                .into_iter()
                .filter(|port| *port >= 1024)
                .collect();
            (!ports.is_empty()).then_some((*pid, ports))
        })
        .collect()
}

/// 會話的程序樹裡正在聽的連接埠（1024 以上，去掉重複；Tap-Code 自己的後端不算）。
pub fn ports(root: u32) -> Vec<Port> {
    let jobs = if cfg!(windows) {
        system::job::kept_members()
    } else {
        Vec::new()
    };
    ports_with_jobs(root, None, &Listening::now(), &system::processes(), &jobs)
}

/// 跟 `root` 同一個終端工作階段的其他程序。CLI 由 PTY 開起來、是工作階段的領頭：它在背景開、父程序
/// 已經結束的開發伺服器（`nohup npm run dev &`）不在程序樹裡，但還在同一個工作階段。root 不是領頭時
/// 不算（不然會把它上面整個服務的程序都算進來）。
fn session_members(root: u32, procs: &[system::Proc]) -> Vec<u32> {
    if !procs
        .iter()
        .any(|proc| proc.pid == root && proc.sid == root)
    {
        return Vec::new();
    }
    procs
        .iter()
        .filter(|proc| proc.pid != root && proc.sid == root)
        .map(|proc| proc.pid)
        .collect()
}

#[cfg(test)]
fn ports_with(root: u32, listening: &Listening, procs: &[system::Proc]) -> Vec<Port> {
    ports_with_jobs(root, None, listening, procs, &[])
}

/// 同上，用已經讀好的在聽的 socket 與程序清單（一次看好幾個會話時只讀一次）。
/// Windows 上 `system::processes()` 為空，改由會話 Job Object 的成員 PID（`system::job::kept_members()`）取得。
fn ports_with_jobs(
    root: u32,
    session_id: Option<&str>,
    listening: &Listening,
    procs: &[system::Proc],
    jobs: &[(String, Vec<u32>)],
) -> Vec<Port> {
    let self_pid = std::process::id();
    let mut found: Vec<Port> = Vec::new();
    let mut pids = system::tree_of(root, procs);
    for pid in session_members(root, procs) {
        if !pids.contains(&pid) {
            pids.push(pid);
        }
    }
    for (job_session, members) in jobs {
        if session_id.is_some_and(|id| id == job_session) || members.contains(&root) {
            for &pid in members {
                if !pids.contains(&pid) {
                    pids.push(pid);
                }
            }
        }
    }
    for pid in pids {
        // CLI 自己在聽的不算（Claude Code 有自己的本機服務，例如 mod 引擎）：開發伺服器是它開的程序。
        // 以前會話列底部會一直寫著這個埠，看起來像開發伺服器沒關。執行內核本身也排除。
        if pid == root || pid == self_pid {
            continue;
        }
        let ports = listening.ports(pid);
        if ports.is_empty() {
            continue;
        }
        let command = command_of(pid);
        if tap_code_backend(&command) {
            continue;
        }
        for port in ports {
            if port >= 1024 && !found.iter().any(|item| item.port == port) {
                found.push(Port {
                    port,
                    pid,
                    command: command.clone(),
                });
            }
        }
    }
    found.sort_by_key(|item| item.port);
    found
}

/// 多久看一次有沒有新開、關掉的連接埠。
const WATCH_EVERY: Duration = Duration::from_secs(2);

/// 後端自己看各會話的開發伺服器，變了才隨會話快照推給頁面（頁面不再每 15 秒問一次）。
/// 平常只比對在聽的 socket（Linux 讀 /proc/net/tcp、tcp6；在聽的 socket 沒變、跑著的會話沒變就不掃
/// 程序樹）；變了才掃那些會話的程序樹，找出是誰在聽。看不出有沒有變的系統每次都掃。
pub fn spawn_watcher(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut shutdown = state.shutdown.subscribe();
        let mut tick = tokio::time::interval(WATCH_EVERY);
        let mut seen: Option<(Option<Vec<u64>>, Vec<String>)> = None;
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let state = Arc::clone(&state);
            let previous = seen.take();
            seen = tokio::task::spawn_blocking(move || watch_once(&state, previous))
                .await
                .ok()
                .flatten();
        }
    });
}

/// 看一次：傳回這次看到的（在聽的 socket、跑著的會話），下次比對。
fn watch_once(
    state: &AppState,
    previous: Option<(Option<Vec<u64>>, Vec<String>)>,
) -> Option<(Option<Vec<u64>>, Vec<String>)> {
    let runtimes = state.sessions.live_runtimes();
    let running: Vec<_> = runtimes
        .iter()
        .filter(|runtime| runtime.info.lock().unwrap().status == "running")
        .collect();
    let mut ids: Vec<String> = running
        .iter()
        .map(|runtime| runtime.info.lock().unwrap().id.clone())
        .collect();
    ids.sort();
    let listening = if running.is_empty() {
        Listening::empty()
    } else {
        Listening::now()
    };
    let now = (listening.fingerprint(), ids);
    if now.0.is_some() && previous.as_ref() == Some(&now) {
        return Some(now);
    }
    let procs = if running.is_empty() {
        Vec::new()
    } else {
        system::processes()
    };
    let jobs = if running.is_empty() || !cfg!(windows) {
        Vec::new()
    } else {
        system::job::kept_members()
    };
    let mut changed = false;
    for runtime in &runtimes {
        let session_id = {
            let info = runtime.info.lock().unwrap();
            (info.status == "running").then(|| info.id.clone())
        };
        let found = match (runtime.pid, session_id.as_deref()) {
            (Some(pid), Some(id)) => ports_with_jobs(pid, Some(id), &listening, &procs, &jobs),
            _ => Vec::new(),
        };
        let mut ports = runtime.ports.lock().unwrap();
        if *ports != found {
            *ports = found;
            drop(ports);
            runtime.touch();
            changed = true;
        }
    }
    if changed {
        state.sessions.changed.notify_waiters();
    }
    Some(now)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_hosts_map_to_ports_and_back() {
        assert_eq!(dev_port("tap-app-5173.cdn.example.xyz"), Some(5173));
        assert_eq!(dev_port("TAP-APP-3000.cdn.example.xyz:443"), Some(3000));
        assert_eq!(dev_port("p5173.localhost:3299"), Some(5173));
        assert_eq!(dev_port("tap-app.cdn.example.xyz"), None);
        assert_eq!(dev_port("tap-app-80.cdn.example.xyz"), None);
        assert_eq!(dev_port("172.18.0.1:3101"), None);
        assert_eq!(dev_port("localhost:3299"), None);
        assert_eq!(dev_port("tap-5199.dev.localhost:3299"), Some(5199));
        assert_eq!(
            dev_host("tap.dev.localhost:3299", 5199).as_deref(),
            Some("tap-5199.dev.localhost:3299")
        );
        assert_eq!(
            dev_host("tap-app.cdn.example.xyz", 5173).as_deref(),
            Some("tap-app-5173.cdn.example.xyz")
        );
        assert_eq!(
            dev_host("127.0.0.1:3299", 5173).as_deref(),
            Some("p5173.localhost:3299")
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn detached_children_count_for_the_session() {
        // 領頭（setsid）在背景開一個程序、開它的子殼就結束：那個程序不在程序樹裡，但在同一個工作階段。
        let mut leader = std::process::Command::new("setsid")
            .args(["sh", "-c", "(sleep 30 &); exec sleep 30"])
            .spawn()
            .unwrap();
        let root = leader.id();
        let mut members = Vec::new();
        let mut detached = Vec::new();
        for _ in 0..100 {
            let procs = system::processes();
            members = session_members(root, &procs);
            let tree = system::tree_of(root, &procs);
            detached = members
                .iter()
                .copied()
                .filter(|pid| !tree.contains(pid))
                .collect();
            if !detached.is_empty() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let leads = system::process(root).map(|proc| proc.sid);
        for pid in &members {
            let _ = std::process::Command::new("kill")
                .arg(pid.to_string())
                .status();
        }
        let _ = leader.kill();
        let _ = leader.wait();
        assert_eq!(leads, Some(root));
        assert!(!detached.is_empty(), "背景開的程序還在同一個工作階段");
        // 不是領頭的程序沒有自己的工作階段可算（不會把上面整個服務的程序算進來）。
        let me = std::process::id();
        if system::process(me).map(|proc| proc.sid) != Some(me) {
            assert!(session_members(me, &system::processes()).is_empty());
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn tap_code_backends_and_the_cli_itself_are_not_dev_servers() {
        use std::os::unix::process::CommandExt;
        let socket = || {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            (
                std::process::Stdio::from(std::os::fd::OwnedFd::from(listener)),
                port,
            )
        };
        // 會話的根是 CLI（這裡是殼），在聽的是它開的子程序（argv[0] 是 `name`）：socket 交給殼當 stdin，
        // 子程序經 fd 3 接過去（背景的命令 stdin 會換成 /dev/null）。等子程序起來再看。
        let listen = |name: &str| {
            let (stdin, port) = socket();
            let root = std::process::Command::new("bash")
                .args([
                    "-c",
                    &format!("exec 3<&0; (exec -a {name} sleep 30 0<&3) & wait"),
                ])
                .stdin(stdin)
                .process_group(0)
                .spawn()
                .unwrap();
            for _ in 0..200 {
                if system::process_tree(root.id()).len() > 1 {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            std::thread::sleep(Duration::from_millis(50));
            (root, port)
        };
        let (mut dev, port) = listen("node");
        let (mut backend, _) = listen("/opt/tap-code/releases/1/tap-code-server");
        // CLI 自己在聽（Claude Code 的本機服務）。
        let (stdin, _) = socket();
        let mut cli = std::process::Command::new("sleep")
            .arg("30")
            .stdin(stdin)
            .spawn()
            .unwrap();
        let listening = Listening::now();
        let procs = system::processes();
        let found = ports_with(dev.id(), &listening, &procs);
        let hidden = ports_with(backend.id(), &listening, &procs);
        let own = ports_with(cli.id(), &listening, &procs);
        for root in [&dev, &backend] {
            // SAFETY：送訊號給這個測試自己開的程序群組。
            unsafe { libc::kill(-(root.id() as i32), libc::SIGKILL) };
        }
        for child in [&mut dev, &mut backend, &mut cli] {
            let _ = child.kill();
            let _ = child.wait();
        }
        assert_eq!(
            found.iter().map(|item| item.port).collect::<Vec<_>>(),
            [port]
        );
        assert!(
            hidden.is_empty(),
            "Tap-Code 自己的后端不算开发服务器：{hidden:?}"
        );
        assert!(own.is_empty(), "CLI 自己在听的不算开发服务器：{own:?}");
        assert!(tap_code_backend("tap-code-server"));
        assert!(!tap_code_backend("tap-code-server-preview"));
        assert!(!tap_code_backend("node vite.js"));
    }

    #[test]
    fn previews_only_work_inside_the_tap_code_page() {
        let own = "https://tap-app-5173.cdn.example.xyz";
        let headers = |pairs: &[(&'static str, &'static str)]| {
            let mut map = HeaderMap::new();
            for (name, value) in pairs {
                map.insert(*name, HeaderValue::from_static(value));
            }
            map
        };
        let framed_from_tap = headers(&[
            ("sec-fetch-site", "same-site"),
            ("sec-fetch-mode", "navigate"),
            ("sec-fetch-dest", "iframe"),
        ]);
        // Tap-Code 帶著票在框裡打開：可以；不帶票（Tap-Code 或別的同站頁面直接把框換過去）：不行。
        assert!(embedded(&framed_from_tap, own, true));
        assert!(!embedded(&framed_from_tap, own, false));
        // 預覽自己的頁面換頁（連結、重新整理）：可以。
        let own_navigation = headers(&[
            ("sec-fetch-site", "same-origin"),
            ("sec-fetch-mode", "navigate"),
            ("sec-fetch-dest", "iframe"),
        ]);
        assert!(embedded(&own_navigation, own, false));
        // 直接在分頁打開（就算帶著票）：不行。
        let tab = headers(&[
            ("sec-fetch-site", "none"),
            ("sec-fetch-mode", "navigate"),
            ("sec-fetch-dest", "document"),
        ]);
        assert!(!embedded(&tab, own, true));
        assert!(!embedded(&tab, own, false));
        // 預覽自己的頁面載入的東西：可以；別的頁面（包括另一個預覽）來拿：不行。
        let own_script = headers(&[
            ("sec-fetch-site", "same-origin"),
            ("sec-fetch-mode", "no-cors"),
            ("sec-fetch-dest", "script"),
        ]);
        assert!(embedded(&own_script, own, false));
        let other_fetch = headers(&[
            ("sec-fetch-site", "same-site"),
            ("sec-fetch-mode", "cors"),
            ("sec-fetch-dest", "empty"),
        ]);
        assert!(!embedded(&other_fetch, own, false));
        // WebSocket（熱更新）看 Origin。
        let socket = |origin: &'static str| {
            headers(&[
                ("upgrade", "websocket"),
                ("origin", origin),
                ("sec-fetch-site", "same-origin"),
            ])
        };
        assert!(embedded(
            &socket("https://tap-app-5173.cdn.example.xyz"),
            own,
            false
        ));
        assert!(!embedded(
            &socket("https://tap-app-3080.cdn.example.xyz"),
            own,
            false
        ));
        // 不送 Fetch Metadata 的舊瀏覽器：看 Referer、Origin。
        assert!(embedded(
            &headers(&[("referer", "https://tap-app-5173.cdn.example.xyz/app")]),
            own,
            false
        ));
        assert!(!embedded(
            &headers(&[("referer", "https://tap-app.cdn.example.xyz/")]),
            own,
            false
        ));
        assert!(!embedded(&HeaderMap::new(), own, false));
    }

    #[tokio::test]
    async fn the_enter_page_cannot_be_broken_out_of() {
        let response = enter_page("/a</script><script>alert(1)</script>", "c=1".into());
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), 4096)
            .await
            .unwrap();
        let text = String::from_utf8(body.to_vec()).unwrap();
        assert!(!text.contains("</script><script>"));
        assert!(text.contains(r#"location.replace("/a\u003c/script>"#));
    }

    #[test]
    fn tickets_are_single_use_and_bound_to_a_port() {
        let proxy = DevProxy::default();
        let mut headers = HeaderMap::new();
        headers.insert(
            header::HOST,
            HeaderValue::from_static("tap-app.cdn.example.xyz"),
        );
        headers.insert("x-forwarded-proto", HeaderValue::from_static("https"));
        let url = proxy.open(&headers, 5173, "/app?x=1", false).unwrap();
        assert!(url.starts_with("https://tap-app-5173.cdn.example.xyz/__tap/enter?ticket="));
        assert!(url.ends_with("&next=/app%3Fx%3D1"));
        let ticket = url
            .split("ticket=")
            .nth(1)
            .unwrap()
            .split('&')
            .next()
            .unwrap();
        assert!(proxy.enter(3000, ticket).is_none(), "別的連接埠用不了");
        let url = proxy.open(&headers, 5173, "/", false).unwrap();
        let ticket = url
            .split("ticket=")
            .nth(1)
            .unwrap()
            .split('&')
            .next()
            .unwrap();
        let cookie = proxy.enter(5173, ticket).unwrap();
        assert!(proxy.enter(5173, ticket).is_none(), "一張票只能用一次");
        let mut request = HeaderMap::new();
        request.insert(
            header::COOKIE,
            HeaderValue::from_str(&format!("theme=dark; {COOKIE}={cookie}")).unwrap(),
        );
        assert!(proxy.allowed(5173, &request).unwrap().bridge.is_none());
        assert!(proxy.allowed(3000, &request).is_none());
        strip_cookie(&mut request);
        assert_eq!(request.get(header::COOKIE).unwrap(), "theme=dark");
        assert_eq!(url_decode("%2Fapp%3Fx%3D1"), "/app?x=1");
    }

    #[test]
    fn the_bridge_is_opt_in_and_only_talks_to_the_opening_page() {
        let proxy = DevProxy::default();
        let mut headers = HeaderMap::new();
        headers.insert(header::HOST, HeaderValue::from_static("127.0.0.1:3299"));
        // 開標注要知道是哪個頁面打開的；來源怪怪的不開
        assert!(proxy.open(&headers, 5173, "/", true).is_none());
        headers.insert(
            header::ORIGIN,
            HeaderValue::from_static("http://127.0.0.1:3299\"><x"),
        );
        assert!(proxy.open(&headers, 5173, "/", true).is_none());
        headers.insert(
            header::ORIGIN,
            HeaderValue::from_static("http://127.0.0.1:3299"),
        );
        let url = proxy.open(&headers, 5173, "/", true).unwrap();
        let ticket = url
            .split("ticket=")
            .nth(1)
            .unwrap()
            .split('&')
            .next()
            .unwrap();
        let cookie = proxy.enter(5173, ticket).unwrap();
        let mut request = HeaderMap::new();
        request.insert(
            header::COOKIE,
            HeaderValue::from_str(&format!("{COOKIE}={cookie}")).unwrap(),
        );
        assert_eq!(
            proxy.allowed(5173, &request).unwrap().bridge.as_deref(),
            Some("http://127.0.0.1:3299")
        );
        // 只加在頁面上：<head> 後面，沒有 <head> 時在最前面。先一支不 defer 的記錄腳本（頁面在 <head> 裡同步
        // 執行的腳本丟的錯也記得到），再是 defer 的標注腳本
        let parent = "http://127.0.0.1:3299";
        let tag = format!(
            "<script src=\"/__tap/early.js\"></script><script src=\"/__tap/bridge.js\" data-tap-parent=\"{parent}\" defer></script>"
        );
        assert_eq!(
            String::from_utf8(inject_bridge(
                b"<!doctype html><HTML><HEAD lang=x><title>a</title>",
                parent
            ))
            .unwrap(),
            format!("<!doctype html><HTML><HEAD lang=x>{tag}<title>a</title>")
        );
        assert_eq!(
            String::from_utf8(inject_bridge(b"<p>hi</p>", parent)).unwrap(),
            format!("{tag}<p>hi</p>")
        );
        // 沒有 <head>：放在 doctype 後面，不讓頁面變成相容模式
        assert_eq!(
            String::from_utf8(inject_bridge(
                b"<!DOCTYPE html><meta charset=utf-8><title>a</title>",
                parent
            ))
            .unwrap(),
            format!("<!DOCTYPE html>{tag}<meta charset=utf-8><title>a</title>")
        );
        let mut page = HeaderMap::new();
        page.insert("sec-fetch-dest", HeaderValue::from_static("iframe"));
        assert!(wants_page(&page));
        page.insert("sec-fetch-dest", HeaderValue::from_static("script"));
        assert!(!wants_page(&page));
        let mut old = HeaderMap::new();
        old.insert(
            header::ACCEPT,
            HeaderValue::from_static("text/html,application/xhtml+xml"),
        );
        assert!(wants_page(&old));
        // 標注用的兩支腳本對到 bridge/ 建置的檔，其他的照常交給開發伺服器；沒開標注的預覽拿不到腳本
        assert_eq!(bridge_file("bridge.js"), Some("tap-bridge.js"));
        assert_eq!(bridge_file("early.js"), Some("tap-bridge-early.js"));
        assert_eq!(bridge_file("enter"), None);
        assert_eq!(bridge_file("bridge.js.map"), None);
        for file in ["tap-bridge.js", "tap-bridge-early.js"] {
            assert_eq!(bridge_script(file, false).status(), StatusCode::NOT_FOUND);
        }
        // 記下每個連接埠最後打開的頁面（開標注重新載入時回到那一頁）；自己的 /__tap/ 不算
        assert_eq!(proxy.last_page(5173), None);
        proxy.visited(5173, &Uri::from_static("/settings/profile?tab=2"));
        proxy.visited(5173, &Uri::from_static("/__tap/bridge.js"));
        proxy.visited(3000, &Uri::from_static("/other"));
        assert_eq!(
            proxy.last_page(5173).as_deref(),
            Some("/settings/profile?tab=2")
        );
    }

    #[test]
    fn a_relayed_request_opens_the_bridge_for_the_page_behind_the_relay() {
        // 經「服务器」轉過來的請求不帶 Origin：打開它的頁面的來源由那台後端寫在 RELAYED_ORIGIN。
        let proxy = DevProxy::default();
        let mut headers = HeaderMap::new();
        headers.insert(header::HOST, HeaderValue::from_static("hk.tap.example"));
        assert!(proxy.open(&headers, 5173, "/", true).is_none());
        headers.insert(
            RELAYED_ORIGIN,
            HeaderValue::from_static("https://us.tap.example"),
        );
        assert_eq!(
            opener_of(&headers).as_deref(),
            Some("https://us.tap.example")
        );
        let url = proxy.open(&headers, 5173, "/", true).unwrap();
        assert!(url.starts_with("https://hk-5173.tap.example/__tap/enter?ticket="));
        let ticket = url
            .split("ticket=")
            .nth(1)
            .unwrap()
            .split('&')
            .next()
            .unwrap();
        let cookie = proxy.enter(5173, ticket).unwrap();
        let mut request = HeaderMap::new();
        request.insert(
            header::COOKIE,
            HeaderValue::from_str(&format!("{COOKIE}={cookie}")).unwrap(),
        );
        assert_eq!(
            proxy.allowed(5173, &request).unwrap().bridge.as_deref(),
            Some("https://us.tap.example")
        );
        // 來源不乾淨的不收。
        headers.insert(
            RELAYED_ORIGIN,
            HeaderValue::from_static("https://us.tap.example\"><x"),
        );
        assert!(opener_of(&headers).is_none());
        assert!(proxy.open(&headers, 5173, "/", true).is_none());
        // 帶了 Origin 的請求（瀏覽器、App 直接連這台）照它自己的 Origin，不看那個標頭；Origin 不乾淨時也不改用它。
        headers.insert(
            RELAYED_ORIGIN,
            HeaderValue::from_static("https://other.example"),
        );
        headers.insert(
            header::ORIGIN,
            HeaderValue::from_static("https://hk.tap.example"),
        );
        assert_eq!(
            opener_of(&headers).as_deref(),
            Some("https://hk.tap.example")
        );
        headers.insert(header::ORIGIN, HeaderValue::from_static("null"));
        assert!(opener_of(&headers).is_none());
        assert!(proxy.open(&headers, 5173, "/", true).is_none());
    }

    #[test]
    fn backend_filter_matches_windows_and_unix_binary_names() {
        assert!(tap_code_backend("tap-code-server serve"));
        assert!(tap_code_backend(
            "tap-code-server.exe --data-dir C:\\d serve"
        ));
        assert!(tap_code_backend("TAP-CODE-SERVER.EXE"));
        assert!(!tap_code_backend("node server.js"));
    }

    #[cfg(windows)]
    #[test]
    fn windows_job_member_listening_port_is_detected_by_devproxy() {
        use std::os::windows::io::AsRawHandle;
        use std::process::{Command, Stdio};
        use std::sync::Arc;

        let session_id = format!("devproxy-win-{}", uuid::Uuid::new_v4().simple());
        let job = Arc::new(system::job::Job::create(&session_id).expect("create job"));
        system::job::keep(&session_id, Arc::clone(&job));

        // 啟動一個作為 root CLI 的占位子程序，以及一個綁定本機臨時埠的子程序，兩者都放入會話 Job。
        let mut root_child = Command::new("powershell.exe")
            .args(["-NoProfile", "-Command", "Start-Sleep -Seconds 30"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn root child");
        job.assign_raw(root_child.as_raw_handle())
            .expect("assign root");

        let mut listener_child = Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-Command",
                "$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); Write-Output $l.LocalEndpoint.Port; [Console]::Out.Flush(); Start-Sleep -Seconds 30",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn listener child");
        job.assign_raw(listener_child.as_raw_handle())
            .expect("assign listener");

        let bound_port: u16 = {
            use std::io::{BufRead, BufReader};
            let stdout = listener_child.stdout.take().unwrap();
            let mut line = String::new();
            BufReader::new(stdout).read_line(&mut line).unwrap();
            line.trim().parse().expect("parse bound port")
        };

        let found = ports(root_child.id());
        let _ = root_child.kill();
        let _ = listener_child.kill();
        let _ = root_child.wait();
        let _ = listener_child.wait();
        system::job::forget(&session_id);

        assert!(
            found
                .iter()
                .any(|p| p.port == bound_port && p.pid == listener_child.id()),
            "expected port {bound_port} from child {} in {found:?}",
            listener_child.id()
        );
    }
}
