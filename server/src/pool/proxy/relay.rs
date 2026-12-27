use super::{device_target, endpoint, register, remote_error, unreachable, CONNECT};
use crate::{
    pool::{
        flows::{Flows, Side},
        frame::{self, Frame, Kind, Service, Via},
        helper::SOCKET,
        PoolError,
    },
    servers::Server,
    AppState,
};
use futures_util::{SinkExt, StreamExt};
#[cfg(unix)]
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::{
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
#[cfg(unix)]
use tokio::net::UnixListener;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::Semaphore,
    time::timeout,
};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{
        client::IntoClientRequest,
        error::Error,
        http::{header, HeaderValue},
        protocol::WebSocketConfig,
        Message,
    },
};

/// 同時最多幾條本機連線。
const SLOTS: usize = 16;

#[cfg(unix)]
pub(super) struct LocalSocket {
    socket: UnixListener,
    path: PathBuf,
    inode: u64,
}

#[cfg(unix)]
impl Drop for LocalSocket {
    fn drop(&mut self) {
        if std::fs::symlink_metadata(&self.path)
            .is_ok_and(|meta| meta.file_type().is_socket() && meta.ino() == self.inode)
        {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// Windows 的本機端點：named pipe（`ipc::AsyncListener`，只給目前使用者、不接受遠端、第一個 instance 帶
/// `FILE_FLAG_FIRST_PIPE_INSTANCE`，連進來時核對對方程序的 SID），名稱寫在 `<資料目錄>\pool.sock` 標記檔。
/// 先開第一個 instance 再寫標記檔；每次啟動用新名稱；收尾時只清還寫著自己名稱的標記檔。
#[cfg(windows)]
pub(super) struct LocalSocket {
    socket: crate::system::ipc::AsyncListener,
    path: PathBuf,
}

#[cfg(windows)]
impl Drop for LocalSocket {
    fn drop(&mut self) {
        if crate::system::ipc::owns_marker(&self.path, self.socket.pipe_name()) {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

#[cfg(windows)]
pub(super) fn bind(data: &Path) -> io::Result<LocalSocket> {
    if !crate::system::access::verify_private_path(data, true).unwrap_or(false) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "共享端点需要私有数据目录",
        ));
    }
    let path = data.join(SOCKET);
    let socket = crate::system::ipc::AsyncListener::bind_private(&path)?;
    Ok(LocalSocket { socket, path })
}

#[cfg(windows)]
pub(super) async fn listen(state: Arc<AppState>, local: LocalSocket) {
    let slots = Arc::new(Semaphore::new(SLOTS));
    let mut shutdown = state.shutdown.subscribe();
    loop {
        // 對方的 SID 在 accept 裡核對過（不是目前使用者就斷開、不交出來）。
        let accepted = tokio::select! {
            _ = shutdown.wait_for(|value| *value) => break,
            accepted = local.socket.accept() => accepted,
        };
        // 開新 instance 失敗或對方不是目前使用者：稍等再接，免得持續出錯時空轉。
        let Ok(stream) = accepted else {
            tokio::time::sleep(Duration::from_millis(100)).await;
            continue;
        };
        let Ok(permit) = Arc::clone(&slots).try_acquire_owned() else {
            continue;
        };
        let pid = stream.peer_pid();
        let (reader, writer) = stream.into_split();
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let _permit = permit;
            run(state, reader, writer, pid).await;
        });
    }
}

#[cfg(unix)]
pub(super) fn bind(data: &Path) -> io::Result<LocalSocket> {
    use crate::system::access;
    let meta = std::fs::metadata(data)?;
    if !meta.is_dir() || !access::only_effective_mine(&meta) || meta.mode() & 0o777 != 0o700 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "共享端点需要私有数据目录",
        ));
    }
    let path = crate::sockets::fitted(&data.join(SOCKET));
    crate::sockets::prepare(&path, true)?;
    if let Ok(meta) = std::fs::symlink_metadata(&path) {
        if !meta.file_type().is_socket()
            || meta.uid() != access::effective_user_id().unwrap_or(u32::MAX)
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "共享端点不是本机所有的套接字",
            ));
        }
        std::fs::remove_file(&path)?;
    }
    let socket = UnixListener::bind(&path)?;
    let inode = std::fs::symlink_metadata(&path)?.ino();
    let local = LocalSocket {
        socket,
        path,
        inode,
    };
    std::fs::set_permissions(&local.path, std::fs::Permissions::from_mode(0o600))?;
    Ok(local)
}

#[cfg(unix)]
pub(super) async fn listen(state: Arc<AppState>, local: LocalSocket) {
    let slots = Arc::new(Semaphore::new(SLOTS));
    let mut shutdown = state.shutdown.subscribe();
    loop {
        let accepted = tokio::select! {
            _ = shutdown.wait_for(|value| *value) => break,
            accepted = local.socket.accept() => accepted,
        };
        let Ok((socket, _)) = accepted else {
            tokio::time::sleep(Duration::from_millis(100)).await;
            continue;
        };
        let uid = socket.peer_cred().ok().map(|cred| cred.uid());
        if uid.is_none() || uid != crate::system::access::effective_user_id() {
            continue;
        }
        let Ok(permit) = Arc::clone(&slots).try_acquire_owned() else {
            continue;
        };
        let pid = socket
            .peer_cred()
            .ok()
            .and_then(|cred| cred.pid())
            .and_then(|pid| u32::try_from(pid).ok());
        let (reader, writer) = socket.into_split();
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let _permit = permit;
            run(state, reader, writer, pid).await;
        });
    }
}

/// 推送的對象（B 這台的副本紀錄）：記推送結果用。
type Replica = super::super::replicas::Replica;

fn replica_of(state: &AppState, id: &str, folder: &str) -> Result<Option<Replica>, PoolError> {
    super::super::replicas::by_target(&state.store, id, folder)
}

type DirectWs =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

enum UpstreamTx {
    Direct(futures_util::stream::SplitSink<DirectWs, Message>),
    Reverse(super::super::reverse::ReverseStreamTx),
}

enum UpstreamRx {
    Direct(futures_util::stream::SplitStream<DirectWs>),
    Reverse(super::super::reverse::ReverseStreamRx),
}

impl UpstreamTx {
    async fn send_frame(&mut self, bytes: Vec<u8>) -> Result<(), ()> {
        match self {
            Self::Direct(sink) => sink
                .send(Message::Binary(bytes.into()))
                .await
                .map_err(|_| ()),
            Self::Reverse(tx) => tx.send_frame(bytes).await,
        }
    }

    async fn close_half(&mut self) {
        match self {
            Self::Direct(sink) => {
                let _ = timeout(frame::CLOSE_TIMEOUT, sink.send(Message::Close(None))).await;
            }
            Self::Reverse(tx) => {
                tx.close_stream().await;
            }
        }
    }

    async fn finish_close(&mut self, rx: &mut UpstreamRx) {
        match (self, rx) {
            (Self::Direct(sink), UpstreamRx::Direct(stream)) => {
                let _ = timeout(frame::CLOSE_TIMEOUT, async {
                    let _ = sink.send(Message::Close(None)).await;
                    while let Some(Ok(message)) = stream.next().await {
                        if matches!(message, Message::Close(_)) {
                            break;
                        }
                    }
                    let _ = sink.flush().await;
                })
                .await;
            }
            (Self::Reverse(tx), UpstreamRx::Reverse(stream)) => {
                tx.close_stream().await;
                stream.drain_close().await;
            }
            _ => {}
        }
    }
}

impl UpstreamRx {
    async fn next_frame(&mut self) -> Option<Vec<u8>> {
        match self {
            Self::Direct(stream) => {
                while let Some(Ok(message)) = stream.next().await {
                    match message {
                        Message::Binary(bytes) => return Some(bytes.to_vec()),
                        Message::Ping(_) | Message::Pong(_) => continue,
                        _ => return None,
                    }
                }
                None
            }
            Self::Reverse(rx) => rx.recv_frame().await,
        }
    }
}

async fn connect(server: &Server, secret: &str) -> Result<DirectWs, PoolError> {
    let mut url = endpoint(server, "pool/git")?;
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme)
        .map_err(|_| unreachable(server, "服务器地址有误"))?;
    let mut request = url
        .as_str()
        .into_client_request()
        .map_err(|_| unreachable(server, "服务器地址有误"))?;
    let mut bearer = HeaderValue::from_str(&format!("Bearer {secret}"))
        .map_err(|_| unreachable(server, "访问凭据格式有误"))?;
    bearer.set_sensitive(true);
    request.headers_mut().insert(header::AUTHORIZATION, bearer);
    request.headers_mut().insert(
        header::USER_AGENT,
        HeaderValue::from_str(&format!("Tap-Code/{}", crate::VERSION))
            .map_err(|_| unreachable(server, "本机版本格式有误"))?,
    );
    let config = WebSocketConfig::default()
        .max_message_size(Some(frame::MAX_MESSAGE))
        .max_frame_size(Some(frame::MAX_MESSAGE));
    match timeout(
        CONNECT,
        connect_async_with_config(request, Some(config), false),
    )
    .await
    {
        Ok(Ok((socket, _))) => Ok(socket),
        Ok(Err(Error::Http(response))) => {
            let status = response.status();
            let value = response
                .body()
                .as_deref()
                .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(bytes).ok());
            Err(remote_error(
                server,
                status,
                value.as_ref().and_then(|value| value["code"].as_str()),
            ))
        }
        Ok(Err(_)) => Err(unreachable(server, "无法建立连接")),
        Err(_) => Err(unreachable(server, "连接超时")),
    }
}

async fn run<R, W>(state: Arc<AppState>, mut from_helper: R, mut to_helper: W, pid: Option<u32>)
where
    R: AsyncRead + Unpin + Send,
    W: AsyncWrite + Unpin + Send,
{
    let mut shutdown = state.shutdown.subscribe();
    let mut stream_reader = super::super::channel::StreamRead(&mut from_helper);
    let parsed = tokio::select! {
        _ = shutdown.wait_for(|value| *value) => return,
        parsed = super::super::service::accept_open(&mut stream_reader, frame::OPEN_TIMEOUT) => parsed,
    };
    let (mut open, kind) = match parsed {
        Ok(parsed) => parsed,
        Err(error) => {
            let _ = timeout(
                frame::CLOSE_TIMEOUT,
                frame::write_frame(&mut to_helper, &error.frame()),
            )
            .await;
            return;
        }
    };
    let Some(id) = open.server.take() else {
        fail(
            &mut to_helper,
            PoolError::bad("protocol_error", "必须指定共享文件夹的服务器"),
        )
        .await;
        return;
    };
    // 後端自己替使用者推送時（`POST /pool/replicas/{id}/push`）照 git 的 PID／Job 記下 READY 之前的錯誤。
    let note = |error: &PoolError| {
        if kind == Service::ReceivePack {
            super::super::pushes::claim_error(pid, error.code, &error.message);
        }
    };
    let replica: Option<Replica> = if kind == Service::ReceivePack {
        match replica_of(&state, &id, &open.folder) {
            Ok(row) => row,
            Err(error) => {
                note(&error);
                fail(&mut to_helper, error).await;
                return;
            }
        }
    } else {
        None
    };
    let session = replica.as_ref().and_then(|row| {
        super::super::pushes::session(&state.store, row, pid, open.session.as_deref())
    });
    let flow = match Flows::enter(&state, Side::Outgoing { server: id.clone() }) {
        Ok(flow) => flow,
        Err(error) => {
            note(&error);
            fail(&mut to_helper, error).await;
            return;
        }
    };
    let (mut to_a, mut from_a) = match tokio::select! {
        biased;
        _ = flow.cancelled() => return,
        _ = helper_activity(&mut from_helper) => return,
        result = async {
            if let Some(session) = super::super::reverse::resolve_owner(&state, &id) {
                let (tx, rx) = super::super::reverse::open_git_stream(&session).await?;
                return Ok::<_, PoolError>((UpstreamTx::Reverse(tx), UpstreamRx::Reverse(rx)));
            }
            if let Some(owner_name) = super::super::reverse::offline_owner_name(&state, &id) {
                return Err(PoolError::new(
                    axum::http::StatusCode::BAD_GATEWAY,
                    "server_unreachable",
                    format!("无法连接「{owner_name}」：来源内核当前不在线"),
                ));
            }
            // 只有訪問凭据的舊條目先換成裝置（clone、fetch、push 都經這裡）。
            let (server, secret) = device_target(&state, &id).await?;
            register(&state, &server, &secret).await?;
            let remote = connect(&server, &secret).await?;
            let (to_a, from_a) = remote.split();
            Ok((UpstreamTx::Direct(to_a), UpstreamRx::Direct(from_a)))
        } => result,
    } {
        Ok(pair) => pair,
        Err(error) => {
            note(&error);
            fail(&mut to_helper, error).await;
            return;
        }
    };
    let Ok(backend_id) = state.store.backend_id() else {
        return;
    };
    open.via = Some(Via {
        backend_id,
        name: super::super::local_name(&state),
    });
    let started = tokio::select! {
        biased;
        _ = flow.cancelled() => false,
        sent = timeout(CONNECT, to_a.send_frame(Frame::Open(open).encode())) => matches!(sent, Ok(Ok(()))),
    };
    if !started {
        return;
    }
    let terminal = std::sync::atomic::AtomicBool::new(false);
    use std::sync::atomic::Ordering::Relaxed;
    let terminal = &terminal;
    let sent_data = std::sync::atomic::AtomicBool::new(false);
    let sent_data = &sent_data;
    // 分開驅動兩個方向；任何一側寫入受背壓時，另一側仍能轉送 WINDOW。
    use super::super::{notices, pushes};
    let mut receipt: Option<String> = None;
    let mut final_exit = false;
    let mut notice = None;
    let exchange = async {
        let upstream = async {
            while let Ok(Some(bytes)) = frame::read_local_packet(&mut from_helper).await {
                if replica.is_some()
                    && bytes[0] == Kind::Data as u8
                    && bytes[1..].iter().any(|byte| *byte != b'0')
                {
                    sent_data.store(true, Relaxed);
                }
                if to_a.send_frame(bytes).await.is_err() {
                    return true;
                }
            }
            if !terminal.load(Relaxed) {
                let _ = timeout(
                    frame::CLOSE_TIMEOUT,
                    to_a.send_frame(Frame::cancel("本机的 git 已结束").encode()),
                )
                .await;
            }
            to_a.close_half().await;
            terminal.load(Relaxed)
        };
        let downstream = async {
            while let Some(bytes) = from_a.next_frame().await {
                if bytes.is_empty() {
                    break;
                }
                if let Some(row) = replica.as_ref() {
                    match bytes[0] {
                        kind if kind == Kind::Ready as u8 => {
                            if let Ok(Frame::Ready(ready)) = Frame::decode(&bytes) {
                                if frame::valid_id(&ready.stream) {
                                    let _ = pushes::start(
                                        &state,
                                        row,
                                        &ready.stream,
                                        session.as_deref(),
                                    );
                                    pushes::claim(pid, &ready.stream);
                                    receipt = Some(ready.stream);
                                }
                            }
                        }
                        kind if kind == Kind::Stderr as u8 => {
                            let text = String::from_utf8_lossy(&bytes[1..]);
                            if let Some(line) = text
                                .lines()
                                .find_map(|line| line.strip_prefix("tap-pool: "))
                            {
                                notice = Some(line.chars().take(300).collect::<String>());
                            }
                        }
                        kind if kind == Kind::Exit as u8 => {
                            if let (Some(stream), Ok(Frame::Exit(exit))) =
                                (receipt.as_deref(), Frame::decode(&bytes))
                            {
                                let unknown = exit.state.as_deref() == Some("unknown");
                                if exit.code == 0
                                    && exit.state.is_none()
                                    && !sent_data.load(Relaxed)
                                {
                                    // 已是最新的推送只送出 pkt-line flush，不應成為拒絕紀錄。
                                    pushes::discard_empty(&state, row, stream);
                                    receipt = None;
                                } else {
                                    let synced = exit.state.as_deref() == Some("synced");
                                    let _ =
                                        pushes::exited(&state, row, stream, exit, notice.take());
                                    if !synced && !unknown {
                                        notices::rejected(&state, row, stream);
                                    }
                                }
                                final_exit = !unknown;
                            }
                        }
                        kind if kind == Kind::Error as u8 && receipt.is_none() => {
                            if let Ok(Frame::Error(error)) = Frame::decode(&bytes) {
                                pushes::claim_error(pid, &error.code, &error.message);
                            }
                        }
                        kind if kind == Kind::Error as u8 || kind == Kind::Cancel as u8 => {
                            if let Some(stream) = receipt.as_deref() {
                                let message = match Frame::decode(&bytes) {
                                    Ok(Frame::Error(error)) => Some(error.message),
                                    Ok(Frame::Cancel(cancel)) => Some(cancel.reason),
                                    _ => None,
                                };
                                if let Some(message) = message {
                                    pushes::rejected(&state, row, stream, message);
                                    notices::rejected(&state, row, stream);
                                    final_exit = true;
                                }
                            }
                        }
                        _ => (),
                    }
                }
                let last =
                    [Kind::Exit as u8, Kind::Error as u8, Kind::Cancel as u8].contains(&bytes[0]);
                if frame::write_packet(&mut to_helper, &bytes).await.is_err() {
                    break;
                }
                if last {
                    terminal.store(true, Relaxed);
                }
            }
        };
        tokio::pin!(downstream);
        tokio::select! {
            wait = upstream => if wait { let _ = timeout(frame::CLOSE_TIMEOUT, downstream).await; },
            _ = &mut downstream => {},
        }
    };
    let cancelled = tokio::select! {
        biased;
        reason = flow.cancelled() => Some(reason),
        _ = timeout(frame::TOTAL_TIMEOUT, exchange) => None,
    };
    if let Some(reason) = cancelled {
        let _ = timeout(
            frame::CLOSE_TIMEOUT,
            to_a.send_frame(Frame::cancel(reason).encode()),
        )
        .await;
    }
    if let (Some(row), Some(stream)) = (replica.as_ref(), receipt.as_deref()) {
        if final_exit {
            let (state, row, stream) = (Arc::clone(&state), row.clone(), stream.to_owned());
            tokio::spawn(async move {
                pushes::enrich(&state, &row, &stream).await;
            });
        } else {
            let message = pushes::lost(&state, row, stream).await;
            let _ = timeout(
                frame::CLOSE_TIMEOUT,
                frame::write_frame(&mut to_helper, &Frame::Stderr(message.into_bytes())),
            )
            .await;
        }
    }
    let _ = to_helper.shutdown().await;
    drop(from_helper);
    drop(to_helper);
    // 繼續驅動接收直到對方完成關閉，讓最後一框不因未讀的資料被丟棄。
    to_a.finish_close(&mut from_a).await;
}

// READY 之前只有 CANCEL、斷線或不合規的輸入；不為已離開的 helper 繼續建立上游連線。讀一個位元組就回
// （取消安全：沒讀到時被放棄不會吃掉資料；讀到時本來就要放棄這條連線）。
async fn helper_activity<R: AsyncRead + Unpin>(reader: &mut R) {
    let mut byte = [0];
    let _ = reader.read(&mut byte).await;
}

async fn fail<W: AsyncWrite + Unpin>(local: &mut W, error: PoolError) {
    let _ = timeout(
        frame::CLOSE_TIMEOUT,
        frame::write_frame(local, &Frame::error(error.code, error.message)),
    )
    .await;
}
