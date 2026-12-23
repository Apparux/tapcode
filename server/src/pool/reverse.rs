//! 核心池反向多路復用通道（`A -> B`，`WS /api/v1/pool/reverse-channel`）。
//!
//! 本地項目擁有端 `A` 主動出站連向遠端執行內核 `B`，以 `Store` 主密鑰衍生的確定性 P-256 身份密鑰完成
//! Challenge-Response 雙向驗身（`B` 端以 `pool_owners` 實施 TOFU 釘選），在同一條二進位 WebSocket 上多路復用：
//! - `stream_id == 0`：JSON 控制幀（握手、授權目錄即時推送 `Catalog`、輕量 RPC `Available`／`Probe`／`PushStatus`、心跳）。
//! - `stream_id > 0`：`B -> A` 發起的虛擬 Git 傳輸流（`op = 1` 承載原有 `Frame::encode()`、`op = 2` 關閉單一虛擬流而不中斷底層連線）。
//!
//! `OutboundPoolSupervisor` 在 `A` 背景獨立維護所有已授權且未主動斷開（`!server.disconnected`）的反向通道，
//! 不受頁面或 UI 中轉 5 分鐘閒置影響；`A` 離線時 `B` 將對應副本標為 `disconnected`（不設 `needs_confirmation`），
//! 保留既有副本與會話獨立運作，`A` 恢復在線後自動重連並對帳未知推送。

use super::{
    channel::{FrameRead, FrameWrite},
    frame::{self, Frame},
    git::{self, PeerAuth},
    peers::{self, Available},
    shares, transactions, Limits, PoolError,
};
use crate::{
    servers::{self, Server},
    storage::{now, Credential, Store},
    AppState,
};
use axum::{
    extract::ws::{Message as AxumMessage, WebSocket, WebSocketUpgrade},
    http::StatusCode,
    response::{IntoResponse, Response},
};
use futures_util::{SinkExt, StreamExt};
use p256::{
    ecdsa::{
        signature::{Signer, Verifier},
        Signature, SigningKey, VerifyingKey,
    },
    elliptic_curve::sec1::ToEncodedPoint,
    SecretKey,
};
use rand::RngCore;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    io,
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
        Arc, Mutex, Weak,
    },
    time::Duration,
};
use tokio::{
    sync::{mpsc, oneshot, watch, Mutex as AsyncMutex, Notify},
    time::{timeout, Instant},
};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{
        client::IntoClientRequest,
        error::Error as WsError,
        http::{header, HeaderValue},
        protocol::WebSocketConfig,
        Message as TungMessage,
    },
};

const PROTOCOL_VERSION: u32 = 1;
const MAX_MUX_MESSAGE: usize = frame::MAX_MESSAGE + 16;
const OP_FRAME: u8 = 1;
const OP_CLOSE: u8 = 2;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const RPC_TIMEOUT: Duration = Duration::from_secs(30);
const PING_INTERVAL: Duration = Duration::from_secs(25);
const DEAD_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_ACTIVE_STREAMS: usize = 32;
const BACKOFF_STEPS_SECS: [u64; 6] = [1, 2, 4, 8, 15, 30];

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum ControlPacket {
    Challenge {
        v: u32,
        nonce: String,
        executor_backend_id: String,
    },
    Hello {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        branches: bool,
        v: u32,
        owner_backend_id: String,
        owner_name: String,
        owner_version: String,
        public_key: String,
        timestamp: u64,
        signature: String,
        shares: Vec<Available>,
    },
    Welcome {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        branches: bool,
        v: u32,
    },
    Rejected {
        code: String,
        message: String,
    },
    Catalog {
        shares: Vec<Available>,
    },
    RpcRequest {
        id: u64,
        call: RpcCall,
    },
    RpcResponse {
        id: u64,
        result: Result<RpcData, WireError>,
    },
    Ping {
        at: u64,
    },
    Pong {
        at: u64,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "method", rename_all = "snake_case")]
enum RpcCall {
    Available,
    Probe {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        branches: bool,
        folder: String,
    },
    PushStatus {
        folder: String,
        stream: Option<String>,
        commit: Option<String>,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum RpcData {
    Available {
        shares: Vec<Available>,
    },
    Probe {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        branches: bool,
        #[serde(flatten)]
        source: super::frame::BranchInfo,
        head: Option<String>,
        changed: Option<bool>,
    },
    PushStatus {
        value: Value,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct WireError {
    pub status: u16,
    pub code: String,
    pub message: String,
}

impl WireError {
    fn from_pool(err: PoolError) -> Self {
        Self {
            status: err.status.as_u16(),
            code: err.code.to_string(),
            message: err.message,
        }
    }

    fn into_pool(self) -> PoolError {
        let mut err = PoolError::from_code(&self.code, self.message);
        if let Ok(status) = StatusCode::from_u16(self.status) {
            err.status = status;
        }
        err
    }
}

enum StreamEvent {
    Frame(Vec<u8>),
    Closed,
}

fn encode_control(packet: &ControlPacket) -> Vec<u8> {
    let mut out = Vec::with_capacity(256);
    out.extend_from_slice(&0u32.to_be_bytes());
    let _ = serde_json::to_writer(&mut out, packet);
    out
}

fn encode_stream_frame(stream_id: u32, frame_bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + frame_bytes.len());
    out.extend_from_slice(&stream_id.to_be_bytes());
    out.push(OP_FRAME);
    out.extend_from_slice(frame_bytes);
    out
}

fn encode_stream_close(stream_id: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(5);
    out.extend_from_slice(&stream_id.to_be_bytes());
    out.push(OP_CLOSE);
    out
}

fn decode_control(payload: &[u8]) -> Result<ControlPacket, PoolError> {
    serde_json::from_slice(payload)
        .map_err(|_| PoolError::bad("protocol_error", "反向通道控制消息格式有误"))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn owner_signing_key(store: &Store) -> (SigningKey, Vec<u8>) {
    for counter in 0u8..=16 {
        let derived = if counter == 0 {
            store.derive_key(b"tap-code-pool-owner-v1")
        } else {
            let mut info = b"tap-code-pool-owner-v1:".to_vec();
            info.push(counter);
            store.derive_key(&info)
        };
        if let Ok(secret) = SecretKey::from_slice(&derived) {
            let pubkey = secret
                .public_key()
                .to_encoded_point(false)
                .as_bytes()
                .to_vec();
            return (SigningKey::from(secret), pubkey);
        }
    }
    unreachable!("HKDF P-256 key derivation")
}

fn canonical_hello_payload(
    nonce: &str,
    executor_backend_id: &str,
    owner_backend_id: &str,
    timestamp: u64,
) -> Vec<u8> {
    let mut buf = Vec::with_capacity(160);
    buf.extend_from_slice(b"tap-code-pool-reverse-v1\0");
    buf.extend_from_slice(nonce.as_bytes());
    buf.push(0);
    buf.extend_from_slice(executor_backend_id.as_bytes());
    buf.push(0);
    buf.extend_from_slice(owner_backend_id.as_bytes());
    buf.push(0);
    buf.extend_from_slice(&timestamp.to_be_bytes());
    buf
}

#[derive(Clone, Debug)]
enum OutboundState {
    Connecting,
    Ready { catalog_gen: u64 },
    Failed(PoolError),
}

struct OutboundHandle {
    catalog_tx: watch::Sender<u64>,
    ready_rx: watch::Receiver<OutboundState>,
    stop_tx: watch::Sender<bool>,
    push_empty_tx: watch::Sender<bool>,
}

struct InboundInfo {
    owner_name: String,
    device_id: String,
    shares: Vec<Available>,
}

pub(super) struct InboundOwnerSession {
    conn_id: u64,
    #[allow(dead_code)]
    pub(super) owner_backend_id: String,
    info: Mutex<InboundInfo>,
    ws_tx: mpsc::Sender<Vec<u8>>,
    next_rpc_id: AtomicU64,
    pending_rpcs: Mutex<HashMap<u64, oneshot::Sender<Result<RpcData, WireError>>>>,
    next_stream_id: AtomicU32,
    streams: Arc<Mutex<HashMap<u32, mpsc::Sender<StreamEvent>>>>,
    abort_tx: watch::Sender<bool>,
}

impl InboundOwnerSession {
    pub(super) fn owner_name(&self) -> String {
        self.info.lock().unwrap().owner_name.clone()
    }

    pub(super) fn device_id(&self) -> String {
        self.info.lock().unwrap().device_id.clone()
    }

    pub(super) fn find_share(&self, folder_id: &str) -> Option<Available> {
        self.info
            .lock()
            .unwrap()
            .shares
            .iter()
            .find(|s| s.id == folder_id)
            .cloned()
    }

    fn allocate_stream_id(&self) -> u32 {
        loop {
            let id = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
            if id != 0 {
                return id;
            }
        }
    }
}

pub struct ReverseHub {
    next_conn_id: AtomicU64,
    inbound: Mutex<HashMap<String, Arc<InboundOwnerSession>>>,
    outbound: Mutex<HashMap<String, OutboundHandle>>,
    catalog_gen: AtomicU64,
    pending_revocations: Mutex<HashMap<String, Instant>>,
    requested_servers: Mutex<HashMap<String, Instant>>,
    wake: Notify,
    supervisor_started: AtomicBool,
    execute_locks: Mutex<HashMap<String, Weak<AsyncMutex<()>>>>,
}

impl Default for ReverseHub {
    fn default() -> Self {
        Self {
            next_conn_id: AtomicU64::new(1),
            inbound: Mutex::default(),
            outbound: Mutex::default(),
            catalog_gen: AtomicU64::new(1),
            pending_revocations: Mutex::default(),
            requested_servers: Mutex::default(),
            wake: Notify::new(),
            supervisor_started: AtomicBool::new(false),
            execute_locks: Mutex::default(),
        }
    }
}

impl ReverseHub {
    pub(super) async fn execute_lock(&self, key: &str) -> tokio::sync::OwnedMutexGuard<()> {
        let gate = {
            let mut map = self.execute_locks.lock().unwrap();
            map.retain(|_, weak| weak.strong_count() > 0);
            if let Some(existing) = map.get(key).and_then(Weak::upgrade) {
                existing
            } else {
                let mutex = Arc::new(AsyncMutex::new(()));
                map.insert(key.to_string(), Arc::downgrade(&mutex));
                mutex
            }
        };
        gate.lock_owned().await
    }
}

/// 喚醒出站反向通道監督器（新增／重連／斷開／移除伺服器時呼叫）。
pub(crate) fn notify(state: &AppState) {
    state.pool_reverse.wake.notify_waiters();
}

/// 共享清單、狀態、世代或授權變更時呼叫：推進目錄世代並即時推送給所有已連線的執行端 `B`。
pub(crate) fn notify_catalog(state: &AppState, revoked_backend: Option<&str>) {
    let next_gen = state
        .pool_reverse
        .catalog_gen
        .fetch_add(1, Ordering::AcqRel)
        .wrapping_add(1);
    if let Some(bid) = revoked_backend {
        state
            .pool_reverse
            .pending_revocations
            .lock()
            .unwrap()
            .insert(bid.to_string(), Instant::now() + Duration::from_secs(30));
    }
    {
        let outbound = state.pool_reverse.outbound.lock().unwrap();
        for handle in outbound.values() {
            let _ = handle.catalog_tx.send(next_gen);
        }
    }
    state.pool_reverse.wake.notify_waiters();
}

#[cfg(test)]
pub(super) fn catalog_generation(state: &AppState) -> u64 {
    state.pool_reverse.catalog_gen.load(Ordering::Acquire)
}

/// 移除伺服器前，向尚在線的反向通道推送空目錄並關閉通道，讓遠端副本立即反映已撤銷。
pub(crate) async fn server_removed(state: &AppState, server_id: &str, backend_id: Option<&str>) {
    if let Some(bid) = backend_id {
        state
            .pool_reverse
            .pending_revocations
            .lock()
            .unwrap()
            .remove(bid);
    }
    let handle = state
        .pool_reverse
        .outbound
        .lock()
        .unwrap()
        .remove(server_id);
    if let Some(mut handle) = handle {
        let _ = handle.push_empty_tx.send(true);
        let target_gen = state
            .pool_reverse
            .catalog_gen
            .fetch_add(1, Ordering::AcqRel)
            .wrapping_add(1);
        let _ = handle.catalog_tx.send(target_gen);
        let _ = timeout(Duration::from_secs(2), async {
            loop {
                if let OutboundState::Ready { catalog_gen } = &*handle.ready_rx.borrow_and_update()
                {
                    if *catalog_gen >= target_gen {
                        break;
                    }
                }
                if handle.ready_rx.changed().await.is_err() {
                    break;
                }
            }
        })
        .await;
        let _ = handle.stop_tx.send(true);
    }
    state.pool_reverse.wake.notify_waiters();
}

struct StreamDropGuard {
    stream_id: u32,
    streams: Arc<Mutex<HashMap<u32, mpsc::Sender<StreamEvent>>>>,
    ws_tx: mpsc::Sender<Vec<u8>>,
    closed: Arc<AtomicBool>,
}

impl Drop for StreamDropGuard {
    fn drop(&mut self) {
        self.streams.lock().unwrap().remove(&self.stream_id);
        if !self.closed.swap(true, Ordering::AcqRel) {
            let _ = self.ws_tx.try_send(encode_stream_close(self.stream_id));
        }
    }
}

struct MuxStreamReader {
    rx: mpsc::Receiver<StreamEvent>,
    _guard: StreamDropGuard,
}

impl FrameRead for MuxStreamReader {
    async fn recv(&mut self) -> io::Result<Option<Frame>> {
        match self.rx.recv().await {
            Some(StreamEvent::Frame(bytes)) => Frame::decode(&bytes)
                .map(Some)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "传输协议出错，已中止")),
            Some(StreamEvent::Closed) | None => Ok(None),
        }
    }
}

struct MuxStreamWriter {
    stream_id: u32,
    ws_tx: mpsc::Sender<Vec<u8>>,
    closed: Arc<AtomicBool>,
}

impl FrameWrite for MuxStreamWriter {
    async fn send(&mut self, frame: Frame) -> io::Result<()> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::ConnectionAborted,
                "共享流已关闭",
            ));
        }
        let msg = encode_stream_frame(self.stream_id, &frame.encode());
        timeout(Duration::from_secs(10), self.ws_tx.send(msg))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::ConnectionAborted, "共享连接已关闭"))?
            .map_err(|_| io::Error::new(io::ErrorKind::ConnectionAborted, "共享连接已关闭"))
    }

    async fn finish(&mut self) -> io::Result<()> {
        if !self.closed.swap(true, Ordering::AcqRel) {
            let _ = timeout(
                Duration::from_secs(5),
                self.ws_tx.send(encode_stream_close(self.stream_id)),
            )
            .await;
        }
        Ok(())
    }
}

pub(super) struct ReverseStreamTx {
    stream_id: u32,
    ws_tx: mpsc::Sender<Vec<u8>>,
    closed: Arc<AtomicBool>,
}

pub(super) struct ReverseStreamRx {
    rx: mpsc::Receiver<StreamEvent>,
    _guard: StreamDropGuard,
}

impl ReverseStreamTx {
    pub(super) async fn send_frame(&self, frame_bytes: Vec<u8>) -> Result<(), ()> {
        if self.closed.load(Ordering::Acquire) {
            return Err(());
        }
        self.ws_tx
            .send(encode_stream_frame(self.stream_id, &frame_bytes))
            .await
            .map_err(|_| ())
    }

    pub(super) async fn close_stream(&self) {
        if !self.closed.swap(true, Ordering::AcqRel) {
            let _ = timeout(
                frame::CLOSE_TIMEOUT,
                self.ws_tx.send(encode_stream_close(self.stream_id)),
            )
            .await;
        }
    }
}

impl ReverseStreamRx {
    pub(super) async fn recv_frame(&mut self) -> Option<Vec<u8>> {
        match self.rx.recv().await {
            Some(StreamEvent::Frame(bytes)) => Some(bytes),
            Some(StreamEvent::Closed) | None => None,
        }
    }

    pub(super) async fn drain_close(&mut self) {
        let _ = timeout(frame::CLOSE_TIMEOUT, async {
            while let Some(event) = self.rx.recv().await {
                if matches!(event, StreamEvent::Closed) {
                    break;
                }
            }
        })
        .await;
    }
}

pub(super) async fn open_git_stream(
    session: &Arc<InboundOwnerSession>,
) -> Result<(ReverseStreamTx, ReverseStreamRx), PoolError> {
    let stream_id = session.allocate_stream_id();
    let (tx, rx) = mpsc::channel(64);
    {
        let mut streams = session.streams.lock().unwrap();
        if streams.len() >= MAX_ACTIVE_STREAMS {
            return Err(PoolError::busy());
        }
        streams.insert(stream_id, tx);
    }
    let closed = Arc::new(AtomicBool::new(false));
    let guard = StreamDropGuard {
        stream_id,
        streams: Arc::clone(&session.streams),
        ws_tx: session.ws_tx.clone(),
        closed: Arc::clone(&closed),
    };
    Ok((
        ReverseStreamTx {
            stream_id,
            ws_tx: session.ws_tx.clone(),
            closed,
        },
        ReverseStreamRx { rx, _guard: guard },
    ))
}

async fn call_rpc(session: &Arc<InboundOwnerSession>, call: RpcCall) -> Result<RpcData, PoolError> {
    let id = session.next_rpc_id.fetch_add(1, Ordering::Relaxed);
    let (tx, rx) = oneshot::channel();
    session.pending_rpcs.lock().unwrap().insert(id, tx);
    let packet = ControlPacket::RpcRequest { id, call };
    if session.ws_tx.send(encode_control(&packet)).await.is_err() {
        session.pending_rpcs.lock().unwrap().remove(&id);
        return Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("无法连接「{}」：来源内核连接已中断", session.owner_name()),
        ));
    }
    match timeout(RPC_TIMEOUT, rx).await {
        Ok(Ok(Ok(data))) => Ok(data),
        Ok(Ok(Err(wire))) => Err(wire.into_pool()),
        Ok(Err(_)) => Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("无法连接「{}」：来源内核连接已断开", session.owner_name()),
        )),
        Err(_) => {
            session.pending_rpcs.lock().unwrap().remove(&id);
            Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("无法连接「{}」：请求超时", session.owner_name()),
            ))
        }
    }
}

pub(super) async fn rpc_available(
    session: &Arc<InboundOwnerSession>,
) -> Result<Vec<Available>, PoolError> {
    match call_rpc(session, RpcCall::Available).await? {
        RpcData::Available { shares } => {
            session.info.lock().unwrap().shares = shares.clone();
            Ok(shares)
        }
        _ => Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            "反向通道返回类型不匹配",
        )),
    }
}

#[cfg(any(unix, windows))]
pub(super) async fn rpc_probe(
    session: &Arc<InboundOwnerSession>,
    folder: &str,
) -> Result<super::proxy::Probe, PoolError> {
    match call_rpc(
        session,
        RpcCall::Probe {
            branches: true,
            folder: folder.to_string(),
        },
    )
    .await?
    {
        RpcData::Probe {
            head,
            changed,
            source,
            branches,
        } => Ok(super::proxy::Probe::Known {
            head,
            changed,
            source,
            branches,
        }),
        _ => Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            "反向通道返回类型不匹配",
        )),
    }
}

#[cfg(any(unix, windows))]
pub(super) async fn rpc_push_status(
    session: &Arc<InboundOwnerSession>,
    folder: &str,
    stream: &str,
) -> Result<super::pushes::RemoteResult, PoolError> {
    match call_rpc(
        session,
        RpcCall::PushStatus {
            folder: folder.to_string(),
            stream: Some(stream.to_string()),
            commit: None,
        },
    )
    .await?
    {
        RpcData::PushStatus { value } => serde_json::from_value(value)
            .map_err(|_| PoolError::internal("无法解析来源内核返回的推送结果")),
        _ => Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            "反向通道返回类型不匹配",
        )),
    }
}

pub(super) fn resolve_owner(state: &AppState, id: &str) -> Option<Arc<InboundOwnerSession>> {
    {
        let inbound = state.pool_reverse.inbound.lock().unwrap();
        if let Some(session) = inbound.get(id) {
            return Some(Arc::clone(session));
        }
    }
    let (server, _) = servers::pool_server(state, id)?;
    if server.disconnected {
        return None;
    }
    let bid = server.backend_id?;
    state
        .pool_reverse
        .inbound
        .lock()
        .unwrap()
        .get(&bid)
        .cloned()
}

pub(super) fn owner_session(
    state: &AppState,
    owner_backend_id: &str,
) -> Option<Arc<InboundOwnerSession>> {
    state
        .pool_reverse
        .inbound
        .lock()
        .unwrap()
        .get(owner_backend_id)
        .cloned()
}

pub(super) fn is_folder_granted_by_connected_owner(
    state: &AppState,
    owner_backend_id: &str,
    folder_id: &str,
) -> Option<bool> {
    let session = owner_session(state, owner_backend_id)?;
    Some(session.find_share(folder_id).is_some())
}

pub(super) fn verify_owner_device(
    store: &Store,
    owner_backend_id: &str,
    device_id: &str,
) -> Result<String, PoolError> {
    let conn = store.0.lock().unwrap();
    let row: Option<(String, String)> = conn
        .query_row(
            "SELECT device_id, name FROM pool_owners WHERE owner_backend_id = ?1",
            [owner_backend_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(PoolError::internal)?;
    let Some((stored_device, owner_name)) = row else {
        return Err(PoolError::new(
            StatusCode::FORBIDDEN,
            "not_shared",
            "来源内核尚未建立反向通道连接",
        ));
    };
    if stored_device != device_id {
        return Err(PoolError::unauthorized());
    }
    Ok(owner_name)
}

pub(super) fn offline_owner_name(state: &AppState, id: &str) -> Option<String> {
    if servers::pool_server(state, id).is_some() {
        return None;
    }
    let conn = state.store.0.lock().unwrap();
    if let Ok(Some(name)) = conn
        .query_row(
            "SELECT name FROM pool_owners WHERE owner_backend_id = ?1",
            [id],
            |r| r.get::<_, String>(0),
        )
        .optional()
    {
        return Some(if name.trim().is_empty() {
            "来源内核".to_string()
        } else {
            name
        });
    }
    if let Ok(Some(name)) = conn
        .query_row(
            "SELECT source_name FROM pool_replicas WHERE (server_id = ?1 OR source_backend = ?1) LIMIT 1",
            [id],
            |r| r.get::<_, String>(0),
        )
        .optional()
    {
        return Some(if name.trim().is_empty() {
            "来源内核".to_string()
        } else {
            name
        });
    }
    None
}

pub(super) fn list_owners(state: &AppState) -> Vec<(String, String, bool)> {
    let rows: Vec<(String, String)> = {
        let conn = state.store.0.lock().unwrap();
        let Ok(mut stmt) = conn.prepare(
            "SELECT owner_backend_id, name FROM pool_owners ORDER BY name, owner_backend_id",
        ) else {
            return Vec::new();
        };
        let Ok(mapped) = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?))) else {
            return Vec::new();
        };
        mapped.flatten().collect()
    };
    let inbound = state.pool_reverse.inbound.lock().unwrap();
    rows.into_iter()
        .map(|(id, name)| {
            let connected = inbound.contains_key(&id);
            (id, name, connected)
        })
        .collect()
}

// ============================================================================
// B 端：接收 A -> B 反向多路復用連線
// ============================================================================

pub(super) fn upgrade(
    state: Arc<AppState>,
    credential: Credential,
    ws: WebSocketUpgrade,
) -> Result<Response, PoolError> {
    let permit = Arc::clone(&state.pool_handshakes)
        .try_acquire_owned()
        .map_err(|_| PoolError::busy())?;
    Ok(ws
        .max_message_size(MAX_MUX_MESSAGE)
        .max_frame_size(MAX_MUX_MESSAGE)
        .on_upgrade(move |socket| run_inbound(socket, state, credential, permit))
        .into_response())
}

async fn run_inbound(
    mut socket: WebSocket,
    state: Arc<AppState>,
    credential: Credential,
    permit: tokio::sync::OwnedSemaphorePermit,
) {
    let Ok(executor_backend_id) = state.store.backend_id() else {
        return;
    };
    let mut nonce_bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut nonce_bytes);
    let nonce = hex(&nonce_bytes);
    let challenge = ControlPacket::Challenge {
        v: PROTOCOL_VERSION,
        nonce: nonce.clone(),
        executor_backend_id: executor_backend_id.clone(),
    };
    if timeout(
        HANDSHAKE_TIMEOUT,
        socket.send(AxumMessage::Binary(encode_control(&challenge).into())),
    )
    .await
    .is_err()
    {
        return;
    }

    let hello_msg = match timeout(HANDSHAKE_TIMEOUT, async {
        loop {
            match socket.recv().await {
                Some(Ok(AxumMessage::Binary(bytes))) => break Some(bytes),
                Some(Ok(AxumMessage::Ping(_) | AxumMessage::Pong(_))) => continue,
                _ => break None,
            }
        }
    })
    .await
    {
        Ok(Some(bytes)) => bytes,
        _ => return,
    };

    if hello_msg.len() < 5
        || u32::from_be_bytes([hello_msg[0], hello_msg[1], hello_msg[2], hello_msg[3]]) != 0
    {
        return;
    }
    let Ok(ControlPacket::Hello {
        branches: _,
        v,
        owner_backend_id,
        owner_name,
        owner_version,
        public_key,
        timestamp,
        signature,
        shares,
    }) = decode_control(&hello_msg[4..])
    else {
        return;
    };

    async fn reject_and_close(mut ws: WebSocket, code: &str, message: &str) {
        let pkt = ControlPacket::Rejected {
            code: code.to_string(),
            message: message.to_string(),
        };
        let _ = timeout(
            Duration::from_secs(3),
            ws.send(AxumMessage::Binary(encode_control(&pkt).into())),
        )
        .await;
        let _ = timeout(Duration::from_secs(2), ws.send(AxumMessage::Close(None))).await;
    }

    if v != PROTOCOL_VERSION {
        reject_and_close(socket, "unsupported_version", "反向通道协议版本不兼容").await;
        return;
    }
    let clean_name = owner_name.trim().to_string();
    let clean_ver = owner_version.trim().to_string();
    if !frame::valid_id(&owner_backend_id)
        || owner_backend_id == executor_backend_id
        || clean_name.is_empty()
        || clean_name.chars().count() > 120
        || clean_ver.len() > 100
        || clean_name
            .chars()
            .chain(clean_ver.chars())
            .any(char::is_control)
    {
        reject_and_close(socket, "invalid_request", "来源内核身份信息有误").await;
        return;
    }
    if !state.store.credential_exists(&credential.id) {
        reject_and_close(socket, "unauthorized", "访问凭据无效或已被撤销").await;
        return;
    }

    let Ok(pubkey_bytes) = crate::webpush::decode(&public_key) else {
        reject_and_close(socket, "invalid_request", "来源内核公钥格式有误").await;
        return;
    };
    if !crate::webpush::valid_public_key(&pubkey_bytes) {
        reject_and_close(socket, "invalid_request", "来源内核公钥无效").await;
        return;
    }
    let Ok(verifying_key) = VerifyingKey::from_sec1_bytes(&pubkey_bytes) else {
        reject_and_close(socket, "invalid_request", "来源内核公钥无效").await;
        return;
    };
    let Ok(sig_bytes) = crate::webpush::decode(&signature) else {
        reject_and_close(socket, "invalid_request", "来源内核签名格式有误").await;
        return;
    };
    let Ok(sig) = Signature::from_slice(&sig_bytes) else {
        reject_and_close(socket, "invalid_request", "来源内核签名无效").await;
        return;
    };
    let signed_payload =
        canonical_hello_payload(&nonce, &executor_backend_id, &owner_backend_id, timestamp);
    if verifying_key.verify(&signed_payload, &sig).is_err() {
        reject_and_close(socket, "unauthorized", "来源内核身份签名校验未通过").await;
        return;
    }

    // TOFU 核對與寫入 `pool_owners`
    let tofu_result = {
        let mut conn = state.store.0.lock().unwrap();
        (|| -> Result<(), PoolError> {
            let tx = conn.transaction().map_err(PoolError::internal)?;
            let at = now();
            let existing_pk: Option<Vec<u8>> = tx
                .query_row(
                    "SELECT public_key FROM pool_owners WHERE owner_backend_id = ?1",
                    [&owner_backend_id],
                    |r| r.get(0),
                )
                .optional()
                .map_err(PoolError::internal)?;
            match existing_pk {
                Some(stored_pk) => {
                    if stored_pk != pubkey_bytes {
                        return Err(PoolError::new(
                            StatusCode::FORBIDDEN,
                            "owner_key_mismatch",
                            "来源内核身份密钥不匹配",
                        ));
                    }
                    tx.execute(
                        "UPDATE pool_owners SET device_id = ?2, name = ?3, version = ?4, seen_at = ?5 WHERE owner_backend_id = ?1",
                        params![owner_backend_id, credential.id, clean_name, clean_ver, at],
                    )
                    .map_err(PoolError::internal)?;
                }
                None => {
                    tx.execute(
                        "INSERT INTO pool_owners (owner_backend_id, public_key, device_id, name, version, registered_at, seen_at)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6)",
                        params![
                            owner_backend_id,
                            pubkey_bytes,
                            credential.id,
                            clean_name,
                            clean_ver,
                            at
                        ],
                    )
                    .map_err(PoolError::internal)?;
                }
            }
            tx.commit().map_err(PoolError::internal)
        })()
    };

    if let Err(err) = tofu_result {
        reject_and_close(socket, err.code, &err.message).await;
        return;
    }

    drop(permit);
    // 立即在 B 端啟用本機 helper 與 `pool.sock`，並先完成 inbound 登記與目錄套用，再送出 Welcome，
    // 確保 A 收到 Welcome 後緊接著發出的 /pool/replicas/ensure 必然能讀到已就緒的反向會話。
    super::activate(&state);

    let (ws_tx, mut ws_rx) = mpsc::channel::<Vec<u8>>(128);
    let (abort_tx, mut abort_rx) = watch::channel(false);
    let conn_id = state
        .pool_reverse
        .next_conn_id
        .fetch_add(1, Ordering::Relaxed);
    let session = Arc::new(InboundOwnerSession {
        conn_id,
        owner_backend_id: owner_backend_id.clone(),
        info: Mutex::new(InboundInfo {
            owner_name: clean_name.clone(),
            device_id: credential.id.clone(),
            shares: shares.clone(),
        }),
        ws_tx: ws_tx.clone(),
        next_rpc_id: AtomicU64::new(1),
        pending_rpcs: Mutex::default(),
        next_stream_id: AtomicU32::new(1),
        streams: Arc::new(Mutex::default()),
        abort_tx,
    });

    if let Some(previous) = state
        .pool_reverse
        .inbound
        .lock()
        .unwrap()
        .insert(owner_backend_id.clone(), Arc::clone(&session))
    {
        let _ = previous.abort_tx.send(true);
    }

    #[cfg(any(unix, windows))]
    apply_catalog_on_b(
        Arc::clone(&state),
        owner_backend_id.clone(),
        clean_name.clone(),
        credential.id.clone(),
        shares,
    );

    let welcome = ControlPacket::Welcome {
        branches: true,
        v: PROTOCOL_VERSION,
    };
    if timeout(
        HANDSHAKE_TIMEOUT,
        socket.send(AxumMessage::Binary(encode_control(&welcome).into())),
    )
    .await
    .map_or(true, |r| r.is_err())
    {
        let mut inbound = state.pool_reverse.inbound.lock().unwrap();
        if inbound
            .get(&owner_backend_id)
            .is_some_and(|cur| cur.conn_id == conn_id)
        {
            inbound.remove(&owner_backend_id);
        }
        return;
    }

    let (mut ws_sink, mut ws_stream) = socket.split();

    let writer_task = tokio::spawn(async move {
        let mut ping = tokio::time::interval_at(Instant::now() + PING_INTERVAL, PING_INTERVAL);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                biased;
                msg = ws_rx.recv() => match msg {
                    Some(bytes) => {
                        if timeout(Duration::from_secs(10), ws_sink.send(AxumMessage::Binary(bytes.into())))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    None => break,
                },
                _ = ping.tick() => {
                    if timeout(Duration::from_secs(5), ws_sink.send(AxumMessage::Ping(Default::default())))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
        let _ = timeout(
            Duration::from_secs(2),
            ws_sink.send(AxumMessage::Close(None)),
        )
        .await;
    });

    let mut shutdown = state.shutdown.subscribe();
    let mut cred_check = tokio::time::interval(Duration::from_secs(2));
    cred_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut last_seen = Instant::now();
    let mut dead_check = tokio::time::interval(Duration::from_secs(10));
    dead_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            biased;
            _ = async { let _ = shutdown.wait_for(|v| *v).await; } => break,
            _ = async { let _ = abort_rx.wait_for(|v| *v).await; } => break,
            _ = cred_check.tick() => {
                if !state.store.credential_exists(&credential.id) {
                    break;
                }
            }
            _ = dead_check.tick() => {
                if last_seen.elapsed() >= DEAD_TIMEOUT {
                    break;
                }
            }
            incoming = ws_stream.next() => {
                let Some(Ok(msg)) = incoming else {
                    break;
                };
                last_seen = Instant::now();
                match msg {
                    AxumMessage::Binary(bytes) => {
                        if bytes.len() < 5 {
                            break;
                        }
                        let stream_id = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
                        if stream_id == 0 {
                            let Ok(packet) = decode_control(&bytes[4..]) else {
                                break;
                            };
                            match packet {
                                ControlPacket::Catalog { shares } => {
                                    session.info.lock().unwrap().shares = shares.clone();
                                    let _ = state.store.0.lock().unwrap().execute(
                                        "UPDATE pool_owners SET seen_at = ?2 WHERE owner_backend_id = ?1",
                                        params![owner_backend_id, now()],
                                    );
                                    #[cfg(any(unix, windows))]
                                    apply_catalog_on_b(
                                        Arc::clone(&state),
                                        owner_backend_id.clone(),
                                        session.owner_name(),
                                        credential.id.clone(),
                                        shares,
                                    );
                                }
                                ControlPacket::RpcResponse { id, result } => {
                                    let waiter = session.pending_rpcs.lock().unwrap().remove(&id);
                                    if let Some(waiter) = waiter {
                                        let _ = waiter.send(result);
                                    }
                                }
                                ControlPacket::Ping { at } => {
                                    let _ = ws_tx.try_send(encode_control(&ControlPacket::Pong { at }));
                                }
                                ControlPacket::Pong { .. } => {}
                                _ => {}
                            }
                        } else {
                            let op = bytes[4];
                            let payload = &bytes[5..];
                            let sender = if op == OP_CLOSE {
                                session.streams.lock().unwrap().remove(&stream_id)
                            } else {
                                session.streams.lock().unwrap().get(&stream_id).cloned()
                            };
                            if let Some(sender) = sender {
                                let ev = match op {
                                    OP_FRAME => StreamEvent::Frame(payload.to_vec()),
                                    OP_CLOSE => StreamEvent::Closed,
                                    _ => continue,
                                };
                                let _ = sender.send(ev).await;
                            }
                        }
                    }
                    AxumMessage::Ping(_) | AxumMessage::Pong(_) => {}
                    AxumMessage::Close(_) => break,
                    AxumMessage::Text(_) => break,
                }
            }
        }
    }

    drop(ws_tx);
    writer_task.abort();
    {
        let mut streams = session.streams.lock().unwrap();
        for (_, tx) in streams.drain() {
            let _ = tx.try_send(StreamEvent::Closed);
        }
    }
    session.pending_rpcs.lock().unwrap().clear();

    let still_current = {
        let mut inbound = state.pool_reverse.inbound.lock().unwrap();
        if inbound
            .get(&owner_backend_id)
            .is_some_and(|cur| cur.conn_id == conn_id)
        {
            inbound.remove(&owner_backend_id);
            true
        } else {
            false
        }
    };

    #[cfg(any(unix, windows))]
    if still_current {
        let name = session.owner_name();
        tokio::spawn(async move {
            super::replicas::on_reverse_owner_disconnected(&state, &owner_backend_id, &name).await;
        });
    }
}

#[cfg(any(unix, windows))]
fn apply_catalog_on_b(
    state: Arc<AppState>,
    owner_backend_id: String,
    owner_name: String,
    device_id: String,
    shares: Vec<Available>,
) {
    tokio::spawn(async move {
        super::replicas::reconcile_reverse_catalog(
            &state,
            &owner_backend_id,
            &owner_name,
            &device_id,
            &shares,
        )
        .await;
    });
}

// ============================================================================
// A 端：出站反向通道監督器與多路復用連線
// ============================================================================

pub(super) fn spawn_supervisor(state: Arc<AppState>) {
    if !super::enabled() {
        return;
    }
    if state
        .pool_reverse
        .supervisor_started
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_ok()
    {
        tokio::spawn(supervisor_loop(state));
    }
}

fn granted_backends(store: &Store) -> HashSet<String> {
    let conn = store.0.lock().unwrap();
    let Ok(mut stmt) = conn.prepare("SELECT DISTINCT backend_id FROM pool_grants") else {
        return HashSet::new();
    };
    let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0)) else {
        return HashSet::new();
    };
    rows.flatten().collect()
}

fn server_needs_tunnel(
    state: &AppState,
    server: &Server,
    granted: &HashSet<String>,
    now_inst: Instant,
) -> bool {
    if server.disconnected {
        return false;
    }
    let requested = {
        let mut req = state.pool_reverse.requested_servers.lock().unwrap();
        req.retain(|_, until| *until > now_inst);
        req.contains_key(&server.id)
    };
    if requested {
        return true;
    }
    if let Some(ref bid) = server.backend_id {
        if granted.contains(bid) {
            return true;
        }
        let mut rev = state.pool_reverse.pending_revocations.lock().unwrap();
        rev.retain(|_, until| *until > now_inst);
        if rev.contains_key(bid) {
            return true;
        }
    }
    false
}

async fn supervisor_loop(state: Arc<AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    let mut server_changes = state.servers.subscribe();
    let mut sweep = tokio::time::interval(Duration::from_secs(10));
    sweep.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        sync_outbound_workers(&state);
        tokio::select! {
            biased;
            _ = async { let _ = shutdown.wait_for(|v| *v).await; } => break,
            _ = state.pool_reverse.wake.notified() => {}
            _ = server_changes.changed() => {}
            _ = sweep.tick() => {}
        }
    }

    let handles: Vec<OutboundHandle> = state
        .pool_reverse
        .outbound
        .lock()
        .unwrap()
        .drain()
        .map(|(_, h)| h)
        .collect();
    for handle in handles {
        let _ = handle.stop_tx.send(true);
    }
}

fn sync_outbound_workers(state: &Arc<AppState>) {
    if !super::enabled() {
        return;
    }
    let servers = servers::pool_all_stored(state);
    let granted = granted_backends(&state.store);
    let now_inst = Instant::now();

    let mut wanted: HashSet<String> = HashSet::new();
    for server in &servers {
        if server_needs_tunnel(state, server, &granted, now_inst) {
            wanted.insert(server.id.clone());
        }
    }

    let mut outbound = state.pool_reverse.outbound.lock().unwrap();
    outbound.retain(|server_id, handle| {
        if wanted.contains(server_id) && !handle.stop_tx.is_closed() {
            true
        } else {
            let _ = handle.stop_tx.send(true);
            false
        }
    });

    let current_gen = state.pool_reverse.catalog_gen.load(Ordering::Acquire);
    for server_id in wanted {
        if outbound.contains_key(&server_id) {
            continue;
        }
        let (catalog_tx, catalog_rx) = watch::channel(current_gen);
        let (ready_tx, ready_rx) = watch::channel(OutboundState::Connecting);
        let (stop_tx, stop_rx) = watch::channel(false);
        let (push_empty_tx, push_empty_rx) = watch::channel(false);
        outbound.insert(
            server_id.clone(),
            OutboundHandle {
                catalog_tx,
                ready_rx,
                stop_tx,
                push_empty_tx,
            },
        );
        tokio::spawn(run_outbound_worker(
            Arc::clone(state),
            server_id,
            catalog_rx,
            ready_tx,
            stop_rx,
            push_empty_rx,
        ));
    }
}

/// 確保 `A -> B` 反向通道已建立且最新授權目錄已送達 `B`。
pub(super) async fn ensure_connected(
    state: &Arc<AppState>,
    server_id: &str,
    limit: Duration,
) -> Result<(), PoolError> {
    spawn_supervisor(Arc::clone(state));
    let (server, _) = servers::pool_server(state, server_id).ok_or_else(|| {
        PoolError::new(
            StatusCode::NOT_FOUND,
            "server_unknown",
            "找不到所选远程服务器，请先在「设置 → 服务器」中添加",
        )
    })?;
    if server.disconnected {
        return Err(PoolError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_disconnected",
            format!(
                "已断开与「{}」的连接，请先在「设置 → 服务器」中连接",
                server.name
            ),
        ));
    }
    if server.device.is_none() {
        servers::device::ensure_device(state, server_id)
            .await
            .map_err(|failure| super::proxy::upgrade_error(&server, failure))?;
    }

    let target_gen = state.pool_reverse.catalog_gen.load(Ordering::Acquire);
    state.pool_reverse.requested_servers.lock().unwrap().insert(
        server_id.to_string(),
        Instant::now() + Duration::from_secs(60),
    );
    sync_outbound_workers(state);
    state.pool_reverse.wake.notify_waiters();

    let deadline = Instant::now() + limit;
    loop {
        let mut rx = {
            let outbound = state.pool_reverse.outbound.lock().unwrap();
            outbound.get(server_id).map(|h| h.ready_rx.clone())
        };
        let Some(ref mut ready_rx) = rx else {
            sync_outbound_workers(state);
            if Instant::now() >= deadline {
                return Err(PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!("连接「{}」的反向通道超时", server.name),
                ));
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let current = ready_rx.borrow_and_update().clone();
        match current {
            OutboundState::Ready { catalog_gen } if catalog_gen >= target_gen => return Ok(()),
            OutboundState::Failed(err) => return Err(err),
            _ => {}
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("连接「{}」的反向通道超时", server.name),
            ));
        }
        if timeout(remaining, ready_rx.changed()).await.is_err() {
            let final_state = ready_rx.borrow().clone();
            return match final_state {
                OutboundState::Ready { catalog_gen } if catalog_gen >= target_gen => Ok(()),
                OutboundState::Failed(err) => Err(err),
                _ => Err(PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!("连接「{}」的反向通道超时", server.name),
                )),
            };
        }
    }
}

async fn run_outbound_worker(
    state: Arc<AppState>,
    server_id: String,
    mut catalog_rx: watch::Receiver<u64>,
    ready_tx: watch::Sender<OutboundState>,
    mut stop_rx: watch::Receiver<bool>,
    mut push_empty_rx: watch::Receiver<bool>,
) {
    let mut shutdown = state.shutdown.subscribe();
    let mut server_changes = state.servers.subscribe();
    let mut attempt: usize = 0;

    loop {
        if *stop_rx.borrow() || *shutdown.borrow() {
            break;
        }
        let outcome = connect_and_serve_outbound(
            &state,
            &server_id,
            &mut catalog_rx,
            &ready_tx,
            &mut stop_rx,
            &mut push_empty_rx,
        )
        .await;

        match outcome {
            Ok(retired) => {
                attempt = 0;
                if retired {
                    break;
                }
            }
            Err(err) => {
                let _ = ready_tx.send(OutboundState::Failed(err));
            }
        }

        if *stop_rx.borrow() || *shutdown.borrow() {
            break;
        }
        let Some((server, _)) = servers::pool_server(&state, &server_id) else {
            break;
        };
        if server.disconnected {
            break;
        }
        let granted = granted_backends(&state.store);
        if !server_needs_tunnel(&state, &server, &granted, Instant::now()) {
            break;
        }

        let wait_secs = BACKOFF_STEPS_SECS[attempt.min(BACKOFF_STEPS_SECS.len() - 1)];
        attempt = attempt.saturating_add(1);
        tokio::select! {
            biased;
            _ = async { let _ = shutdown.wait_for(|v| *v).await; } => break,
            _ = async { let _ = stop_rx.wait_for(|v| *v).await; } => break,
            _ = state.pool_reverse.wake.notified() => {
                attempt = 0;
                let _ = ready_tx.send(OutboundState::Connecting);
            }
            _ = server_changes.changed() => {
                attempt = 0;
                let _ = ready_tx.send(OutboundState::Connecting);
            }
            _ = tokio::time::sleep(Duration::from_secs(wait_secs)) => {
                let _ = ready_tx.send(OutboundState::Connecting);
            }
        }
    }

    state
        .pool_reverse
        .outbound
        .lock()
        .unwrap()
        .remove(&server_id);
}

fn ws_reverse_url(server: &Server) -> Result<reqwest::Url, PoolError> {
    let mut url = reqwest::Url::parse(&format!("{}api/v1/pool/reverse-channel", server.url))
        .map_err(|_| {
            PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("「{}」的服务器地址有误", server.name),
            )
        })?;
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme).map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("「{}」的服务器地址有误", server.name),
        )
    })?;
    Ok(url)
}

async fn connect_and_serve_outbound(
    state: &Arc<AppState>,
    server_id: &str,
    catalog_rx: &mut watch::Receiver<u64>,
    ready_tx: &watch::Sender<OutboundState>,
    stop_rx: &mut watch::Receiver<bool>,
    push_empty_rx: &mut watch::Receiver<bool>,
) -> Result<bool, PoolError> {
    let (mut server, mut secret) = servers::pool_server(state, server_id).ok_or_else(|| {
        PoolError::new(
            StatusCode::NOT_FOUND,
            "server_unknown",
            "找不到所选远程服务器",
        )
    })?;
    if server.disconnected {
        return Err(PoolError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_disconnected",
            format!("已断开与「{}」的连接", server.name),
        ));
    }
    if server.device.is_none() {
        servers::device::ensure_device(state, server_id)
            .await
            .map_err(|failure| super::proxy::upgrade_error(&server, failure))?;
        (server, secret) = servers::pool_server(state, server_id).ok_or_else(|| {
            PoolError::new(
                StatusCode::NOT_FOUND,
                "server_unknown",
                "找不到所选远程服务器",
            )
        })?;
    }
    if server.backend_id.is_none() || server.kernel_pool_reverse.is_none() {
        servers::refresh_server_info(state, &server, &secret).await;
        if let Some(updated) = servers::pool_server(state, server_id) {
            server = updated.0;
            secret = updated.1;
        }
    }

    let url = ws_reverse_url(&server)?;
    let mut request = url.as_str().into_client_request().map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("「{}」的服务器地址有误", server.name),
        )
    })?;
    let mut bearer = HeaderValue::from_str(&format!("Bearer {secret}")).map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            "保存的访问凭据格式有误",
        )
    })?;
    bearer.set_sensitive(true);
    request.headers_mut().insert(header::AUTHORIZATION, bearer);
    request.headers_mut().insert(
        header::USER_AGENT,
        HeaderValue::from_str(&format!("Tap-Code/{}", crate::VERSION))
            .map_err(PoolError::internal)?,
    );

    let config = WebSocketConfig::default()
        .max_message_size(Some(MAX_MUX_MESSAGE))
        .max_frame_size(Some(MAX_MUX_MESSAGE));
    let mut socket = match timeout(
        HANDSHAKE_TIMEOUT,
        connect_async_with_config(request, Some(config), false),
    )
    .await
    {
        Ok(Ok((ws, _))) => ws,
        Ok(Err(WsError::Http(resp))) => {
            let status = resp.status();
            let code = resp
                .body()
                .as_deref()
                .and_then(|b| serde_json::from_slice::<Value>(b).ok())
                .and_then(|v| v["code"].as_str().map(str::to_string));
            return Err(match (status, code.as_deref()) {
                (StatusCode::UNAUTHORIZED, _) => PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unauthorized",
                    format!(
                        "服务器「{}」的登录已失效，请在设置的「服务器」中重新连接",
                        server.name
                    ),
                ),
                (StatusCode::NOT_FOUND, Some("disabled")) => PoolError::disabled(&server.name),
                (StatusCode::NOT_FOUND, _) => PoolError::new(
                    StatusCode::CONFLICT,
                    "unsupported_version",
                    format!(
                        "「{}」版本过旧，尚不支持反向核心池通道，请先升级该服务器",
                        server.name
                    ),
                ),
                (StatusCode::FORBIDDEN, Some("device_required")) => peers::device_required(),
                _ => PoolError::new(
                    StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!(
                        "无法建立到「{}」的反向通道（{}）",
                        server.name,
                        status.as_u16()
                    ),
                ),
            });
        }
        Ok(Err(_)) => {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("无法连接「{}」", server.name),
            ))
        }
        Err(_) => {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("连接「{}」超时", server.name),
            ))
        }
    };

    // 1. 接收 B 發來的 Challenge
    let challenge_bytes = match timeout(HANDSHAKE_TIMEOUT, async {
        loop {
            match socket.next().await {
                Some(Ok(TungMessage::Binary(bytes))) => break Some(bytes),
                Some(Ok(TungMessage::Ping(_) | TungMessage::Pong(_))) => continue,
                _ => break None,
            }
        }
    })
    .await
    {
        Ok(Some(bytes))
            if bytes.len() >= 5
                && u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) == 0 =>
        {
            bytes
        }
        _ => {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "protocol_error",
                format!("「{}」未返回有效的握手质询", server.name),
            ))
        }
    };
    let ControlPacket::Challenge {
        v,
        nonce,
        executor_backend_id,
    } = decode_control(&challenge_bytes[4..])?
    else {
        return Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "protocol_error",
            format!("「{}」返回的握手消息类型有误", server.name),
        ));
    };
    if v != PROTOCOL_VERSION || !frame::valid_id(&executor_backend_id) {
        return Err(PoolError::new(
            StatusCode::CONFLICT,
            "unsupported_version",
            format!("「{}」的反向通道协议版本不兼容", server.name),
        ));
    }
    if let Some(ref expected_bid) = server.backend_id {
        if expected_bid != &executor_backend_id {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "protocol_error",
                format!("「{}」的内核标识不匹配", server.name),
            ));
        }
    }

    // 2. 簽署並發送 Hello（攜帶目前世代的授權共享目錄）
    let owner_backend_id = state
        .store
        .backend_id()
        .map_err(|_| PoolError::internal("无法读取本机内核标识"))?;
    let (signing_key, pubkey_bytes) = owner_signing_key(&state.store);
    let timestamp = now();
    let payload =
        canonical_hello_payload(&nonce, &executor_backend_id, &owner_backend_id, timestamp);
    let sig: Signature = signing_key.sign(&payload);
    let hello_gen = *catalog_rx.borrow_and_update();
    let initial_shares = if *push_empty_rx.borrow() {
        Vec::new()
    } else {
        peers::available_for_backend(state, &executor_backend_id)?
    };
    let hello = ControlPacket::Hello {
        branches: true,
        v: PROTOCOL_VERSION,
        owner_backend_id,
        owner_name: super::local_name(state),
        owner_version: crate::VERSION.to_string(),
        public_key: crate::webpush::encode(&pubkey_bytes),
        timestamp,
        signature: crate::webpush::encode(&sig.to_bytes()),
        shares: initial_shares.clone(),
    };
    timeout(
        HANDSHAKE_TIMEOUT,
        socket.send(TungMessage::Binary(encode_control(&hello).into())),
    )
    .await
    .map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("向「{}」发送握手信息超时", server.name),
        )
    })?
    .map_err(|_| {
        PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            format!("向「{}」发送握手信息失败", server.name),
        )
    })?;

    // 3. 接收 Welcome 或 Rejected
    let reply_bytes = match timeout(HANDSHAKE_TIMEOUT, async {
        loop {
            match socket.next().await {
                Some(Ok(TungMessage::Binary(bytes))) => break Some(bytes),
                Some(Ok(TungMessage::Ping(_) | TungMessage::Pong(_))) => continue,
                _ => break None,
            }
        }
    })
    .await
    {
        Ok(Some(bytes))
            if bytes.len() >= 5
                && u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) == 0 =>
        {
            bytes
        }
        _ => {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                format!("「{}」未完成反向通道握手", server.name),
            ))
        }
    };
    let executor_branches = match decode_control(&reply_bytes[4..])? {
        ControlPacket::Welcome { branches, v } => {
            if v != PROTOCOL_VERSION {
                return Err(PoolError::new(
                    StatusCode::CONFLICT,
                    "unsupported_version",
                    format!("「{}」的反向通道协议版本不兼容", server.name),
                ));
            }
            branches
        }
        ControlPacket::Rejected { code, message } => {
            return Err(PoolError::from_code(&code, message));
        }
        _ => {
            return Err(PoolError::new(
                StatusCode::BAD_GATEWAY,
                "protocol_error",
                format!("「{}」返回的握手回应无效", server.name),
            ))
        }
    };

    if initial_shares.is_empty() {
        state
            .pool_reverse
            .pending_revocations
            .lock()
            .unwrap()
            .remove(&executor_backend_id);
    }
    let _ = ready_tx.send(OutboundState::Ready {
        catalog_gen: hello_gen,
    });

    let (mut ws_sink, mut ws_stream) = socket.split();
    let (ws_tx, mut ws_rx) = mpsc::channel::<Vec<u8>>(128);
    let streams: Arc<Mutex<HashMap<u32, mpsc::Sender<StreamEvent>>>> = Arc::new(Mutex::default());

    let writer_task = tokio::spawn(async move {
        let mut ping = tokio::time::interval_at(Instant::now() + PING_INTERVAL, PING_INTERVAL);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                biased;
                msg = ws_rx.recv() => match msg {
                    Some(bytes) => {
                        if timeout(Duration::from_secs(10), ws_sink.send(TungMessage::Binary(bytes.into())))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    None => break,
                },
                _ = ping.tick() => {
                    let pkt = ControlPacket::Ping { at: 0 };
                    if timeout(Duration::from_secs(5), ws_sink.send(TungMessage::Binary(encode_control(&pkt).into())))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
        let _ = timeout(
            Duration::from_secs(2),
            ws_sink.send(TungMessage::Close(None)),
        )
        .await;
    });

    let mut shutdown = state.shutdown.subscribe();
    let mut last_seen = Instant::now();
    let mut dead_check = tokio::time::interval(Duration::from_secs(10));
    dead_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut last_acked_gen = hello_gen;
    let mut pending_barrier_gen: Option<u64> = None;
    let mut retire_after_ack = initial_shares.is_empty()
        && !server_needs_tunnel(
            state,
            &server,
            &granted_backends(&state.store),
            Instant::now(),
        );

    let send_catalog_update =
        |target_gen: u64, force_empty: bool, ws_tx: &mpsc::Sender<Vec<u8>>| -> Result<bool, ()> {
            let shares = if force_empty {
                Vec::new()
            } else {
                peers::available_for_backend(state, &executor_backend_id).unwrap_or_default()
            };
            let is_empty = shares.is_empty();
            ws_tx
                .try_send(encode_control(&ControlPacket::Catalog { shares }))
                .map_err(|_| ())?;
            ws_tx
                .try_send(encode_control(&ControlPacket::Ping { at: target_gen }))
                .map_err(|_| ())?;
            Ok(is_empty)
        };

    // 若握手期間目錄又推進過，立即補推一次。
    let latest_gen = *catalog_rx.borrow_and_update();
    if latest_gen > last_acked_gen {
        if let Ok(is_empty) = send_catalog_update(latest_gen, *push_empty_rx.borrow(), &ws_tx) {
            pending_barrier_gen = Some(latest_gen);
            if is_empty {
                state
                    .pool_reverse
                    .pending_revocations
                    .lock()
                    .unwrap()
                    .remove(&executor_backend_id);
            }
        }
    }

    while !retire_after_ack {
        tokio::select! {
            biased;
            _ = async { let _ = shutdown.wait_for(|v| *v).await; } => break,
            _ = async { let _ = stop_rx.wait_for(|v| *v).await; } => break,
            _ = push_empty_rx.changed() => {
                let next_gen = *catalog_rx.borrow_and_update();
                if send_catalog_update(next_gen, *push_empty_rx.borrow(), &ws_tx).is_ok() {
                    pending_barrier_gen = Some(next_gen);
                }
            }
            changed = catalog_rx.changed() => {
                if changed.is_err() {
                    break;
                }
                let next_gen = *catalog_rx.borrow_and_update();
                let force_empty = *push_empty_rx.borrow();
                match send_catalog_update(next_gen, force_empty, &ws_tx) {
                    Ok(is_empty) => {
                        pending_barrier_gen = Some(next_gen);
                        if is_empty {
                            state
                                .pool_reverse
                                .pending_revocations
                                .lock()
                                .unwrap()
                                .remove(&executor_backend_id);
                        }
                    }
                    Err(()) => break,
                }
            }
            _ = dead_check.tick() => {
                if last_seen.elapsed() >= DEAD_TIMEOUT {
                    break;
                }
                if let Some((cur, _)) = servers::pool_server(state, server_id) {
                    if cur.disconnected {
                        retire_after_ack = true;
                        break;
                    }
                    if streams.lock().unwrap().is_empty()
                        && pending_barrier_gen.is_none()
                        && !server_needs_tunnel(state, &cur, &granted_backends(&state.store), Instant::now())
                    {
                        retire_after_ack = true;
                        break;
                    }
                } else {
                    retire_after_ack = true;
                    break;
                }
            }
            incoming = ws_stream.next() => {
                let Some(Ok(msg)) = incoming else {
                    break;
                };
                last_seen = Instant::now();
                match msg {
                    TungMessage::Binary(bytes) => {
                        if bytes.len() < 5 {
                            break;
                        }
                        let stream_id = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
                        if stream_id == 0 {
                            let Ok(packet) = decode_control(&bytes[4..]) else {
                                break;
                            };
                            match packet {
                                ControlPacket::RpcRequest { id, call } => {
                                    let state_cl = Arc::clone(state);
                                    let server_id_cl = server_id.to_string();
                                    let exec_bid = executor_backend_id.clone();
                                    let ws_tx_cl = ws_tx.clone();
                                    tokio::spawn(async move {
                                        let result = handle_rpc_on_a(
                                            &state_cl,
                                            &server_id_cl,
                                            &exec_bid,
                                            executor_branches,
                                            call,
                                        )
                                        .await;
                                        let resp = ControlPacket::RpcResponse { id, result };
                                        let _ = ws_tx_cl.send(encode_control(&resp)).await;
                                    });
                                }
                                ControlPacket::Ping { at } => {
                                    let _ = ws_tx.try_send(encode_control(&ControlPacket::Pong { at }));
                                }
                                ControlPacket::Pong { at } => {
                                    if at > last_acked_gen {
                                        last_acked_gen = at;
                                        if pending_barrier_gen.is_some_and(|g| at >= g) {
                                            pending_barrier_gen = None;
                                        }
                                        let _ = ready_tx.send(OutboundState::Ready {
                                            catalog_gen: last_acked_gen,
                                        });
                                        if *push_empty_rx.borrow() {
                                            retire_after_ack = true;
                                            break;
                                        }
                                        if let Some((cur, _)) = servers::pool_server(state, server_id) {
                                            if streams.lock().unwrap().is_empty()
                                                && !server_needs_tunnel(
                                                    state,
                                                    &cur,
                                                    &granted_backends(&state.store),
                                                    Instant::now(),
                                                )
                                            {
                                                retire_after_ack = true;
                                                break;
                                            }
                                        }
                                    }
                                }
                                _ => {}
                            }
                        } else {
                            let op = bytes[4];
                            let payload = &bytes[5..];
                            if op == OP_CLOSE {
                                let existing = streams.lock().unwrap().remove(&stream_id);
                                if let Some(tx) = existing {
                                    let _ = tx.send(StreamEvent::Closed).await;
                                }
                                continue;
                            }
                            if op != OP_FRAME {
                                continue;
                            }
                            let existing = streams.lock().unwrap().get(&stream_id).cloned();
                            if let Some(tx) = existing {
                                let _ = tx.send(StreamEvent::Frame(payload.to_vec())).await;
                            } else {
                                // B 開啟一條新的虛擬 Git 傳輸流
                                let permit = Arc::clone(&state.pool_handshakes).try_acquire_owned().ok();
                                let too_many = streams.lock().unwrap().len() >= MAX_ACTIVE_STREAMS;
                                let Some(permit) = permit.filter(|_| !too_many) else {
                                    let err = Frame::error("busy", "共享文件夹正忙，请稍后重试").encode();
                                    let _ = ws_tx.send(encode_stream_frame(stream_id, &err)).await;
                                    let _ = ws_tx.send(encode_stream_close(stream_id)).await;
                                    continue;
                                };
                                let (tx, rx) = mpsc::channel(64);
                                let _ = tx.try_send(StreamEvent::Frame(payload.to_vec()));
                                streams.lock().unwrap().insert(stream_id, tx);
                                let closed = Arc::new(AtomicBool::new(false));
                                let reader = MuxStreamReader {
                                    rx,
                                    _guard: StreamDropGuard {
                                        stream_id,
                                        streams: Arc::clone(&streams),
                                        ws_tx: ws_tx.clone(),
                                        closed: Arc::clone(&closed),
                                    },
                                };
                                let writer = MuxStreamWriter {
                                    stream_id,
                                    ws_tx: ws_tx.clone(),
                                    closed,
                                };
                                let auth = PeerAuth::ReverseServer {
                                    server_id: server_id.to_string(),
                                    backend: executor_backend_id.clone(),
                                    branches: executor_branches,
                                };
                                tokio::spawn(git::run_stream(
                                    reader,
                                    writer,
                                    Arc::clone(state),
                                    auth,
                                    permit,
                                ));
                            }
                        }
                    }
                    TungMessage::Ping(_) | TungMessage::Pong(_) => {}
                    TungMessage::Close(_) => break,
                    TungMessage::Text(_) | TungMessage::Frame(_) => break,
                }
            }
        }
    }

    drop(ws_tx);
    writer_task.abort();
    {
        let mut active = streams.lock().unwrap();
        for (_, tx) in active.drain() {
            let _ = tx.try_send(StreamEvent::Closed);
        }
    }
    Ok(retire_after_ack)
}

async fn handle_rpc_on_a(
    state: &Arc<AppState>,
    server_id: &str,
    executor_backend_id: &str,
    executor_branches: bool,
    call: RpcCall,
) -> Result<RpcData, WireError> {
    let run = || async {
        if !super::enabled() {
            return Err(PoolError::disabled(&super::local_name(state)));
        }
        if !super::a_available() {
            return Err(PoolError::unsupported_platform());
        }
        if state.pool_recovery_failed.load(Ordering::Acquire) {
            return Err(PoolError::conflict("blocked", "共享文件夹恢复未完成"));
        }
        let (server, _) =
            servers::pool_server(state, server_id).ok_or_else(PoolError::not_shared)?;
        if server.disconnected {
            return Err(PoolError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "server_disconnected",
                format!("已断开与「{}」的连接", server.name),
            ));
        }
        match call {
            RpcCall::Available => {
                let state = Arc::clone(state);
                let bid = executor_backend_id.to_string();
                let shares =
                    tokio::task::spawn_blocking(move || peers::observed_for_backend(&state, &bid))
                        .await
                        .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))??;
                Ok(RpcData::Available { shares })
            }
            RpcCall::Probe { branches, folder } => {
                #[cfg(any(unix, windows))]
                {
                    let state = Arc::clone(state);
                    let bid = executor_backend_id.to_string();
                    let server_name = server.name;
                    let client_branches = executor_branches && branches;
                    let probe = tokio::task::spawn_blocking(move || {
                        peers::authorize_grant(&state, &bid, &folder)?;
                        shares::probe(
                            &state,
                            &folder,
                            client_branches,
                            || {
                                let trimmed = server_name.trim();
                                if trimmed.is_empty() {
                                    bid.clone()
                                } else {
                                    trimmed.to_string()
                                }
                            },
                            Limits::from_env(),
                        )
                    })
                    .await
                    .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))??;
                    Ok(RpcData::Probe {
                        source: probe.source,
                        branches: probe.branches,
                        head: probe.head,
                        changed: probe.changed,
                    })
                }
                #[cfg(not(any(unix, windows)))]
                {
                    let _ = (branches, folder, executor_branches);
                    Err(PoolError::unsupported_platform())
                }
            }
            RpcCall::PushStatus {
                folder,
                stream,
                commit,
            } => {
                #[cfg(any(unix, windows))]
                {
                    let state = Arc::clone(state);
                    let bid = executor_backend_id.to_string();
                    let value = tokio::task::spawn_blocking(move || {
                        peers::authorize_grant(&state, &bid, &folder)?;
                        transactions::status(
                            &state,
                            &folder,
                            transactions::Status { stream, commit },
                        )
                    })
                    .await
                    .map_err(|e| PoolError::internal(format!("后台任务中断：{e}")))??;
                    Ok(RpcData::PushStatus { value })
                }
                #[cfg(not(any(unix, windows)))]
                {
                    let _ = (folder, stream, commit);
                    Err(PoolError::unsupported_platform())
                }
            }
        }
    };
    run().await.map_err(WireError::from_pool)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::pool::frame::SyncState;
    use crate::pool::shares::{create, CreateShareInput};

    fn run_git(cwd: &std::path::Path, home: &std::path::Path, args: &[&str]) {
        let mut cmd = crate::pool::shadow::isolated_git_cmd(None, home);
        cmd.current_dir(cwd)
            .args([
                "-c",
                "user.name=Rev Test",
                "-c",
                "user.email=rev@test.invalid",
            ])
            .args(args);
        let out = cmd.output().unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[tokio::test]
    async fn reverse_rpc_probe_reports_branch_change_and_paused_states() {
        let tmp_a = tempfile::tempdir().unwrap();
        let git_home = tmp_a.path().join("git-home");
        std::fs::create_dir_all(&git_home).unwrap();
        let state_a = AppState::for_test(tmp_a.path());
        let b_bid = "backend-b-rev-test";
        let server_id = "srv-b-1";

        // 在 A 寫入一台在線的遠端伺服器 B，讓 handle_rpc_on_a 通過伺服器核對。
        let srv_json = serde_json::json!({
            "id": server_id,
            "name": "B",
            "url": "http://127.0.0.1:9/",
            "backendId": b_bid,
            "createdAt": 1
        })
        .to_string();
        state_a
            .store
            .put_server(server_id, &srv_json, "tok")
            .unwrap();

        let repo = tmp_a.path().join("rev-repo");
        std::fs::create_dir_all(&repo).unwrap();
        run_git(&repo, &git_home, &["init", "-q", "-b", "feature-a"]);
        std::fs::write(repo.join("a.txt"), "hello\n").unwrap();
        run_git(&repo, &git_home, &["add", "a.txt"]);
        run_git(&repo, &git_home, &["commit", "-qm", "c1"]);

        let created = create(
            &state_a,
            CreateShareInput {
                path: repo.to_string_lossy().into_owned(),
                name: Some("反向測試".into()),
                excludes: vec![],
                use_gitignore: true,
                peers: vec![b_bid.into()],
            },
            Limits::default(),
        )
        .unwrap();
        let tip_a = created.head.clone().unwrap();

        let (ws_tx, mut ws_rx) = mpsc::channel::<Vec<u8>>(32);
        let (_abort_tx, _abort_rx) = watch::channel(false);
        let session = Arc::new(InboundOwnerSession {
            conn_id: 1,
            owner_backend_id: state_a.store.backend_id().unwrap(),
            info: Mutex::new(InboundInfo {
                owner_name: "A".into(),
                device_id: "dev-a".into(),
                shares: vec![],
            }),
            ws_tx,
            next_rpc_id: AtomicU64::new(1),
            pending_rpcs: Mutex::default(),
            next_stream_id: AtomicU32::new(1),
            streams: Arc::default(),
            abort_tx: _abort_tx,
        });

        let session_bg = Arc::clone(&session);
        let state_bg = Arc::clone(&state_a);
        let worker = tokio::spawn(async move {
            while let Some(pkt) = ws_rx.recv().await {
                assert_eq!(&pkt[..4], &0u32.to_be_bytes());
                if let ControlPacket::RpcRequest { id, call } = decode_control(&pkt[4..]).unwrap() {
                    let res = handle_rpc_on_a(&state_bg, server_id, b_bid, true, call).await;
                    if let Some(tx) = session_bg.pending_rpcs.lock().unwrap().remove(&id) {
                        let _ = tx.send(res);
                    }
                }
            }
        });

        // 1. 初始在 feature-a 且無未快照改動。
        match rpc_probe(&session, &created.id).await.unwrap() {
            super::super::proxy::Probe::Known {
                source,
                branches,
                head,
                changed,
            } => {
                assert_eq!(source.branch.as_deref(), Some("feature-a"));
                assert_eq!(source.versioned, Some(true));
                assert_eq!(source.sync_state, SyncState::Active);
                assert!(branches);
                assert_eq!(head.as_deref(), Some(tip_a.as_str()));
                assert_eq!(changed, Some(false));
            }
            _ => panic!("預期 Known"),
        }

        // 2. 切到 feature-b（檔案不變）：反向通道 /check 回 branch=feature-b, changed=true。
        run_git(&repo, &git_home, &["switch", "-q", "-c", "feature-b"]);
        match rpc_probe(&session, &created.id).await.unwrap() {
            super::super::proxy::Probe::Known {
                source,
                branches,
                head,
                changed,
            } => {
                assert_eq!(source.branch.as_deref(), Some("feature-b"));
                assert_eq!(source.versioned, Some(true));
                assert_eq!(source.sync_state, SyncState::Active);
                assert!(branches);
                assert_eq!(head, None);
                assert_eq!(changed, Some(true));
            }
            _ => panic!("預期 Known"),
        }

        // 3. 進入 detached：反向通道 /check 回 syncState=paused_detached, head=上次 tip_a, changed=false。
        run_git(&repo, &git_home, &["switch", "-q", "--detach"]);
        match rpc_probe(&session, &created.id).await.unwrap() {
            super::super::proxy::Probe::Known {
                source,
                branches,
                head,
                changed,
            } => {
                assert_eq!(source.branch, None);
                assert_eq!(source.versioned, Some(true));
                assert_eq!(source.sync_state, SyncState::PausedDetached);
                assert!(branches);
                assert_eq!(head.as_deref(), Some(tip_a.as_str()));
                assert_eq!(changed, Some(false));
            }
            _ => panic!("預期 Known"),
        }

        worker.abort();

        // 4. 舊版原始控制訊息反序列化與舊版 B 被擋核對（省略欄位的原始 JSON）
        let raw_old_welcome = br#"{"type":"welcome","v":1}"#;
        match decode_control(raw_old_welcome).unwrap() {
            ControlPacket::Welcome { branches, v } => {
                assert!(!branches);
                assert_eq!(v, 1);
            }
            other => panic!("預期 Welcome：{other:?}"),
        }
        let raw_old_probe_req = format!(
            r#"{{"type":"rpc_request","id":9,"call":{{"method":"probe","folder":"{}"}}}}"#,
            created.id
        );
        let ControlPacket::RpcRequest { call, .. } =
            decode_control(raw_old_probe_req.as_bytes()).unwrap()
        else {
            panic!("預期 RpcRequest");
        };
        let err = handle_rpc_on_a(&state_a, server_id, b_bid, false, call)
            .await
            .unwrap_err();
        assert_eq!(err.status, 409);
        assert_eq!(err.code, "unsupported_version");
        assert_eq!(err.message, "请先更新「B」的执行内核");

        // 未授權共享在舊版 B 請求下仍回 not_shared，不洩漏版本提示
        let raw_unauth_req = r#"{"type":"rpc_request","id":10,"call":{"method":"probe","folder":"00000000-0000-4000-8000-000000000077"}}"#;
        let ControlPacket::RpcRequest {
            call: unauth_call, ..
        } = decode_control(raw_unauth_req.as_bytes()).unwrap()
        else {
            panic!("預期 RpcRequest");
        };
        let unauth_err = handle_rpc_on_a(&state_a, server_id, b_bid, false, unauth_call)
            .await
            .unwrap_err();
        assert_eq!(unauth_err.status, 404);
        assert_eq!(unauth_err.code, "not_shared");
    }
}
