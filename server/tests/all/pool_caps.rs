//! 按分支同步的新舊版本能力判斷整合測試（直連與反向通道 × 四種版本組合 × `/check`、讀取、推送）。
//!
//! 舊版訊息一律以省略新欄位的原始 JSON 字串建構，不使用現有型別序列化後再改布林值。

use crate::{
    common::TestBackend,
    servers::{pair_at, settled},
};
use axum::{
    body::Body,
    extract::{
        ws::{Message as AxumWsMessage, WebSocket, WebSocketUpgrade},
        OriginalUri, State,
    },
    http::{HeaderMap, Request as HttpRequest, StatusCode},
    response::{IntoResponse, Response},
    Router,
};
use futures_util::{SinkExt, StreamExt};
use reqwest::Method;
use rusqlite::params;
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::{
        atomic::{AtomicU8, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tap_code_server::{
    pool::{
        frame::{self, Frame, Kind},
        shadow::{git_binary_and_path, SharePaths},
    },
    storage::Store,
};
use tokio::time::{timeout, Instant};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{client::IntoClientRequest, Error as WsError, Message as TungMessage},
};

const WAIT: Duration = Duration::from_secs(30);

const MODE_PASSTHROUGH: u8 = 0;
const MODE_OLD_A: u8 = 1;
const MODE_OLD_B: u8 = 2;

#[derive(Default)]
struct WireLog {
    check_queries: Vec<String>,
    check_responses: Vec<Value>,
    available_responses: Vec<Value>,
    git_opens: Vec<Value>,
    git_readies: Vec<Value>,
    rev_hellos: Vec<Value>,
    rev_welcomes: Vec<Value>,
    rev_catalogs: Vec<Value>,
    rev_probe_calls: Vec<Value>,
    rev_probe_replies: Vec<Value>,
    rev_opens: Vec<Value>,
    rev_readies: Vec<Value>,
}

#[derive(Clone)]
struct WireProxy {
    target_addr: String,
    mode: Arc<AtomicU8>,
    log: Arc<Mutex<WireLog>>,
    http: reqwest::Client,
}

impl WireProxy {
    fn start(target_addr: String, initial_mode: u8) -> (String, Self) {
        let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        std_listener.set_nonblocking(true).unwrap();
        let listen_addr = std_listener.local_addr().unwrap();
        let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
        let proxy = Self {
            target_addr,
            mode: Arc::new(AtomicU8::new(initial_mode)),
            log: Arc::new(Mutex::new(WireLog::default())),
            http: reqwest::Client::builder().timeout(WAIT).build().unwrap(),
        };
        let app = Router::new()
            .route("/api/v1/pool/git", axum::routing::get(ws_proxy_handler))
            .route(
                "/api/v1/pool/reverse-channel",
                axum::routing::get(ws_proxy_handler),
            )
            .fallback(http_proxy_handler)
            .with_state(proxy.clone());
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (format!("http://{listen_addr}/"), proxy)
    }

    fn set_mode(&self, mode: u8) {
        self.mode.store(mode, Ordering::SeqCst);
    }

    fn clear_log(&self) {
        *self.log.lock().unwrap() = WireLog::default();
    }
}

/// 建立省略 `branch`、`versioned`、`syncState` 的舊版 `Available` 原始 JSON。
fn raw_legacy_available_item(item: &Value) -> String {
    let raw = format!(
        r#"{{"id":{},"name":{},"state":{},"epoch":{},"head":{}}}"#,
        serde_json::to_string(&item["id"]).unwrap(),
        serde_json::to_string(&item["name"]).unwrap(),
        serde_json::to_string(&item["state"]).unwrap(),
        serde_json::to_string(&item["epoch"]).unwrap(),
        serde_json::to_string(&item["head"]).unwrap(),
    );
    assert!(
        !raw.contains("\"branch\"")
            && !raw.contains("\"versioned\"")
            && !raw.contains("\"syncState\""),
        "舊版 Available 原始訊息不得含新欄位：{raw}"
    );
    raw
}

fn raw_legacy_available_array(arr: &[Value]) -> String {
    let items: Vec<String> = arr.iter().map(raw_legacy_available_item).collect();
    format!("[{}]", items.join(","))
}

/// 建立省略 `branches` 的舊版 `Open` 原始框（首字節 `Kind::Open == 1`）。
fn raw_legacy_open_frame(payload: &[u8]) -> Vec<u8> {
    let v: Value = serde_json::from_slice(payload).unwrap();
    let mut parts = vec![
        format!(r#""v":{}"#, v["v"]),
        format!(
            r#""service":{}"#,
            serde_json::to_string(&v["service"]).unwrap()
        ),
        format!(
            r#""folder":{}"#,
            serde_json::to_string(&v["folder"]).unwrap()
        ),
        format!(r#""window":{}"#, v["window"]),
    ];
    for opt_key in ["gitProtocol", "session", "server", "via"] {
        if let Some(val) = v.get(opt_key).filter(|val| !val.is_null()) {
            parts.push(format!(
                r#""{opt_key}":{}"#,
                serde_json::to_string(val).unwrap()
            ));
        }
    }
    let raw = format!("{{{}}}", parts.join(","));
    assert!(
        !raw.contains("\"branches\""),
        "舊版 Open 原始訊息不得含 branches：{raw}"
    );
    let mut out = Vec::with_capacity(1 + raw.len());
    out.push(Kind::Open as u8);
    out.extend_from_slice(raw.as_bytes());
    out
}

/// 建立省略 `branch`、`versioned`、`syncState` 的舊版 `Ready` 原始框（首字節 `Kind::Ready == 2`）。
fn raw_legacy_ready_frame(payload: &[u8]) -> Vec<u8> {
    let v: Value = serde_json::from_slice(payload).unwrap();
    let raw = format!(
        r#"{{"v":{},"stream":{},"head":{},"window":{},"limits":{}}}"#,
        v["v"],
        serde_json::to_string(&v["stream"]).unwrap(),
        serde_json::to_string(&v["head"]).unwrap(),
        v["window"],
        serde_json::to_string(&v["limits"]).unwrap(),
    );
    assert!(
        !raw.contains("\"branch\"")
            && !raw.contains("\"versioned\"")
            && !raw.contains("\"syncState\""),
        "舊版 Ready 原始訊息不得含分支欄位：{raw}"
    );
    let mut out = Vec::with_capacity(1 + raw.len());
    out.push(Kind::Ready as u8);
    out.extend_from_slice(raw.as_bytes());
    out
}

/// 改寫直連 `/api/v1/pool/git` 單一訊息框（記錄並按模式轉成舊版原始訊息）。
fn transform_git_ws_frame(bytes: &[u8], from_b_to_a: bool, proxy: &WireProxy) -> Vec<u8> {
    if bytes.is_empty() {
        return bytes.to_vec();
    }
    let mode = proxy.mode.load(Ordering::SeqCst);
    if from_b_to_a && bytes[0] == Kind::Open as u8 {
        if let Ok(val) = serde_json::from_slice::<Value>(&bytes[1..]) {
            proxy.log.lock().unwrap().git_opens.push(val);
        }
        if mode == MODE_OLD_B {
            return raw_legacy_open_frame(&bytes[1..]);
        }
    } else if !from_b_to_a && bytes[0] == Kind::Ready as u8 {
        if let Ok(val) = serde_json::from_slice::<Value>(&bytes[1..]) {
            proxy.log.lock().unwrap().git_readies.push(val);
        }
        if mode == MODE_OLD_A {
            return raw_legacy_ready_frame(&bytes[1..]);
        }
    }
    bytes.to_vec()
}

/// 改寫反向通道 `/api/v1/pool/reverse-channel` 單一多路復用封包。
/// 注意：反向通道中 WebSocket 由 A 連向 B，因此「下游（client）是 A、上游（server）是 B」！
fn transform_reverse_ws_packet(bytes: &[u8], from_a_to_b: bool, proxy: &WireProxy) -> Vec<u8> {
    if bytes.len() < 5 {
        return bytes.to_vec();
    }
    let mode = proxy.mode.load(Ordering::SeqCst);
    let stream_id = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    if stream_id == 0 {
        let Ok(val) = serde_json::from_slice::<Value>(&bytes[4..]) else {
            return bytes.to_vec();
        };
        let pkt_type = val["type"].as_str().unwrap_or_default();
        if from_a_to_b {
            match pkt_type {
                "hello" => {
                    proxy.log.lock().unwrap().rev_hellos.push(val.clone());
                    if mode == MODE_OLD_A {
                        let shares = val["shares"].as_array().cloned().unwrap_or_default();
                        let raw = format!(
                            r#"{{"type":"hello","v":{},"owner_backend_id":{},"owner_name":{},"owner_version":{},"public_key":{},"timestamp":{},"signature":{},"shares":{}}}"#,
                            val["v"],
                            serde_json::to_string(&val["owner_backend_id"]).unwrap(),
                            serde_json::to_string(&val["owner_name"]).unwrap(),
                            serde_json::to_string(&val["owner_version"]).unwrap(),
                            serde_json::to_string(&val["public_key"]).unwrap(),
                            val["timestamp"],
                            serde_json::to_string(&val["signature"]).unwrap(),
                            raw_legacy_available_array(&shares),
                        );
                        assert!(
                            !raw.contains("\"branches\"")
                                && !raw.contains("\"branch\"")
                                && !raw.contains("\"versioned\"")
                                && !raw.contains("\"syncState\""),
                            "舊版 Hello 原始訊息不得含新欄位：{raw}"
                        );
                        let mut out = vec![0, 0, 0, 0];
                        out.extend_from_slice(raw.as_bytes());
                        return out;
                    }
                }
                "catalog" => {
                    proxy.log.lock().unwrap().rev_catalogs.push(val.clone());
                    if mode == MODE_OLD_A {
                        let shares = val["shares"].as_array().cloned().unwrap_or_default();
                        let raw = format!(
                            r#"{{"type":"catalog","shares":{}}}"#,
                            raw_legacy_available_array(&shares),
                        );
                        let mut out = vec![0, 0, 0, 0];
                        out.extend_from_slice(raw.as_bytes());
                        return out;
                    }
                }
                "rpc_response" => {
                    if val["result"]["Ok"]["kind"] == "probe" || val["result"]["Err"].is_object() {
                        proxy
                            .log
                            .lock()
                            .unwrap()
                            .rev_probe_replies
                            .push(val.clone());
                    }
                    if mode == MODE_OLD_A {
                        if val["result"]["Ok"]["kind"] == "probe" {
                            let ok = &val["result"]["Ok"];
                            let raw = format!(
                                r#"{{"type":"rpc_response","id":{},"result":{{"Ok":{{"kind":"probe","head":{},"changed":{}}}}}}}"#,
                                val["id"],
                                serde_json::to_string(&ok["head"]).unwrap(),
                                serde_json::to_string(&ok["changed"]).unwrap(),
                            );
                            assert!(
                                !raw.contains("\"branches\"")
                                    && !raw.contains("\"branch\"")
                                    && !raw.contains("\"versioned\"")
                                    && !raw.contains("\"syncState\""),
                                "舊版反向 Probe 回應不得含新欄位：{raw}"
                            );
                            let mut out = vec![0, 0, 0, 0];
                            out.extend_from_slice(raw.as_bytes());
                            return out;
                        } else if val["result"]["Ok"]["kind"] == "available" {
                            let shares = val["result"]["Ok"]["shares"]
                                .as_array()
                                .cloned()
                                .unwrap_or_default();
                            let raw = format!(
                                r#"{{"type":"rpc_response","id":{},"result":{{"Ok":{{"kind":"available","shares":{}}}}}}}"#,
                                val["id"],
                                raw_legacy_available_array(&shares),
                            );
                            let mut out = vec![0, 0, 0, 0];
                            out.extend_from_slice(raw.as_bytes());
                            return out;
                        }
                    }
                }
                _ => {}
            }
        } else {
            match pkt_type {
                "welcome" => {
                    proxy.log.lock().unwrap().rev_welcomes.push(val.clone());
                    if mode == MODE_OLD_B {
                        let raw = format!(r#"{{"type":"welcome","v":{}}}"#, val["v"]);
                        assert!(!raw.contains("branches"));
                        let mut out = vec![0, 0, 0, 0];
                        out.extend_from_slice(raw.as_bytes());
                        return out;
                    }
                }
                "rpc_request" => {
                    if val["call"]["method"] == "probe" {
                        proxy.log.lock().unwrap().rev_probe_calls.push(val.clone());
                        if mode == MODE_OLD_B {
                            let raw = format!(
                                r#"{{"type":"rpc_request","id":{},"call":{{"method":"probe","folder":{}}}}}"#,
                                val["id"],
                                serde_json::to_string(&val["call"]["folder"]).unwrap(),
                            );
                            assert!(!raw.contains("branches"));
                            let mut out = vec![0, 0, 0, 0];
                            out.extend_from_slice(raw.as_bytes());
                            return out;
                        }
                    }
                }
                _ => {}
            }
        }
        return bytes.to_vec();
    }

    // stream_id > 0 且 OP_FRAME == 1
    if bytes[4] == 1 && bytes.len() >= 6 {
        let inner = &bytes[5..];
        if !from_a_to_b && inner[0] == Kind::Open as u8 {
            if let Ok(val) = serde_json::from_slice::<Value>(&inner[1..]) {
                proxy.log.lock().unwrap().rev_opens.push(val);
            }
            if mode == MODE_OLD_B {
                let rewritten = raw_legacy_open_frame(&inner[1..]);
                let mut out = Vec::with_capacity(5 + rewritten.len());
                out.extend_from_slice(&bytes[..5]);
                out.extend_from_slice(&rewritten);
                return out;
            }
        } else if from_a_to_b && inner[0] == Kind::Ready as u8 {
            if let Ok(val) = serde_json::from_slice::<Value>(&inner[1..]) {
                proxy.log.lock().unwrap().rev_readies.push(val);
            }
            if mode == MODE_OLD_A {
                let rewritten = raw_legacy_ready_frame(&inner[1..]);
                let mut out = Vec::with_capacity(5 + rewritten.len());
                out.extend_from_slice(&bytes[..5]);
                out.extend_from_slice(&rewritten);
                return out;
            }
        }
    }
    bytes.to_vec()
}

async fn ws_proxy_handler(
    State(proxy): State<WireProxy>,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
    ws_upgrade: WebSocketUpgrade,
) -> Response {
    let path = uri.path().to_string();
    let is_reverse = path.ends_with("/pool/reverse-channel");
    let uri_pq = uri.path_and_query().map(|pq| pq.as_str()).unwrap_or(&path);
    let mut upstream_req = format!("ws://{}{uri_pq}", proxy.target_addr)
        .into_client_request()
        .unwrap();
    for name in ["authorization", "user-agent", "x-tap-code-relay"] {
        if let Some(val) = headers.get(name) {
            upstream_req.headers_mut().insert(name, val.clone());
        }
    }
    match connect_async(upstream_req).await {
        Ok((upstream_ws, _)) => ws_upgrade
            .max_message_size(frame::MAX_MESSAGE + 64)
            .max_frame_size(frame::MAX_MESSAGE + 64)
            .on_upgrade(move |downstream_ws| pump_ws(downstream_ws, upstream_ws, is_reverse, proxy))
            .into_response(),
        Err(WsError::Http(resp)) => {
            let status =
                StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
            let body = resp.into_body().unwrap_or_default();
            (status, body).into_response()
        }
        Err(_) => StatusCode::BAD_GATEWAY.into_response(),
    }
}

async fn http_proxy_handler(
    State(proxy): State<WireProxy>,
    headers: HeaderMap,
    req: HttpRequest<Body>,
) -> Response {
    let path = req.uri().path().to_string();
    let raw_query = req.uri().query().unwrap_or_default().to_string();
    let method = req.method().clone();
    let mode = proxy.mode.load(Ordering::SeqCst);
    let is_check = path.starts_with("/api/v1/pool/shares/") && path.ends_with("/check");
    let is_available = path == "/api/v1/pool/available";

    if is_check {
        proxy
            .log
            .lock()
            .unwrap()
            .check_queries
            .push(raw_query.clone());
    }

    let forwarded_pq = if is_check && mode == MODE_OLD_B {
        // 舊版 B 不帶任何 branches 查詢參數。
        path.clone()
    } else if raw_query.is_empty() {
        path.clone()
    } else {
        format!("{path}?{raw_query}")
    };

    let body_bytes = axum::body::to_bytes(req.into_body(), 4 * 1024 * 1024)
        .await
        .unwrap_or_default();
    let req_method = reqwest::Method::from_bytes(method.as_str().as_bytes()).unwrap();
    let mut builder = proxy.http.request(
        req_method,
        format!("http://{}{forwarded_pq}", proxy.target_addr),
    );
    for (name, val) in &headers {
        let key = name.as_str();
        if matches!(key, "host" | "content-length" | "connection") {
            continue;
        }
        if let Ok(v) = val.to_str() {
            builder = builder.header(key, v);
        }
    }
    if !body_bytes.is_empty() {
        builder = builder.body(body_bytes.to_vec());
    }
    let Ok(resp) = builder.send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let resp_headers = resp.headers().clone();
    let mut resp_bytes = resp.bytes().await.unwrap_or_default().to_vec();

    if status.is_success() {
        if is_check {
            if let Ok(val) = serde_json::from_slice::<Value>(&resp_bytes) {
                proxy.log.lock().unwrap().check_responses.push(val.clone());
                if mode == MODE_OLD_A {
                    let raw = format!(
                        r#"{{"head":{},"changed":{}}}"#,
                        serde_json::to_string(&val["head"]).unwrap(),
                        serde_json::to_string(&val["changed"]).unwrap(),
                    );
                    assert!(
                        !raw.contains("branch")
                            && !raw.contains("versioned")
                            && !raw.contains("syncState"),
                        "舊版 /check 回應不得含新欄位：{raw}"
                    );
                    resp_bytes = raw.into_bytes();
                }
            }
        } else if is_available {
            if let Ok(val) = serde_json::from_slice::<Value>(&resp_bytes) {
                proxy
                    .log
                    .lock()
                    .unwrap()
                    .available_responses
                    .push(val.clone());
                if mode == MODE_OLD_A {
                    let shares = val["shares"].as_array().cloned().unwrap_or_default();
                    let raw = format!(r#"{{"shares":{}}}"#, raw_legacy_available_array(&shares));
                    resp_bytes = raw.into_bytes();
                }
            }
        }
    }

    let mut out = Response::new(Body::from(resp_bytes));
    *out.status_mut() = status;
    if let Some(ct) = resp_headers.get("content-type") {
        out.headers_mut().insert("content-type", ct.clone());
    }
    out
}

async fn pump_ws(
    downstream: WebSocket,
    upstream: tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    is_reverse: bool,
    proxy: WireProxy,
) {
    let (mut down_tx, mut down_rx) = downstream.split();
    let (mut up_tx, mut up_rx) = upstream.split();
    let proxy_down = proxy.clone();
    let down_to_up = async move {
        while let Some(Ok(msg)) = down_rx.next().await {
            match msg {
                AxumWsMessage::Binary(bytes) => {
                    let out = if is_reverse {
                        // 反向通道中 downstream 是 A，送往 B。
                        transform_reverse_ws_packet(&bytes, true, &proxy_down)
                    } else {
                        // 直連中 downstream 是 B，送往 A。
                        transform_git_ws_frame(&bytes, true, &proxy_down)
                    };
                    if up_tx.send(TungMessage::Binary(out.into())).await.is_err() {
                        break;
                    }
                }
                AxumWsMessage::Ping(p) => {
                    if up_tx.send(TungMessage::Ping(p)).await.is_err() {
                        break;
                    }
                }
                AxumWsMessage::Pong(p) => {
                    if up_tx.send(TungMessage::Pong(p)).await.is_err() {
                        break;
                    }
                }
                AxumWsMessage::Close(_) => {
                    let _ = up_tx.send(TungMessage::Close(None)).await;
                    break;
                }
                AxumWsMessage::Text(_) => break,
            }
        }
        let _ = up_tx.close().await;
    };
    let up_to_down = async move {
        while let Some(Ok(msg)) = up_rx.next().await {
            match msg {
                TungMessage::Binary(bytes) => {
                    let out = if is_reverse {
                        // 反向通道中 upstream 是 B，回給 A。
                        transform_reverse_ws_packet(&bytes, false, &proxy)
                    } else {
                        // 直連中 upstream 是 A，回給 B。
                        transform_git_ws_frame(&bytes, false, &proxy)
                    };
                    if down_tx
                        .send(AxumWsMessage::Binary(out.into()))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                TungMessage::Ping(p) => {
                    if down_tx.send(AxumWsMessage::Ping(p)).await.is_err() {
                        break;
                    }
                }
                TungMessage::Pong(p) => {
                    if down_tx.send(AxumWsMessage::Pong(p)).await.is_err() {
                        break;
                    }
                }
                TungMessage::Close(_) => {
                    let _ = down_tx.send(AxumWsMessage::Close(None)).await;
                    break;
                }
                _ => break,
            }
        }
        let _ = down_tx.close().await;
    };
    // 兩個方向都送完才結束：一邊先關閉就丟下另一邊，忙碌時會漏掉最後的 EXIT。
    tokio::join!(down_to_up, up_to_down);
}

fn host_git(cwd: &Path, args: &[&str]) {
    let (git_bin, git_path) = git_binary_and_path();
    let out = Command::new(git_bin)
        .args(args)
        .current_dir(cwd)
        .env("PATH", git_path)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_AUTHOR_NAME", "Cap Test")
        .env("GIT_AUTHOR_EMAIL", "cap@test.invalid")
        .env("GIT_COMMITTER_NAME", "Cap Test")
        .env("GIT_COMMITTER_EMAIL", "cap@test.invalid")
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "host git {args:?} 失敗：{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

async fn b_git_raw(
    b: &TestBackend,
    home: &Path,
    cwd: &Path,
    args: &[&str],
) -> std::process::Output {
    let (git_bin, base_path) = git_binary_and_path();
    let helper_bin = b.data_dir().canonicalize().unwrap().join("bin");
    let joined_path =
        std::env::join_paths(std::iter::once(helper_bin).chain(std::env::split_paths(&base_path)))
            .unwrap();
    timeout(
        WAIT,
        tokio::process::Command::new(git_bin)
            .kill_on_drop(true)
            .args(args)
            .current_dir(cwd)
            .env_clear()
            .env("PATH", joined_path)
            .env("HOME", home)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_AUTHOR_NAME", "Peer B")
            .env("GIT_AUTHOR_EMAIL", "b@test.invalid")
            .env("GIT_COMMITTER_NAME", "Peer B")
            .env("GIT_COMMITTER_EMAIL", "b@test.invalid")
            .output(),
    )
    .await
    .unwrap()
    .unwrap()
}

fn snapshot_dir_bytes(root: &Path) -> Vec<(String, Vec<u8>)> {
    fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
        let mut entries: Vec<_> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        entries.sort();
        for p in entries {
            let meta = fs::symlink_metadata(&p).unwrap();
            if meta.is_dir() {
                walk(base, &p, out);
            } else {
                let rel = p.strip_prefix(base).unwrap().to_string_lossy().into_owned();
                out.push((rel, fs::read(&p).unwrap()));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, root, &mut out);
    out
}

#[derive(Debug, PartialEq, Eq)]
struct ShareStateSnapshot {
    refs: std::collections::BTreeMap<String, String>,
    db_row: (
        String,
        i64,
        Option<String>,
        Option<String>,
        i64,
        i64,
        Option<String>,
        Option<i64>,
    ),
    dot_git: Vec<(String, Vec<u8>)>,
}

fn shadow_references(shadow_git: &Path) -> std::collections::BTreeMap<String, String> {
    let (git_bin, git_path) = git_binary_and_path();
    let out = Command::new(git_bin)
        .args([
            "--git-dir",
            shadow_git.to_str().unwrap(),
            "for-each-ref",
            "--format=%(refname) %(objectname)",
            "refs",
        ])
        .env("PATH", git_path)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .output()
        .unwrap();
    assert!(out.status.success());
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let (name, oid) = line.split_once(' ')?;
            Some((name.to_string(), oid.to_string()))
        })
        .collect()
}

fn capture_share_state(a_data_dir: &Path, share_id: &str, repo_dir: &Path) -> ShareStateSnapshot {
    let paths = SharePaths::for_share(a_data_dir, share_id);
    let refs = shadow_references(&paths.shadow_git);
    let store = Store::open(a_data_dir).unwrap();
    let conn = store.0.lock().unwrap();
    let db_row = conn
        .query_row(
            "SELECT state, epoch, head, applied_commit, updated_at, format, branch, versioned
             FROM pool_shares WHERE id = ?1",
            [share_id],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                    r.get(7)?,
                ))
            },
        )
        .unwrap();
    let dot_git = snapshot_dir_bytes(&repo_dir.join(".git"));
    ShareStateSnapshot {
        refs,
        db_row,
        dot_git,
    }
}

async fn api_call(
    client: &reqwest::Client,
    host: &TestBackend,
    method: Method,
    path: &str,
    token: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut req = client
        .request(method, host.api(path))
        .bearer_auth(token)
        .header("user-agent", "Tap-Code/test");
    if let Some(payload) = body {
        req = req
            .header("content-type", "application/json")
            .body(payload.to_string());
    }
    let resp = req.send().await.unwrap();
    let code = resp.status().as_u16();
    let bytes = resp.bytes().await.unwrap();
    (code, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

async fn wait_until<F, Fut>(label: &str, mut pred: F)
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let deadline = Instant::now() + WAIT;
    while !pred().await {
        assert!(Instant::now() < deadline, "等待逾時：{label}");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
}

fn start_pool_backend(root: &Path, home: &Path) -> TestBackend {
    let home = home.to_path_buf();
    TestBackend::start_watching_with(&[root], move |cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", &home)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    })
}

/// 直連模式（`B -> Proxy -> A`）：
/// 驗證四種版本組合 ×（`/check`、讀取、推送）、欄位、舊版 B 被擋時零資料變更、
/// 來源損壞／`index.lock`／`detached`／`rebase` 四種狀態下的舊版 B，以及未授權 B 的錯誤完全不變。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_channel_four_version_combinations_anomalies_and_auth_ordering() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();

    let a = start_pool_backend(root.path(), &home);
    let b = start_pool_backend(root.path(), &home);
    let (proxy_url, proxy) = WireProxy::start(a.address.clone(), MODE_PASSTHROUGH);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();

    let (server_id, _, _) = pair_at(&client, &b, &a, &proxy_url).await;
    let paired_b = settled(&client, &b, &server_id).await;
    assert_eq!(paired_b["state"], "online", "{paired_b}");
    let store_b = Store::open(b.data_dir()).unwrap();
    let b_backend_id = store_b.backend_id().unwrap();
    let b_secret = store_b.server_secret(&server_id).unwrap().unwrap();

    // 準備另一台已配對但「未獲授權該共享」的執行內核 C，核對未授權錯誤絕不洩漏版本或共享存在與否。
    let c_host = start_pool_backend(root.path(), &home);
    let (c_server_id, _, _) = pair_at(&client, &c_host, &a, &proxy_url).await;
    let paired_c = settled(&client, &c_host, &c_server_id).await;
    assert_eq!(paired_c["state"], "online", "{paired_c}");
    let store_c = Store::open(c_host.data_dir()).unwrap();
    let c_backend_id = store_c.backend_id().unwrap();
    let c_secret = store_c.server_secret(&c_server_id).unwrap().unwrap();

    wait_until("B 與 C 完成配對登記", || async {
        let (_, peers) = api_call(&client, &a, Method::GET, "/pool/peers", &a.token, None).await;
        let arr = peers["peers"].as_array().cloned().unwrap_or_default();
        arr.iter().any(|p| p["backendId"] == b_backend_id)
            && arr.iter().any(|p| p["backendId"] == c_backend_id)
    })
    .await;

    // 讀出 B 在 A 登記的顯示名稱，核對「请先更新「<B>」的执行内核」精確填入 B 的名稱。
    let (_, peers_val) = api_call(&client, &a, Method::GET, "/pool/peers", &a.token, None).await;
    let b_display_name = peers_val["peers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["backendId"] == b_backend_id)
        .and_then(|p| p["name"].as_str())
        .unwrap()
        .to_string();
    let expected_upgrade_msg = format!("请先更新「{b_display_name}」的执行内核");

    // 建立兩個共享：
    // 1. Git 專案共享（初始在 main 分支，format=1）
    let git_dir = root.path().join("git-proj");
    fs::create_dir_all(&git_dir).unwrap();
    fs::write(git_dir.join("app.txt"), "v1\n").unwrap();
    host_git(&git_dir, &["init", "-b", "main"]);
    host_git(&git_dir, &["add", "app.txt"]);
    host_git(&git_dir, &["commit", "-m", "init main"]);

    let (st, git_share) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        &a.token,
        Some(json!({ "path": git_dir, "peers": [&b_backend_id] })),
    )
    .await;
    assert_eq!(st, 200, "{git_share}");
    let git_share_id = git_share["id"].as_str().unwrap().to_string();

    // 2. 未使用 Git 的本地資料夾共享（Local，format=1）
    let local_dir = root.path().join("local-folder");
    fs::create_dir_all(&local_dir).unwrap();
    fs::write(local_dir.join("note.txt"), "local-v1\n").unwrap();

    let (st, local_share) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        &a.token,
        Some(json!({ "path": local_dir, "peers": [&b_backend_id] })),
    )
    .await;
    assert_eq!(st, 200, "{local_share}");
    let local_share_id = local_share["id"].as_str().unwrap().to_string();

    // =========================================================================
    // 組合一：新 A + 新 B（直連：Available、/check、讀取、推送）
    // =========================================================================
    proxy.set_mode(MODE_PASSTHROUGH);
    proxy.clear_log();

    let (st_avail, avail) = api_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{server_id}/available"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_avail, 200, "{avail}");
    let git_item = avail["shares"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == git_share_id)
        .unwrap();
    assert_eq!(git_item["branch"], "main");
    assert_eq!(git_item["versioned"], true);
    assert!(
        git_item.get("syncState").is_none(),
        "Available 不應帶 syncState：{git_item}"
    );
    let local_item = avail["shares"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == local_share_id)
        .unwrap();
    assert_eq!(local_item["branch"], "main");
    assert_eq!(local_item["versioned"], false);
    assert!(local_item.get("syncState").is_none());

    // 在 B 新增 Git 共享副本並 clone（讀取）
    let (st_rep, rep_git) = api_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        &b.token,
        Some(json!({ "serverId": server_id, "folderId": git_share_id })),
    )
    .await;
    assert!(st_rep == 200 || st_rep == 201, "{rep_git}");
    let rep_git_id = rep_git["id"].as_str().unwrap().to_string();
    let (st_cl, cloned_git) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/clone"),
        &b.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(st_cl, 200, "{cloned_git}");
    let rep_git_path = PathBuf::from(cloned_git["path"].as_str().unwrap());
    assert_eq!(
        fs::read_to_string(rep_git_path.join("app.txt")).unwrap(),
        "v1\n"
    );

    // 觸發 B -> A 的 /check（GET /pool/replicas 會對已取得副本做背景檢查；或開會話預同步觸發 /check）
    let (st_sess, sess) = api_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        &b.token,
        Some(json!({ "replicaId": rep_git_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_sess, 201, "{sess}");
    let _ = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/sessions/{}/terminate", sess["id"].as_str().unwrap()),
        &b.token,
        Some(json!({})),
    )
    .await;

    // 推送（新 B -> 新 A，main 分支）
    fs::write(rep_git_path.join("app.txt"), "v2-from-new-b\n").unwrap();
    let (st_push, pushed) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_push, 200, "{pushed}");
    assert_eq!(pushed["push"]["state"], "synced");
    assert_eq!(
        fs::read_to_string(git_dir.join("app.txt")).unwrap(),
        "v2-from-new-b\n"
    );

    // 核對線上的真實欄位：Open 帶 branches=true、Ready 帶 branch/versioned、/check 查詢與回應都帶 branches=true
    {
        let log = proxy.log.lock().unwrap();
        assert!(
            log.check_queries
                .iter()
                .any(|q| q.contains("branches=true")),
            "新 B 的 /check 查詢參數必須帶 branches=true：{:?}",
            log.check_queries
        );
        assert!(
            log.check_responses
                .iter()
                .all(|r| r["branches"] == true && r["branch"] == "main" && r["versioned"] == true),
            "新 A 的 /check 回應必須帶 branches=true、branch、versioned：{:?}",
            log.check_responses
        );
        assert!(
            !log.git_opens.is_empty() && log.git_opens.iter().all(|o| o["branches"] == true),
            "新 B 的 Open 必須帶 branches=true：{:?}",
            log.git_opens
        );
        assert!(
            !log.git_readies.is_empty()
                && log
                    .git_readies
                    .iter()
                    .all(|r| r["branch"] == "main" && r["versioned"] == true),
            "新 A 的 Ready 必須帶 branch 與 versioned：{:?}",
            log.git_readies
        );
    }

    // =========================================================================
    // 組合二：舊 A + 新 B（直連：以省略新欄位的原始訊息模擬舊 A）
    // =========================================================================
    proxy.set_mode(MODE_OLD_A);
    proxy.clear_log();

    let (st_avail_old_a, _) = api_call(
        &client,
        &b,
        Method::GET,
        &format!("/pool/servers/{server_id}/available"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_avail_old_a, 200);

    // 新 B 對舊 A 執行 /check（透過開會話 presync）、讀取（update）與推送（push）皆照 main 正常運作
    fs::write(git_dir.join("app.txt"), "v3-on-old-a\n").unwrap();
    let (st_sess2, sess2) = api_call(
        &client,
        &b,
        Method::POST,
        "/sessions",
        &b.token,
        Some(json!({ "replicaId": rep_git_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_sess2, 201, "{sess2}");
    assert_eq!(sess2["poolPresync"]["state"], "updated", "{sess2}");
    assert_eq!(
        fs::read_to_string(rep_git_path.join("app.txt")).unwrap(),
        "v3-on-old-a\n"
    );
    let _ = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/sessions/{}/terminate", sess2["id"].as_str().unwrap()),
        &b.token,
        Some(json!({})),
    )
    .await;

    fs::write(rep_git_path.join("app.txt"), "v4-pushed-to-old-a\n").unwrap();
    let (st_push_old_a, pushed_old_a) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_push_old_a, 200, "{pushed_old_a}");
    assert_eq!(
        fs::read_to_string(git_dir.join("app.txt")).unwrap(),
        "v4-pushed-to-old-a\n"
    );

    // =========================================================================
    // 組合三：新 A + 舊 B（直連：未使用 Git 的 Local 共享，以省略 branches 的原始訊息模擬舊 B）
    // =========================================================================
    proxy.set_mode(MODE_OLD_B);
    proxy.clear_log();

    // 1) 舊 B 對 Local 共享呼叫原始 /check（無查詢參數）
    let (st_chk_local, chk_local) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{local_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(
        st_chk_local, 200,
        "未使用 Git 的共享應允許舊版 B /check：{chk_local}"
    );
    assert_eq!(chk_local["branches"], true);
    assert_eq!(chk_local["branch"], "main");
    assert_eq!(chk_local["versioned"], false);

    // 2) 舊 B 對 Local 共享讀取（clone）與推送（push）皆照 main 通過
    let (st_rep_loc, rep_loc) = api_call(
        &client,
        &b,
        Method::POST,
        "/pool/replicas",
        &b.token,
        Some(json!({ "serverId": server_id, "folderId": local_share_id })),
    )
    .await;
    assert!(st_rep_loc == 200 || st_rep_loc == 201, "{rep_loc}");
    let rep_loc_id = rep_loc["id"].as_str().unwrap().to_string();
    let (st_cl_loc, cloned_loc) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_loc_id}/clone"),
        &b.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(
        st_cl_loc, 200,
        "未使用 Git 的共享應允許舊版 B 讀取：{cloned_loc}"
    );
    let rep_loc_path = PathBuf::from(cloned_loc["path"].as_str().unwrap());
    assert_eq!(
        fs::read_to_string(rep_loc_path.join("note.txt")).unwrap(),
        "local-v1\n"
    );

    fs::write(rep_loc_path.join("note.txt"), "local-v2-from-old-b\n").unwrap();
    let (st_push_loc, pushed_loc) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_loc_id}/push"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(
        st_push_loc, 200,
        "未使用 Git 的共享應允許舊版 B 推送：{pushed_loc}"
    );
    assert_eq!(
        fs::read_to_string(local_dir.join("note.txt")).unwrap(),
        "local-v2-from-old-b\n"
    );

    // =========================================================================
    // 組合四：新 A + 舊 B（直連：format=1 Git 專案，/check、讀取、推送全部擋下且零資料變更）
    // =========================================================================
    // 在來源改一個未快照的檔案，若誤做快照就會改變影子引用與 pool_shares！
    fs::write(git_dir.join("app.txt"), "unsnapshotted-on-a\n").unwrap();
    let before_block = capture_share_state(a.data_dir(), &git_share_id, &git_dir);

    // 1) 舊 B 原始 /check（無 branches 參數）-> 409 unsupported_version
    let (st_chk_git, chk_git) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(st_chk_git, 409, "{chk_git}");
    assert_eq!(chk_git["code"], "unsupported_version");
    assert_eq!(chk_git["error"], expected_upgrade_msg);

    // 經 B 的 proxy::probe 也必須收到 unsupported_version（不可被轉成 busy）
    let git_remote_url = format!("tap-pool://{server_id}/{git_share_id}");
    // 2) 舊 B 讀取（經 helper 的 git clone 與副本 /fetch）
    let blocked_clone_dir = root.path().join("blocked-old-b-clone");
    let clone_out = b_git_raw(
        &b,
        &home,
        root.path(),
        &[
            "clone",
            &git_remote_url,
            blocked_clone_dir.to_str().unwrap(),
        ],
    )
    .await;
    assert!(!clone_out.status.success(), "舊版 B clone Git 共享必須失敗");
    let clone_stderr = String::from_utf8_lossy(&clone_out.stderr);
    assert!(
        clone_stderr.contains(&expected_upgrade_msg),
        "B 顯示的讀取拒絕訊息須含「{expected_upgrade_msg}」，實際：{clone_stderr}"
    );
    let (st_fetch_blk, fetch_blk) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/fetch"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_fetch_blk, 409, "{fetch_blk}");
    assert!(
        fetch_blk["error"]
            .as_str()
            .unwrap_or_default()
            .contains(&expected_upgrade_msg),
        "{fetch_blk}"
    );

    // 3) 舊 B 推送（經 helper 的 git push 與副本 /push）
    fs::write(rep_git_path.join("old-b.txt"), "blocked-push\n").unwrap();
    host_git(&rep_git_path, &["add", "old-b.txt"]);
    host_git(&rep_git_path, &["commit", "-m", "old b commit"]);
    let push_out = b_git_raw(&b, &home, &rep_git_path, &["push", "origin", "HEAD:main"]).await;
    assert!(!push_out.status.success(), "舊版 B push Git 共享必須失敗");
    let push_stderr = String::from_utf8_lossy(&push_out.stderr);
    assert!(
        push_stderr.contains(&expected_upgrade_msg),
        "B 顯示的推送拒絕訊息須含「{expected_upgrade_msg}」，實際：{push_stderr}"
    );
    let (st_api_push_blk, api_push_blk) = api_call(
        &client,
        &b,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b.token,
        None,
    )
    .await;
    assert_eq!(st_api_push_blk, 409, "{api_push_blk}");
    assert_eq!(api_push_blk["code"], "unsupported_version");
    assert!(
        api_push_blk["error"]
            .as_str()
            .unwrap_or_default()
            .contains("请先更新"),
        "{api_push_blk}"
    );
    assert!(!git_dir.join("old-b.txt").exists());

    // 核對被擋後：影子的引用、pool_shares、來源的 .git 一個位元組都不變！
    let after_block = capture_share_state(a.data_dir(), &git_share_id, &git_dir);
    assert_eq!(
        after_block, before_block,
        "舊版 B 被擋時不得建立快照或改動影子引用、pool_shares 與來源 .git"
    );

    // 補充：還沒升級的舊共享（format=0）由 Git 管理時，舊版 B 同樣擋下
    {
        let store_a = Store::open(a.data_dir()).unwrap();
        let conn = store_a.0.lock().unwrap();
        conn.execute(
            "UPDATE pool_shares SET format = 0 WHERE id = ?1",
            params![git_share_id],
        )
        .unwrap();
    }
    let (st_f0, chk_f0) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(st_f0, 409, "{chk_f0}");
    assert_eq!(chk_f0["code"], "unsupported_version", "{chk_f0}");
    {
        let store_a = Store::open(a.data_dir()).unwrap();
        let conn = store_a.0.lock().unwrap();
        conn.execute(
            "UPDATE pool_shares SET format = 1 WHERE id = ?1",
            params![git_share_id],
        )
        .unwrap();
    }

    // =========================================================================
    // 沒有授權的 B（C 未獲授權該共享，以及不存在的共享 ID）：錯誤與新版完全相同（403 not_shared）
    // =========================================================================
    let fake_share_id = "00000000-0000-4000-8000-000000000099";
    for target_id in [git_share_id.as_str(), fake_share_id] {
        // 新版請求（帶 ?branches=true）vs 舊版請求（省略 branches）
        proxy.set_mode(MODE_PASSTHROUGH);
        let (st_new, body_new) = api_call(
            &client,
            &a,
            Method::GET,
            &format!("/pool/shares/{target_id}/check?branches=true"),
            &c_secret,
            None,
        )
        .await;
        proxy.set_mode(MODE_OLD_B);
        let (st_old, body_old) = api_call(
            &client,
            &a,
            Method::GET,
            &format!("/pool/shares/{target_id}/check"),
            &c_secret,
            None,
        )
        .await;
        assert_eq!(st_old, 404, "{body_old}");
        assert_eq!(body_old["code"], "not_shared");
        assert_eq!((st_old, &body_old), (st_new, &body_new));

        // WebSocket 讀取與推送：未授權的 C 送出省略 branches 的原始 Open 也必須回 not_shared
        for service in ["git-upload-pack", "git-receive-pack"] {
            let mut ws_req = format!("ws://{}/api/v1/pool/git", a.address)
                .into_client_request()
                .unwrap();
            ws_req.headers_mut().insert(
                "authorization",
                format!("Bearer {c_secret}").parse().unwrap(),
            );
            ws_req
                .headers_mut()
                .insert("user-agent", "Tap-Code/test".parse().unwrap());
            let (mut ws, _) = connect_async(ws_req).await.unwrap();
            let raw_open = raw_legacy_open_frame(
                json!({
                    "v": 1,
                    "service": service,
                    "folder": target_id,
                    "window": frame::DEFAULT_WINDOW,
                })
                .to_string()
                .as_bytes(),
            );
            ws.send(TungMessage::Binary(raw_open.into())).await.unwrap();
            let msg = timeout(WAIT, ws.next()).await.unwrap().unwrap().unwrap();
            let TungMessage::Binary(frame_bytes) = msg else {
                panic!("預期二進位錯誤框：{msg:?}");
            };
            match Frame::decode(&frame_bytes).unwrap() {
                Frame::Error(err) => assert_eq!(
                    err.code, "not_shared",
                    "未授權的舊版 B 不得得知共享是否存在或使用 Git：{err:?}"
                ),
                other => panic!("預期 Error(not_shared)，實際：{other:?}"),
            }
        }
    }

    // =========================================================================
    // 四種特殊來源狀態下的舊版 B：detached、rebase、index.lock、來源損壞
    // =========================================================================
    proxy.set_mode(MODE_OLD_B);
    // 先清掉未提交改動以便切換狀態
    host_git(&git_dir, &["checkout", "--", "app.txt"]);

    // (1) detached HEAD -> 仍是 Git 專案，回 409 unsupported_version
    host_git(&git_dir, &["checkout", "-q", "--detach", "HEAD"]);
    let (st_det, body_det) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(st_det, 409, "{body_det}");
    assert_eq!(body_det["code"], "unsupported_version");
    assert_eq!(body_det["error"], expected_upgrade_msg);
    let out_det = b_git_raw(&b, &home, &rep_git_path, &["fetch", "origin"]).await;
    assert!(!out_det.status.success());
    assert!(String::from_utf8_lossy(&out_det.stderr).contains(&expected_upgrade_msg));

    // (2) rebase 進行中（detached + .git/rebase-merge 存在）-> 回 409 unsupported_version
    let rebase_dir = git_dir.join(".git/rebase-merge");
    fs::create_dir_all(&rebase_dir).unwrap();
    let (st_reb, body_reb) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(st_reb, 409, "{body_reb}");
    assert_eq!(body_reb["code"], "unsupported_version");
    assert_eq!(body_reb["error"], expected_upgrade_msg);
    let out_reb = b_git_raw(&b, &home, &rep_git_path, &["push", "origin", "HEAD:main"]).await;
    assert!(!out_reb.status.success());
    assert!(String::from_utf8_lossy(&out_reb.stderr).contains(&expected_upgrade_msg));
    fs::remove_dir_all(&rebase_dir).unwrap();
    host_git(&git_dir, &["checkout", "-q", "main"]);

    // (3) index.lock 存在 -> 觀測失敗原樣回 busy（503），不可當成未使用 Git 放行
    let lock_file = git_dir.join(".git/index.lock");
    fs::write(&lock_file, "locked").unwrap();
    let (st_lck, body_lck) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(
        st_lck, 503,
        "舊版 B 遇到 index.lock 必須回 busy：{body_lck}"
    );
    assert_eq!(body_lck["code"], "busy");
    let out_lck = b_git_raw(&b, &home, &rep_git_path, &["fetch", "origin"]).await;
    assert!(
        !out_lck.status.success(),
        "index.lock 存在時不可放行舊版 B 讀取"
    );
    fs::remove_file(&lock_file).unwrap();

    // (4) 來源倉庫損壞（損壞 .git/HEAD）-> 觀測失敗原樣回 branch_unavailable（409），不可當成未使用 Git 放行
    let head_file = git_dir.join(".git/HEAD");
    let saved_head = fs::read(&head_file).unwrap();
    fs::write(&head_file, "corrupt-not-a-ref\n").unwrap();
    let (st_bad, body_bad) = api_call(
        &client,
        &a,
        Method::GET,
        &format!("/pool/shares/{git_share_id}/check"),
        &b_secret,
        None,
    )
    .await;
    assert_eq!(st_bad, 409, "舊版 B 遇到損壞倉庫必須回原錯誤：{body_bad}");
    assert_eq!(body_bad["code"], "branch_unavailable");
    let out_bad = b_git_raw(&b, &home, &rep_git_path, &["fetch", "origin"]).await;
    assert!(!out_bad.status.success(), "來源損壞時不可放行舊版 B 讀取");
    fs::write(&head_file, saved_head).unwrap();

    // (5) 未使用 Git 的 format=1 共享來源移走後，舊版 B 的 /check 與讀取都必須讓狀態變成 missing
    for kind in ["check", "read"] {
        let vanish_dir = root.path().join(format!("vanish-local-{kind}"));
        fs::create_dir_all(&vanish_dir).unwrap();
        fs::write(vanish_dir.join("x.txt"), "vanish\n").unwrap();
        let (st_v, v_share) = api_call(
            &client,
            &a,
            Method::POST,
            "/pool/shares",
            &a.token,
            Some(json!({ "path": vanish_dir, "peers": [&b_backend_id] })),
        )
        .await;
        assert_eq!(st_v, 200, "{v_share}");
        let v_id = v_share["id"].as_str().unwrap().to_string();
        fs::remove_dir_all(&vanish_dir).unwrap();

        if kind == "check" {
            let (st_mc, body_mc) = api_call(
                &client,
                &a,
                Method::GET,
                &format!("/pool/shares/{v_id}/check"),
                &b_secret,
                None,
            )
            .await;
            assert_eq!(st_mc, 409, "{body_mc}");
            assert_eq!(body_mc["code"], "missing");
        } else {
            let v_url = format!("tap-pool://{server_id}/{v_id}");
            let out_mr = b_git_raw(
                &b,
                &home,
                root.path(),
                &[
                    "clone",
                    &v_url,
                    root.path().join("vanish-clone").to_str().unwrap(),
                ],
            )
            .await;
            assert!(!out_mr.status.success());
        }
        let (st_list, shares_after) =
            api_call(&client, &a, Method::GET, "/pool/shares", &a.token, None).await;
        assert_eq!(st_list, 200);
        let v_item = shares_after["shares"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == v_id)
            .unwrap();
        assert_eq!(
            v_item["state"], "missing",
            "舊版 B 的 {kind} 遇到來源移走後，共享狀態必須標為 missing：{v_item}"
        );
    }
}

/// 反向通道（`A -> Proxy -> B`）：
/// 驗證初始清單（`Hello`）與增量（`Catalog`）皆帶 `branch`、`versioned`（省略 `syncState`），
/// 並驗證四種版本組合 ×（反向 `/check`、讀取、推送）及未授權請求的順序。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reverse_channel_catalog_fields_and_four_version_combinations() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir_all(&home).unwrap();

    let a = start_pool_backend(root.path(), &home);
    let b1 = start_pool_backend(root.path(), &home);
    let (b1_proxy_url, proxy) = WireProxy::start(b1.address.clone(), MODE_PASSTHROUGH);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let b1_backend_id = Store::open(b1.data_dir()).unwrap().backend_id().unwrap();

    // A 建立兩個共享：一個 Git 專案（main 分支），一個未使用 Git 的本地資料夾
    let git_dir = root.path().join("rev-git");
    fs::create_dir_all(&git_dir).unwrap();
    fs::write(git_dir.join("main.txt"), "rev-v1\n").unwrap();
    host_git(&git_dir, &["init", "-b", "main"]);
    host_git(&git_dir, &["add", "main.txt"]);
    host_git(&git_dir, &["commit", "-m", "rev init"]);

    let local_dir = root.path().join("rev-local");
    fs::create_dir_all(&local_dir).unwrap();
    fs::write(local_dir.join("plain.txt"), "plain-v1\n").unwrap();

    // A 透過代理網址單向添加 B1（名稱「远程内核 B1」）
    let (s_code, s_val) = api_call(
        &client,
        &a,
        Method::POST,
        "/servers",
        &a.token,
        Some(json!({
            "name": "远程内核 B1",
            "url": b1_proxy_url,
            "token": b1.token,
        })),
    )
    .await;
    assert_eq!(s_code, 200, "{s_val}");
    let b1_server_id = s_val["id"].as_str().unwrap().to_string();
    let b1_display_name = s_val["name"].as_str().unwrap().to_string();

    let a_backend_id = Store::open(a.data_dir()).unwrap().backend_id().unwrap();

    // 先建立第一個共享（Git 專案）授權給 B1 -> 觸發反向通道建立與初始 Hello 清單
    let (st_g, git_share) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        &a.token,
        Some(json!({ "path": git_dir, "peers": [&b1_backend_id] })),
    )
    .await;
    assert_eq!(st_g, 200, "{git_share}");
    let git_share_id = git_share["id"].as_str().unwrap().to_string();

    wait_until("B1 經反向通道收到初始 Hello 清單", || async {
        let (code, avail) = api_call(
            &client,
            &b1,
            Method::GET,
            &format!("/pool/servers/{a_backend_id}/available"),
            &b1.token,
            None,
        )
        .await;
        code == 200
            && avail["shares"]
                .as_array()
                .is_some_and(|arr| arr.iter().any(|s| s["id"] == git_share_id))
    })
    .await;

    // 接著在既有反向連線上新增第二個共享（Local 資料夾） -> 觸發增量 Catalog！
    let (st_l, local_share) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        &a.token,
        Some(json!({ "path": local_dir, "peers": [&b1_backend_id] })),
    )
    .await;
    assert_eq!(st_l, 200, "{local_share}");
    let local_share_id = local_share["id"].as_str().unwrap().to_string();

    wait_until("B1 經反向通道收到增量 Catalog 清單", || async {
        proxy.log.lock().unwrap().rev_catalogs.iter().any(|c| {
            c["shares"]
                .as_array()
                .is_some_and(|arr| arr.iter().any(|s| s["id"] == local_share_id))
        })
    })
    .await;

    // 核對反向通道的初始清單（Hello）與增量（Catalog）以及 Welcome 能力旗標
    {
        let log = proxy.log.lock().unwrap();
        assert!(!log.rev_hellos.is_empty(), "應記錄到 Hello");
        let hello = &log.rev_hellos[0];
        assert_eq!(
            hello["branches"], true,
            "Hello 必須帶 branches: true：{hello}"
        );
        let h_git = hello["shares"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == git_share_id)
            .expect("Hello 初始清單應含第一個共享");
        assert_eq!(h_git["branch"], "main");
        assert_eq!(h_git["versioned"], true);
        assert!(
            h_git.get("syncState").is_none(),
            "Hello.shares 不應帶 syncState"
        );

        assert!(!log.rev_welcomes.is_empty(), "應記錄到 Welcome");
        assert_eq!(
            log.rev_welcomes[0]["branches"], true,
            "Welcome 必須帶 branches: true"
        );

        assert!(!log.rev_catalogs.is_empty(), "應記錄到增量 Catalog");
        let last_cat = log.rev_catalogs.last().unwrap();
        let c_git = last_cat["shares"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == git_share_id)
            .unwrap();
        assert_eq!(c_git["branch"], "main");
        assert_eq!(c_git["versioned"], true);
        assert!(c_git.get("syncState").is_none());
        let c_loc = last_cat["shares"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == local_share_id)
            .unwrap();
        assert_eq!(c_loc["branch"], "main");
        assert_eq!(c_loc["versioned"], false);
        assert!(c_loc.get("syncState").is_none());
    }

    // 在 A 登記兩個本地項目，供 /pool/execute 在 B1 上建立並取得反向副本
    let (st_pg, pg_val) = api_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        &a.token,
        Some(json!({ "name": "反向Git項目", "path": git_dir })),
    )
    .await;
    assert!(st_pg == 200 || st_pg == 201, "{pg_val}");
    let git_proj_id = pg_val["id"].as_str().unwrap().to_string();

    let (st_pl, pl_val) = api_call(
        &client,
        &a,
        Method::POST,
        "/projects",
        &a.token,
        Some(json!({ "name": "反向本地項目", "path": local_dir })),
    )
    .await;
    assert!(st_pl == 200 || st_pl == 201, "{pl_val}");
    let loc_proj_id = pl_val["id"].as_str().unwrap().to_string();

    // =========================================================================
    // 反向組合一：新 A + 新 B（經 /pool/execute 建立並 clone 讀取、RpcCall::Probe /check、push 推送）
    // =========================================================================
    let (st_ex_g, ex_g) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        &a.token,
        Some(json!({
            "idempotencyKey": "rev-cap-git-1",
            "projectId": git_proj_id,
            "serverId": b1_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(st_ex_g, 201, "{ex_g}");
    let rep_git_id = ex_g["replicaId"].as_str().unwrap().to_string();
    let rep_git_path = PathBuf::from(ex_g["replica"]["path"].as_str().unwrap());
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!(
            "/sessions/{}/terminate",
            ex_g["session"]["id"].as_str().unwrap()
        ),
        &b1.token,
        Some(json!({})),
    )
    .await;

    // 觸發反向 RpcCall::Probe
    let (st_s1, s1) = api_call(
        &client,
        &b1,
        Method::POST,
        "/sessions",
        &b1.token,
        Some(json!({ "replicaId": rep_git_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_s1, 201, "{s1}");
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/sessions/{}/terminate", s1["id"].as_str().unwrap()),
        &b1.token,
        Some(json!({})),
    )
    .await;

    fs::write(rep_git_path.join("main.txt"), "rev-v2-from-new-b\n").unwrap();
    let (st_p1, p1) = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b1.token,
        None,
    )
    .await;
    assert_eq!(st_p1, 200, "{p1}");
    assert_eq!(
        fs::read_to_string(git_dir.join("main.txt")).unwrap(),
        "rev-v2-from-new-b\n"
    );

    {
        let log = proxy.log.lock().unwrap();
        assert!(
            !log.rev_probe_calls.is_empty()
                && log
                    .rev_probe_calls
                    .iter()
                    .all(|c| c["call"]["branches"] == true),
            "反向 RpcCall::Probe 必須帶 branches: true：{:?}",
            log.rev_probe_calls
        );
        assert!(
            !log.rev_probe_replies.is_empty()
                && log.rev_probe_replies.iter().all(|r| {
                    let ok = &r["result"]["Ok"];
                    ok["branches"] == true && ok["branch"] == "main" && ok["versioned"] == true
                }),
            "反向 RpcData::Probe 回應必須帶 branches: true、branch、versioned：{:?}",
            log.rev_probe_replies
        );
        assert!(
            !log.rev_opens.is_empty() && log.rev_opens.iter().all(|o| o["branches"] == true),
            "反向 Open 必須帶 branches: true"
        );
        assert!(
            !log.rev_readies.is_empty()
                && log
                    .rev_readies
                    .iter()
                    .all(|r| r["branch"] == "main" && r["versioned"] == true),
            "反向 Ready 必須帶 branch 與 versioned"
        );
    }

    // 切換模式並重連反向通道輔助函式（斷開再重連 A 上的 B1，使握手也經過對應模式！）
    let reconnect_reverse = |mode: u8| {
        let client = client.clone();
        let proxy = proxy.clone();
        let b1_server_id = b1_server_id.clone();
        let a_url = a.url();
        let a_tok = a.token.clone();
        let b1_url = b1.url();
        let b1_tok = b1.token.clone();
        async move {
            proxy.set_mode(mode);
            proxy.clear_log();
            let dc = client
                .put(format!("{a_url}api/v1/servers/{b1_server_id}/connection"))
                .bearer_auth(&a_tok)
                .header("content-type", "application/json")
                .body(r#"{"connected":false}"#)
                .send()
                .await
                .unwrap();
            assert_eq!(dc.status().as_u16(), 200);
            wait_until("反向通道斷開", || async {
                let bytes = client
                    .get(format!("{b1_url}api/v1/pool/replicas"))
                    .bearer_auth(&b1_tok)
                    .send()
                    .await
                    .unwrap()
                    .bytes()
                    .await
                    .unwrap();
                let r: Value = serde_json::from_slice(&bytes).unwrap();
                r["servers"]
                    .as_array()
                    .is_some_and(|arr| arr.iter().all(|s| s["connected"] == false))
            })
            .await;
            let rc = client
                .put(format!("{a_url}api/v1/servers/{b1_server_id}/connection"))
                .bearer_auth(&a_tok)
                .header("content-type", "application/json")
                .body(r#"{"connected":true}"#)
                .send()
                .await
                .unwrap();
            assert_eq!(rc.status().as_u16(), 200);
            wait_until("反向通道重新連上", || async {
                let bytes = client
                    .get(format!("{b1_url}api/v1/pool/replicas"))
                    .bearer_auth(&b1_tok)
                    .send()
                    .await
                    .unwrap()
                    .bytes()
                    .await
                    .unwrap();
                let r: Value = serde_json::from_slice(&bytes).unwrap();
                r["servers"]
                    .as_array()
                    .is_some_and(|arr| arr.iter().any(|s| s["connected"] == true))
            })
            .await;
        }
    };

    // =========================================================================
    // 反向組合二：舊 A + 新 B（重連握手 Hello、Catalog、Probe、Ready 全為省略欄位的舊版原始訊息）
    // =========================================================================
    reconnect_reverse(MODE_OLD_A).await;
    fs::write(git_dir.join("main.txt"), "rev-v3-old-a\n").unwrap();
    let (st_s2, s2) = api_call(
        &client,
        &b1,
        Method::POST,
        "/sessions",
        &b1.token,
        Some(json!({ "replicaId": rep_git_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_s2, 201, "{s2}");
    assert_eq!(s2["poolPresync"]["state"], "updated", "{s2}");
    assert_eq!(
        fs::read_to_string(rep_git_path.join("main.txt")).unwrap(),
        "rev-v3-old-a\n"
    );
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/sessions/{}/terminate", s2["id"].as_str().unwrap()),
        &b1.token,
        Some(json!({})),
    )
    .await;

    fs::write(rep_git_path.join("main.txt"), "rev-v4-to-old-a\n").unwrap();
    let (st_p2, p2) = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b1.token,
        None,
    )
    .await;
    assert_eq!(st_p2, 200, "{p2}");
    assert_eq!(
        fs::read_to_string(git_dir.join("main.txt")).unwrap(),
        "rev-v4-to-old-a\n"
    );

    // =========================================================================
    // 反向組合三：新 A + 舊 B（重連握手 Welcome、RpcCall::Probe、Open 全省略 branches；未使用 Git 通過）
    // =========================================================================
    reconnect_reverse(MODE_OLD_B).await;
    let (st_ex_l, ex_l) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/execute",
        &a.token,
        Some(json!({
            "idempotencyKey": "rev-cap-loc-1",
            "projectId": loc_proj_id,
            "serverId": b1_server_id,
            "agent": "shell",
            "args": ["-c", "exit 0"],
        })),
    )
    .await;
    assert_eq!(
        st_ex_l, 201,
        "反向通道未使用 Git 共享應允許舊版 B 讀取：{ex_l}"
    );
    let rep_loc_id = ex_l["replicaId"].as_str().unwrap().to_string();
    let rep_loc_path = PathBuf::from(ex_l["replica"]["path"].as_str().unwrap());
    let ex_l_sid = ex_l["session"]["id"].as_str().unwrap().to_string();
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/sessions/{ex_l_sid}/terminate"),
        &b1.token,
        Some(json!({})),
    )
    .await;
    wait_until("反向本地測試會話結束", || async {
        let (_, s) = api_call(
            &client,
            &b1,
            Method::GET,
            &format!("/sessions/{ex_l_sid}"),
            &b1.token,
            None,
        )
        .await;
        s["status"] != "running"
    })
    .await;
    assert_eq!(
        fs::read_to_string(rep_loc_path.join("plain.txt")).unwrap(),
        "plain-v1\n"
    );

    // 觸發反向 /check（舊 B 省略 branches）-> Local 共享通過
    proxy.clear_log();
    let (st_s3, s3) = api_call(
        &client,
        &b1,
        Method::POST,
        "/sessions",
        &b1.token,
        Some(json!({ "replicaId": rep_loc_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_s3, 201, "{s3}");
    assert_eq!(s3["poolPresync"]["state"], "up_to_date", "{s3}");
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/sessions/{}/terminate", s3["id"].as_str().unwrap()),
        &b1.token,
        Some(json!({})),
    )
    .await;
    {
        let log = proxy.log.lock().unwrap();
        assert!(
            log.rev_probe_replies
                .iter()
                .any(|r| r["result"]["Ok"]["kind"] == "probe"),
            "反向未使用 Git 的 /check 對舊版 B 應回 Ok：{:?}",
            log.rev_probe_replies
        );
    }

    fs::write(rep_loc_path.join("plain.txt"), "plain-v2-old-b\n").unwrap();
    let (st_p_loc, p_loc) = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/pool/replicas/{rep_loc_id}/push"),
        &b1.token,
        None,
    )
    .await;
    assert_eq!(
        st_p_loc, 200,
        "反向通道未使用 Git 共享應允許舊版 B 推送：{p_loc}"
    );
    assert_eq!(
        fs::read_to_string(local_dir.join("plain.txt")).unwrap(),
        "plain-v2-old-b\n"
    );

    // =========================================================================
    // 反向組合四：新 A + 舊 B（Git 專案：反向 /check、讀取、推送全部擋下且零資料變更）
    // =========================================================================
    fs::write(git_dir.join("main.txt"), "rev-unsnapshotted\n").unwrap();
    let rev_before = capture_share_state(a.data_dir(), &git_share_id, &git_dir);
    let expected_rev_msg = format!("请先更新「{b1_display_name}」的执行内核");
    proxy.clear_log();

    // 1) 觸發反向 /check（開會話 presync 先呼叫 rpc_probe，再 fallback fetch，兩者皆被擋！）
    let (st_s4, s4) = api_call(
        &client,
        &b1,
        Method::POST,
        "/sessions",
        &b1.token,
        Some(json!({ "replicaId": rep_git_id, "agent": "shell", "args": ["-c", "exit 0"] })),
    )
    .await;
    assert_eq!(st_s4, 201, "{s4}");
    assert_eq!(s4["poolPresync"]["state"], "offline", "{s4}");
    let _ = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/sessions/{}/terminate", s4["id"].as_str().unwrap()),
        &b1.token,
        Some(json!({})),
    )
    .await;
    {
        let log = proxy.log.lock().unwrap();
        let probe_err = log
            .rev_probe_replies
            .iter()
            .find_map(|r| r["result"].get("Err"))
            .expect("反向 /check 對舊版 B 的 Git 共享必須回 Err");
        assert_eq!(probe_err["status"], 409);
        assert_eq!(probe_err["code"], "unsupported_version");
        assert_eq!(probe_err["message"], expected_rev_msg);
    }

    // 2) 反向讀取（fetch & git fetch stderr）
    let (st_rf, rf_body) = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/fetch"),
        &b1.token,
        None,
    )
    .await;
    assert_eq!(st_rf, 409, "{rf_body}");
    assert!(
        rf_body["error"]
            .as_str()
            .unwrap_or_default()
            .contains(&expected_rev_msg),
        "{rf_body}"
    );

    let rev_fetch_out = b_git_raw(&b1, &home, &rep_git_path, &["fetch", "origin"]).await;
    assert!(!rev_fetch_out.status.success());
    assert!(
        String::from_utf8_lossy(&rev_fetch_out.stderr).contains(&expected_rev_msg),
        "{}",
        String::from_utf8_lossy(&rev_fetch_out.stderr)
    );

    // 3) 反向推送（push & git push stderr）
    fs::write(rep_git_path.join("rev-old-b.txt"), "blocked\n").unwrap();
    host_git(&rep_git_path, &["add", "rev-old-b.txt"]);
    host_git(&rep_git_path, &["commit", "-m", "rev old b"]);
    let rev_push_out = b_git_raw(&b1, &home, &rep_git_path, &["push", "origin", "HEAD:main"]).await;
    assert!(!rev_push_out.status.success());
    assert!(
        String::from_utf8_lossy(&rev_push_out.stderr).contains(&expected_rev_msg),
        "{}",
        String::from_utf8_lossy(&rev_push_out.stderr)
    );

    let (st_rp, rp_body) = api_call(
        &client,
        &b1,
        Method::POST,
        &format!("/pool/replicas/{rep_git_id}/push"),
        &b1.token,
        None,
    )
    .await;
    assert_eq!(st_rp, 409, "{rp_body}");
    assert_eq!(rp_body["code"], "unsupported_version");
    assert_eq!(rp_body["error"], expected_rev_msg);

    // 被擋時影子引用、pool_shares、來源 .git 完全不變！
    let rev_after = capture_share_state(a.data_dir(), &git_share_id, &git_dir);
    assert_eq!(
        rev_after, rev_before,
        "反向通道擋下舊版 B 時不得改動影子引用、pool_shares 或來源 .git"
    );

    // 反向通道未授權共享：建立不授權給 B1 的第三個 Git 共享，舊版 B1 存取時必須得 not_shared（與現在完全相同）
    let secret_git = root.path().join("rev-ungranted-git");
    fs::create_dir_all(&secret_git).unwrap();
    fs::write(secret_git.join("s.txt"), "secret\n").unwrap();
    host_git(&secret_git, &["init", "-b", "main"]);
    host_git(&secret_git, &["add", "s.txt"]);
    host_git(&secret_git, &["commit", "-m", "secret"]);
    let (st_ug, ug_share) = api_call(
        &client,
        &a,
        Method::POST,
        "/pool/shares",
        &a.token,
        Some(json!({ "path": secret_git, "peers": [] })),
    )
    .await;
    assert_eq!(st_ug, 200, "{ug_share}");
    let ug_id = ug_share["id"].as_str().unwrap();
    let ug_url = format!("tap-pool://{a_backend_id}/{ug_id}");
    let ug_clone = b_git_raw(
        &b1,
        &home,
        root.path(),
        &[
            "clone",
            &ug_url,
            root.path().join("ug-clone").to_str().unwrap(),
        ],
    )
    .await;
    assert!(!ug_clone.status.success());
    let ug_stderr = String::from_utf8_lossy(&ug_clone.stderr);
    assert!(
        !ug_stderr.contains("请先更新"),
        "未授權的舊版 B 不得收到版本升級提示：{ug_stderr}"
    );
}
