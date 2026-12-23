//! A 端的 WebSocket：先核對配對憑據與登記，OPEN 再核對共享對象並快照。

use super::{
    channel::{FrameRead, FrameWrite, Inbox},
    flows::{Flow, Flows, Side},
    frame::{self, Exit, Frame, Ready, Rejection, Service},
    peers, service,
    shadow::{self, SharePaths},
    shares, Limits, PoolError,
};
use crate::{storage::Credential, AppState};
use axum::{
    extract::ws::{Message, WebSocket, WebSocketUpgrade},
    response::{IntoResponse, Response},
};
use futures_util::{
    stream::{SplitSink, SplitStream},
    SinkExt, StreamExt,
};
use std::{
    io,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::time::Instant;

struct Read(SplitStream<WebSocket>, Arc<Mutex<Instant>>);
struct Write(SplitSink<WebSocket, Message>, Arc<Mutex<Instant>>);

fn broken() -> io::Error {
    io::Error::new(io::ErrorKind::ConnectionAborted, "共享连接已关闭")
}
fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "传输协议出错，已中止")
}

impl FrameRead for Read {
    async fn recv(&mut self) -> io::Result<Option<Frame>> {
        while let Some(message) = self.0.next().await {
            match message.map_err(|_| broken())? {
                Message::Binary(bytes) => {
                    return Frame::decode(&bytes).map(Some).map_err(|_| invalid())
                }
                Message::Ping(_) => {} // WebSocket 自動回 Pong。
                Message::Pong(_) => *self.1.lock().unwrap() = Instant::now(),
                Message::Close(_) => return Ok(None),
                Message::Text(_) => return Err(invalid()),
            }
        }
        Ok(None)
    }
}

impl Write {
    async fn write(&mut self, message: Message) -> io::Result<()> {
        tokio::time::timeout(Duration::from_secs(5), self.0.send(message))
            .await
            .map_err(|_| broken())?
            .map_err(|_| broken())
    }
}

impl FrameWrite for Write {
    async fn send(&mut self, frame: Frame) -> io::Result<()> {
        self.write(Message::Binary(frame.encode().into())).await
    }
    async fn finish(&mut self) -> io::Result<()> {
        self.write(Message::Close(None)).await
    }
    async fn heartbeat(&mut self) -> io::Result<()> {
        if self.1.lock().unwrap().elapsed() >= Duration::from_secs(60) {
            return Err(broken());
        }
        self.write(Message::Ping(Default::default())).await
    }
}

#[derive(Clone)]
pub(super) enum PeerAuth {
    DirectDevice {
        credential: Credential,
        backend: String,
    },
    #[cfg_attr(not(any(unix, windows)), allow(dead_code))]
    ReverseServer {
        server_id: String,
        backend: String,
        branches: bool,
    },
}

impl PeerAuth {
    fn backend(&self) -> &str {
        match self {
            Self::DirectDevice { backend, .. } | Self::ReverseServer { backend, .. } => backend,
        }
    }

    fn supports_branches(&self, open_branches: bool) -> bool {
        match self {
            Self::DirectDevice { .. } => open_branches,
            Self::ReverseServer { branches, .. } => *branches && open_branches,
        }
    }

    fn peer_name(&self, state: &AppState) -> String {
        peers::peer_name(state, self.server_id().as_deref(), self.backend())
    }

    fn credential(&self) -> Option<Credential> {
        match self {
            Self::DirectDevice { credential, .. } => Some(credential.clone()),
            Self::ReverseServer { .. } => None,
        }
    }

    fn server_id(&self) -> Option<String> {
        match self {
            Self::DirectDevice { .. } => None,
            Self::ReverseServer { server_id, .. } => Some(server_id.clone()),
        }
    }

    #[cfg(any(unix, windows))]
    fn device_id(&self, state: &AppState) -> String {
        match self {
            Self::DirectDevice { credential, .. } => credential.id.clone(),
            Self::ReverseServer { server_id, .. } => crate::servers::pool_server(state, server_id)
                .and_then(|(s, _)| s.device)
                .unwrap_or_else(|| format!("reverse:{server_id}")),
        }
    }

    fn still_valid(&self, state: &AppState) -> bool {
        match self {
            Self::DirectDevice { credential, .. } => state.store.credential_exists(&credential.id),
            Self::ReverseServer { server_id, .. } => {
                crate::servers::pool_server(state, server_id).is_some_and(|(s, _)| !s.disconnected)
            }
        }
    }

    fn authorize_folder(&self, state: &AppState, folder: &str) -> Result<(), PoolError> {
        match self {
            Self::DirectDevice {
                credential,
                backend,
            } => peers::authorize_folder(state, credential, backend, folder),
            Self::ReverseServer {
                server_id, backend, ..
            } => {
                let Some((server, _)) = crate::servers::pool_server(state, server_id) else {
                    return Err(PoolError::not_shared());
                };
                if server.disconnected {
                    return Err(PoolError::new(
                        axum::http::StatusCode::SERVICE_UNAVAILABLE,
                        "server_disconnected",
                        format!("已断开与「{}」的连接", server.name),
                    ));
                }
                peers::authorize_grant(state, backend, folder)
            }
        }
    }
}

pub(super) fn upgrade(
    state: Arc<AppState>,
    credential: Credential,
    backend: String,
    ws: WebSocketUpgrade,
) -> Result<Response, PoolError> {
    // OPEN 尚無共享 ID，先限制待握手的 WebSocket，避免耗盡檔案描述符。
    let permit = Arc::clone(&state.pool_handshakes)
        .try_acquire_owned()
        .map_err(|_| PoolError::busy())?;
    Ok(ws
        .max_message_size(frame::MAX_MESSAGE)
        .max_frame_size(frame::MAX_MESSAGE)
        .on_upgrade(move |socket| {
            let (write, read) = socket.split();
            let pong = Arc::new(Mutex::new(Instant::now()));
            let reader = Read(read, Arc::clone(&pong));
            let writer = Write(write, pong);
            run_stream(
                reader,
                writer,
                state,
                PeerAuth::DirectDevice {
                    credential,
                    backend,
                },
                permit,
            )
        })
        .into_response())
}

async fn reject<R: FrameRead + 'static, W: FrameWrite>(reader: R, writer: W, error: PoolError) {
    service::refuse(
        reader,
        writer,
        &Rejection::new(error.code, error.message),
        frame::CLOSE_TIMEOUT,
    )
    .await;
}

async fn cancellation(state: &AppState, auth: &PeerAuth, flow: &Flow) -> String {
    let mut check = tokio::time::interval(Duration::from_secs(2));
    loop {
        tokio::select! {
            biased;
            reason = flow.cancelled() => return format!("「{}」已取消传输：{reason}", super::local_name(state)),
            _ = check.tick() => if !auth.still_valid(state) {
                return format!("「{}」已取消传输：访问已被撤销", super::local_name(state));
            },
        }
    }
}

pub(super) async fn run_stream<R, W>(
    mut reader: R,
    writer: W,
    state: Arc<AppState>,
    auth: PeerAuth,
    permit: tokio::sync::OwnedSemaphorePermit,
) where
    R: FrameRead + 'static,
    W: FrameWrite,
{
    let mut shutdown = state.shutdown.subscribe();
    let parsed = tokio::select! {
        result = service::accept_open(&mut reader, frame::OPEN_TIMEOUT) => result,
        _ = shutdown.wait_for(|value| *value) => return,
    };
    let (open, kind) = match parsed {
        Ok(open) => open,
        Err(error) => {
            service::refuse(reader, writer, &error, frame::CLOSE_TIMEOUT).await;
            return;
        }
    };
    let began = Instant::now();
    if open.server.is_some() {
        reject(
            reader,
            writer,
            PoolError::bad("protocol_error", "不应发送本机服务器标识"),
        )
        .await;
        return;
    }
    let flow = Flows::enter(
        &state,
        Side::Incoming {
            credential: auth.credential(),
            server: auth.server_id(),
            backend: auth.backend().to_string(),
            share: open.folder.clone(),
            service: kind,
        },
    );
    let flow = match flow {
        Ok(flow) => flow,
        Err(error) => {
            reject(reader, writer, error).await;
            return;
        }
    };
    drop(permit);
    let admit = || -> Result<(), PoolError> {
        if state
            .pool_recovery_failed
            .load(std::sync::atomic::Ordering::Acquire)
        {
            return Err(PoolError::conflict("blocked", "共享文件夹恢复未完成"));
        }
        auth.authorize_folder(&state, &open.folder)
    };
    let authorize = || {
        admit()?;
        peers::check_share(&state, &open.folder)
    };
    // 封鎖與暫停留到背景工作裡檢查：寫回在等來源切換回去時，先試著接著做完。
    if let Err(error) = admit() {
        reject(reader, writer, error).await;
        return;
    }
    #[cfg(any(unix, windows))]
    if kind == Service::ReceivePack {
        run_receive(reader, writer, state, auth, open, flow, began).await;
        return;
    }
    #[cfg(not(any(unix, windows)))]
    if kind == Service::ReceivePack {
        reject(reader, writer, PoolError::unsupported_platform()).await;
        return;
    }
    let mut inbox = Inbox::spawn(reader);
    let snapshot = {
        let (state, auth, folder, snapshot_flow, open_branches) = (
            Arc::clone(&state),
            auth.clone(),
            open.folder.clone(),
            flow.clone(),
            auth.supports_branches(open.branches),
        );
        tokio::task::spawn_blocking(move || {
            #[cfg(any(unix, windows))]
            super::recover::continue_waiting(&state, &folder)?;
            peers::check_share(&state, &folder)?;
            let stream = Some(snapshot_flow.id());
            let limits = Limits::from_env();
            let outcome = shares::snapshot_for_read(&state, &folder, limits, stream, || {
                if snapshot_flow.reason().is_some() {
                    return Err(PoolError::not_shared());
                }
                auth.authorize_folder(&state, &folder)?;
                shares::ensure_branch_capability(&state, &folder, open_branches, || {
                    auth.peer_name(&state)
                })
            })?;
            let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, &folder);
            Ok::<_, PoolError>((outcome.head, outcome.source, paths))
        })
    };
    let prepared = tokio::select! {
        biased;
        reason = cancellation(&state, &auth, &flow) => {
            close_cancel(inbox, writer, reason).await;
            return;
        }
        message = inbox.recv() => {
            if matches!(message, Some(Ok(Frame::Cancel(_))) | None) { return; }
            reject(inbox, writer, PoolError::bad("protocol_error", "传输协议出错，已中止")).await;
            return;
        }
        result = tokio::time::timeout_at(began + frame::READY_TIMEOUT, snapshot) => match result {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(PoolError::snapshot_failed("后台任务中断")),
            Err(_) => Err(PoolError::snapshot_failed("等待快照超时")),
        },
    };
    let (head, source, paths) = match prepared.and_then(|prepared| {
        authorize()?;
        Ok(prepared)
    }) {
        Ok(prepared) => prepared,
        Err(error) => {
            reject(inbox, writer, error).await;
            return;
        }
    };
    if let Some(reason) = flow.reason() {
        close_cancel(
            inbox,
            writer,
            format!("「{}」已取消传输：{reason}", super::local_name(&state)),
        )
        .await;
        return;
    }
    let mut command = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    #[cfg(windows)]
    let shadow_arg = std::path::PathBuf::from(
        crate::winpath::strip_verbatim(&paths.shadow_git.to_string_lossy()).into_owned(),
    );
    #[cfg(not(windows))]
    let shadow_arg = paths.shadow_git.clone();
    // 獨立起點沒有共同祖先，讓 pack-objects 仍扣掉讀者已持有的樹與檔案。
    command
        .args([
            "-c",
            "uploadpack.hideRefs=refs/tap/",
            "-c",
            r#"uploadpack.packObjectsHook=f() { exec "$@" --shallow; }; f"#,
        ])
        .arg("upload-pack")
        .arg("--strict")
        .arg(&shadow_arg);
    if let Some(protocol) = &open.git_protocol {
        command.env("GIT_PROTOCOL", protocol);
    }
    let ready = Ready {
        source,
        v: frame::VERSION,
        stream: flow.id().into(),
        head,
        window: frame::DEFAULT_WINDOW,
        limits: Default::default(),
    };
    let options = service::Options {
        total: frame::TOTAL_TIMEOUT.saturating_sub(began.elapsed()),
        ..Default::default()
    };
    let outcome = service::serve_with_group(
        inbox,
        writer,
        &open,
        ready,
        tokio::process::Command::from(command),
        options,
        cancellation(&state, &auth, &flow),
        |group| flow.group(group),
        None,
    )
    .await;
    if let Ok(served) = outcome {
        flow.group(None);
        if served.end == service::End::Exited {
            let code = served.status.unwrap_or(1);
            served
                .exit(Exit {
                    code,
                    tx: None,
                    state: None,
                })
                .await;
        } else {
            served.close().await;
        }
    }
}

async fn close_cancel<W: FrameWrite>(inbox: Inbox, mut writer: W, reason: String) {
    let _ = writer.send(Frame::cancel(reason)).await;
    let _ = writer.finish().await;
    inbox.drain(frame::CLOSE_TIMEOUT).await;
}

#[cfg(any(unix, windows))]
async fn run_receive<R, W>(
    reader: R,
    writer: W,
    state: Arc<AppState>,
    auth: PeerAuth,
    open: frame::Open,
    flow: Flow,
    began: Instant,
) where
    R: FrameRead + 'static,
    W: FrameWrite,
{
    use super::{journal::Phase, receive::Receive, recover, transactions};
    let mut inbox = Inbox::spawn(reader);
    let prepare = {
        let (state, auth, folder, session, flow, open_branches) = (
            Arc::clone(&state),
            auth.clone(),
            open.folder.clone(),
            open.session.clone(),
            flow.clone(),
            auth.supports_branches(open.branches),
        );
        tokio::task::spawn_blocking(move || {
            recover::continue_waiting(&state, &folder)?;
            peers::check_share(&state, &folder)?;
            let device = auth.device_id(&state);
            let backend = auth.backend().to_string();
            Receive::prepare(&state, &folder, flow.id(), backend, device, session, || {
                if flow.reason().is_some() {
                    return Err(PoolError::not_shared());
                }
                auth.authorize_folder(&state, &folder)?;
                shares::ensure_branch_capability(&state, &folder, open_branches, || {
                    auth.peer_name(&state)
                })
            })
        })
    };
    let prepared = tokio::select! {
        biased;
        reason = cancellation(&state, &auth, &flow) => { close_cancel(inbox, writer, reason).await; return; }
        frame = inbox.recv() => {
            if !matches!(frame, None | Some(Ok(Frame::Cancel(_)))) {
                reject(inbox, writer, PoolError::bad("protocol_error", "共享文件夹尚未就绪")).await;
            }
            return;
        }
        result = tokio::time::timeout_at(began + frame::READY_TIMEOUT, prepare) => match result {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(PoolError::snapshot_failed("接收准备任务中断")),
            Err(_) => Err(PoolError::busy()),
        },
    };
    let mut receive = match prepared.and_then(|receive| {
        auth.authorize_folder(&state, &open.folder)?;
        Ok(receive)
    }) {
        Ok(receive) => receive,
        Err(error) => {
            reject(inbox, writer, error).await;
            return;
        }
    };
    if let Some(reason) = flow.reason() {
        close_cancel(
            inbox,
            writer,
            format!("「{}」已取消传输：{reason}", super::local_name(&state)),
        )
        .await;
        return;
    }
    let ready = Ready {
        source: receive.source.clone(),
        v: frame::VERSION,
        stream: flow.id().into(),
        head: receive.head.clone(),
        window: frame::DEFAULT_WINDOW,
        limits: Default::default(),
    };
    let command = tokio::process::Command::from(receive.command());
    let can_stop = || receive.gate.may_stop();
    let served = service::serve_with_group(
        inbox,
        writer,
        &open,
        ready,
        command,
        service::Options {
            total: frame::TOTAL_TIMEOUT.saturating_sub(began.elapsed()),
            halt: Some(state.pool_flows.halted()),
            ..Default::default()
        },
        cancellation(&state, &auth, &flow),
        |group| flow.group(group),
        Some(&can_stop),
    )
    .await;
    flow.group(None);
    // 即使對方已斷開也要對帳，結果留在 journal；不靠退出碼判斷引用是否更新。
    let result = {
        let (state, lease) = (Arc::clone(&state), flow.clone());
        tokio::task::spawn_blocking(move || {
            let _lease = lease;
            let result = receive.settle(&state);
            match &result {
                // 正在停止時進度已記下，由下次啟動接著做，不封鎖。
                Err(error) if error.code == super::flows::HALTED => {}
                Err(error)
                    if recover::resumable(error)
                        && recover::postpone(
                            &state,
                            receive.share.clone(),
                            receive.paths.clone(),
                            error,
                        )
                        .is_ok() => {}
                Err(_) => recover::fail_closed(&state, &receive.paths, &receive.share.id),
                Ok(_) => {}
            }
            (receive, result)
        })
        .await
    };
    let Ok((receive_guard, result)) = result else {
        // 背景工作非預期中止時，啟動恢復前不能再接受寫入或快照。
        state
            .pool_recovery_failed
            .store(true, std::sync::atomic::Ordering::Release);
        if let Ok(served) = served {
            served.close().await;
        }
        return;
    };
    let paths = receive_guard.paths.clone();
    let refusal = receive_guard.refusal.clone();
    // 對帳已完成。只剩傳送結果與 Close；下一次推送不應被關閉握手佔住目錄鎖或接收名額。
    drop(receive_guard);
    drop(flow);
    if let Ok(served) = served {
        let (code, tx, result_state) = match result {
            Ok(Some(j)) if j.phase == Phase::Synced => {
                served.notice(&format!(
                    "已写回「{}」的目录（{} 项改动）",
                    super::local_name(&state),
                    j.items.len()
                ));
                (0, Some(j.id), Some("synced".into()))
            }
            // 已收下，只是來源不在那個分支上：不說成停止或未收下，也不引導重推。
            Ok(Some(j)) if j.phase == Phase::RecoveryRequired && j.received && j.waiting() => {
                served.notice(&transactions::received_but_paused(&super::local_name(
                    &state,
                )));
                (3, Some(j.id), Some("conflict".into()))
            }
            Ok(Some(j)) if j.phase == Phase::RecoveryRequired => {
                let (message, state) = if j.received {
                    ("推送已收下，但写回已停止", "conflict")
                } else {
                    ("推送结果待确认，写回已停止", "unknown")
                };
                served.notice(&format!(
                    "{message}：{}",
                    j.message.as_deref().unwrap_or("共享文件夹已封锁")
                ));
                (3, Some(j.id), Some(state.into()))
            }
            Ok(Some(j)) => (1, Some(j.id), Some("not_received".into())),
            // hook 的說明已經由 git 逐行轉給對方；再送一次，讓對方存成這次推送的結果。原因碼放在 state，
            // 不認得的版本會當成「未收下」。
            Ok(None) => {
                if let Some(refusal) = &refusal {
                    served.notice(&refusal.message);
                }
                (
                    served.status.unwrap_or(1),
                    None,
                    refusal.map(|refusal| refusal.code),
                )
            }
            Err(error) => {
                let lead = if recover::resumable(&error) {
                    "推送结果待确认"
                } else {
                    "无法确认推送结果"
                };
                served.notice(&format!("{lead}：{}", error.message));
                (3, None, Some("unknown".into()))
            }
        };
        if served.end == service::End::Exited {
            served
                .exit(Exit {
                    code,
                    tx,
                    state: result_state,
                })
                .await;
        } else {
            served.close().await;
        }
    }
    shadow::maybe_schedule_repack(open.folder, paths);
}
