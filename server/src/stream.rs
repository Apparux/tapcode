use crate::{
    auth::origin_allowed,
    http::ApiError,
    replay::{Frame, Resize},
    sessions::{Attendee, Event, Runtime},
    AppState,
};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path, State,
    },
    http::{HeaderMap, StatusCode},
    response::Response,
};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::time::timeout;
use uuid::Uuid;

/// 頁面送來的輸入：按鍵（二進位訊框）或一則訊息（對話頁的輸入卡）。
enum Input {
    Keys {
        id: u32,
        data: Vec<u8>,
        ticket: u64,
    },
    Message {
        id: u32,
        text: String,
        enter: bool,
        ticket: u64,
    },
}

/// 一條連線一個寫輸入的工作：照收到的順序寫進會話（會話的輸入入口被別的訊息占著時在這裡等，
/// 不卡住轉送輸出的迴圈），寫完回確認、失敗回錯誤，都帶著是哪一個輸入。
fn input_worker(
    state: Arc<AppState>,
    session_id: String,
    session: Arc<Runtime>,
    attachment: String,
) -> (
    tokio::sync::mpsc::UnboundedSender<Input>,
    tokio::sync::mpsc::UnboundedReceiver<Value>,
) {
    let (inputs, mut queue) = tokio::sync::mpsc::unbounded_channel::<Input>();
    let (replies, received) = tokio::sync::mpsc::unbounded_channel::<Value>();
    tokio::spawn(async move {
        while let Some(input) = queue.recv().await {
            let (state, session_id, session, attachment) = (
                Arc::clone(&state),
                session_id.clone(),
                Arc::clone(&session),
                attachment.clone(),
            );
            let reply = tokio::task::spawn_blocking(move || {
                // 頁面直接送出的訊息另帶送出記錄的 ID：對話裡出現那一則時，頁面照它收起「已发送」的暫時氣泡。
                let mut origin = None;
                let (id, result) = match input {
                    Input::Keys { id, data, ticket } => {
                        (id, session.input_with_ticket(&attachment, &data, ticket))
                    }
                    Input::Message {
                        id,
                        text,
                        enter,
                        ticket,
                    } => {
                        let outcome = if enter {
                            let mut origin_record = None;
                            let send = session.submit_from_ticket_observed(
                                &attachment,
                                &text,
                                true,
                                ticket,
                                || {
                                    match crate::message_origin::begin_direct(
                                        &state.sessions,
                                        &state.store,
                                        &session,
                                        &session_id,
                                        &text,
                                        &crate::message_origin::QueuedOrigin::user(),
                                    ) {
                                        Ok(record) => origin_record = Some(record),
                                        Err(error) => {
                                            crate::log_warn!("无法保存消息来源跟踪记录：{error:#}")
                                        }
                                    }
                                    Ok(())
                                },
                            );
                            if let Some(origin_id) = origin_record.as_deref() {
                                let at = crate::storage::now();
                                if let Err(error) = crate::message_origin::finish(
                                    &state.store,
                                    origin_id,
                                    at,
                                    send.as_ref().err(),
                                ) {
                                    crate::log_warn!("无法更新消息来源写入状态：{error:#}");
                                }
                            }
                            origin = origin_record;
                            send.map_err(|failure| anyhow::anyhow!(failure.message()))
                        } else {
                            session.submit_from_ticket(&attachment, &text, false, ticket)
                        };
                        (id, outcome)
                    }
                };
                match result {
                    Ok(()) => match origin {
                        Some(origin) => json!({ "type": "input_ack", "id": id, "origin": origin }),
                        None => json!({ "type": "input_ack", "id": id }),
                    },
                    Err(error) => {
                        let (code, message) = match error.to_string().as_str() {
                            "not_controller" => (
                                "not_controller",
                                "无法输入：请确认进程仍在运行且当前设备拥有控制权",
                            ),
                            "统筹交接期间不能输入" => {
                                ("leader_handover", "统筹交接期间不能输入")
                            }
                            "multiline_unsupported" => (
                                "multiline_unsupported",
                                "此 CLI 尚未启用多行粘贴，请切换到直接键入完成输入",
                            ),
                            crate::sessions::STARTUP_PROMPT => {
                                ("startup_prompt", crate::sessions::STARTUP_PROMPT)
                            }
                            _ => (
                                "input_failed",
                                "无法输入：请确认进程仍在运行且当前设备拥有控制权",
                            ),
                        };
                        json!({ "type": "error", "code": code, "message": message, "id": id })
                    }
                }
            })
            .await;
            let Ok(reply) = reply else {
                break;
            };
            if replies.send(reply).is_err() {
                break;
            }
        }
    });
    (inputs, received)
}

/// 比這短的訊息不壓縮（壓縮串流開著時也一樣，頁面兩種都收）。
const PACK_FROM: usize = 256;
/// 連續無改大小插入的終端輸出合併為單一 `0x11` 二進位訊框的上限（32 KiB，遠小於 WS 128 KiB 訊框上限）。
const COALESCE_LIMIT: usize = 32 * 1024;
/// 單輪事件迴圈最多連續排入這麼多即時輸出後先讓出給 `select!`，確保客戶端輸入與心跳不被餓死。
const LIVE_BURST_LIMIT: usize = 64 * 1024;

pub async fn upgrade(
    nearby: Option<axum::Extension<crate::http::nearby::Link>>,
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    if !origin_allowed(&state, &headers) {
        return Err(ApiError(StatusCode::FORBIDDEN, "网页来源未获允许".into()));
    }
    // 會話的「设备」照它畫圖示、寫是什麼裝置。
    let agent = headers
        .get(axum::http::header::USER_AGENT)
        .and_then(|value| value.to_str().ok())
        .map(|agent| agent.chars().take(300).collect::<String>());
    // 僅由另一台 Tap-Code 伺服器轉發的 WebSocket 才帶此標頭（瀏覽器直連不能設自訂 WS 標頭），
    // 搭配下方配對裝置憑據檢查，避免直連頁面在登入訊息自報 `relay` 改寫自己在「设备」裡的名稱。
    let relayed_header = headers
        .get(crate::memory_guard::api::RELAY_HEADER)
        .and_then(|value| value.to_str().ok())
        == Some("1");
    let nearby = nearby.map(|l| l.0);
    let permit =
        if nearby.is_some() {
            None
        } else {
            Some(
                state.connections.clone().try_acquire_owned().map_err(|_| {
                    ApiError(StatusCode::TOO_MANY_REQUESTS, "连接数已达上限".into())
                })?,
            )
        };
    let first = nearby
        .as_ref()
        .map(|l| l.first())
        .transpose()
        .map_err(|_| ApiError(StatusCode::TOO_MANY_REQUESTS, "连接繁忙，请重试".into()))?;
    Ok(ws
        .max_message_size(128 * 1024)
        .max_frame_size(128 * 1024)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            let cancel = nearby.clone();
            let task = handle(socket, state, id, agent, relayed_header, nearby, first);
            if let Some(l) = cancel {
                tokio::select! {biased;_=l.cancelled()=>{},_=task=>{}}
            } else {
                let _ = task.await;
            }
        }))
}
#[derive(Deserialize)]
struct Auth {
    r#type: String,
    token: String,
    #[serde(default)]
    after: u64,
    /// 從頭接上（`after` 是 0）時只要最近這麼多位元組、這麼多行的輸出（右側欄的附屬終端用）。
    #[serde(default)]
    tail: Option<u64>,
    #[serde(default, rename = "tailLines")]
    tail_lines: Option<u64>,
    /// 頁面解得開 deflate 壓縮（見 `Sender`）。
    #[serde(default)]
    deflate: bool,
    /// 接上時一併申請空出的輸入權（與連上後送 `{"type":"acquire"}` 規則相同，省去一次往返）。
    #[serde(default)]
    acquire: Option<bool>,
    /// 頁面自己說是什麼（Tap-Code 应用、主屏幕 App、Safari…）：macOS App 的 WKWebView、iOS 27 主畫面 App 的
    /// User-Agent 分不出來，會話的「设备」照它寫。
    #[serde(default)]
    client: Option<String>,
    /// 代表這一頁的識別碼（網頁端、App 的一個會話串流）：重新連線時沿用，新開的串流換新的。網路斷掉時頁面那一頭的
    /// 連線已經中斷，後端這一頭還沒發現；同一頁重新連上時照它認出舊的那一條（見 `Runtime::attend`）。舊的頁面不送。
    #[serde(default)]
    page: Option<String>,
    /// 可互動的串流才帶此安裝識別碼；身份仍以已驗證的憑據為界。
    #[serde(default, rename = "ownerKey")]
    owner_key: Option<String>,
    /// 經另一台後端轉過來時，那台寫上原本是哪一台裝置（見 servers.rs 的 `relay`）。只影響「设备」怎麼寫與 HTTP 輸入照
    /// 哪一台核對，而且都限在這把憑據之內：別的頁面帶上這一項也只會分開自己憑據的頁面，認不成別的裝置。
    #[serde(default)]
    relay: Option<RelaySource>,
}

#[derive(Deserialize)]
struct RelaySource {
    device: String,
    #[serde(default)]
    name: Option<String>,
}

/// 頁面說的自己是什麼：只留可見的字，最多 40 個；空的是沒說。
fn client_label(text: &str) -> Option<String> {
    let label: String = text
        .chars()
        .filter(|char| !char.is_control())
        .take(40)
        .collect();
    let label = label.trim();
    (!label.is_empty()).then(|| label.to_string())
}

/// 頁面帶的識別碼：英文字母、數字、`-`、`_`，最多 64 個；其他的當成沒帶（照舊的頁面處理）。
pub(crate) fn page_key(text: &str) -> Option<String> {
    let valid = !text.is_empty()
        && text.len() <= 64
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'));
    valid.then(|| text.to_string())
}
/// 送給頁面的一條 WebSocket。頁面說它解得開（auth 帶 `deflate`）時，之後每一則（太短的除外，照原樣送）
/// 都放進同一條 deflate 串流（每則 sync flush，共用前面的內容當字典），包成二進位送出：`0x5A`、原本是
/// 文字（0）還是二進位（1）、解開後的長度（4 位元組），接著是壓縮後的內容。重複的 JSON 欄位、終端的
/// 控制碼都省掉大半，等於 WebSocket 的 permessage-deflate（axum 用的函式庫不支援，自己做）。
pub(crate) struct Sender {
    sink: futures_util::stream::SplitSink<WebSocket, Message>,
    deflate: Option<flate2::Compress>,
    nearby_events: bool,
}

impl Sender {
    pub(crate) fn new(sink: futures_util::stream::SplitSink<WebSocket, Message>) -> Self {
        Self {
            sink,
            deflate: None,
            nearby_events: false,
        }
    }

    /// 之後送出的都壓縮（頁面說解得開時，登入通過後呼叫）。
    /// 壓縮用最快的一級：每條連線各自一條壓縮串流，CPU 隨連線數增加；實測（JSON 紀錄）比預設那級
    /// 快一倍，多出約一成流量。
    pub(crate) fn nearby_events(&mut self) {
        self.nearby_events = true;
    }
    pub(crate) fn compress(&mut self) {
        self.deflate = Some(flate2::Compress::new(flate2::Compression::fast(), false));
    }

    fn prepare(&mut self, kind: u8, payload: Vec<u8>) -> anyhow::Result<Message> {
        let raw = payload.len();
        let mut packing = None;
        let message = match &mut self.deflate {
            // 很短的（確認、狀態）壓了也省不了幾個位元組：照原樣送，頁面兩種都收。
            Some(deflate) if raw >= PACK_FROM => {
                let started = std::time::Instant::now();
                let packed = pack(deflate, kind, &payload)?;
                packing = Some(started.elapsed());
                Message::Binary(packed.into())
            }
            _ if kind == 0 => Message::Text(String::from_utf8(payload)?.into()),
            _ => Message::Binary(payload.into()),
        };
        let wire = match &message {
            Message::Text(text) => text.len(),
            Message::Binary(bytes) => bytes.len(),
            _ => 0,
        };
        crate::metrics::metrics().sent(raw, wire, packing);
        Ok(message)
    }

    async fn feed(&mut self, kind: u8, payload: Vec<u8>) -> anyhow::Result<()> {
        let message = self.prepare(kind, payload)?;
        timeout(Duration::from_secs(5), self.sink.feed(message)).await??;
        Ok(())
    }

    pub(crate) async fn flush(&mut self) -> anyhow::Result<()> {
        timeout(Duration::from_secs(5), self.sink.flush()).await??;
        Ok(())
    }

    async fn deliver(&mut self, kind: u8, payload: Vec<u8>) -> anyhow::Result<()> {
        let message = self.prepare(kind, payload)?;
        timeout(Duration::from_secs(5), self.sink.send(message)).await??;
        Ok(())
    }

    /// Ping、Pong 這類控制訊框照原樣送。
    pub(crate) async fn raw(&mut self, message: Message) -> anyhow::Result<()> {
        timeout(Duration::from_secs(5), self.sink.send(message)).await??;
        Ok(())
    }

    /// 送出關閉訊框。最多等 5 秒：網路斷掉的連線（頁面那一頭早已不在）送不出去時不一直等，連線佔的資源也會收掉。
    pub(crate) async fn close(&mut self) -> anyhow::Result<()> {
        timeout(Duration::from_secs(5), self.sink.close()).await??;
        Ok(())
    }
}

/// 把一則放進壓縮串流：寫完整則再 sync flush，頁面收到這一段就能解出這一則。
fn pack(deflate: &mut flate2::Compress, kind: u8, payload: &[u8]) -> std::io::Result<Vec<u8>> {
    let length = u32::try_from(payload.len()).map_err(std::io::Error::other)?;
    let mut out = Vec::with_capacity(payload.len() / 2 + 64);
    out.push(0x5A);
    out.push(kind);
    out.extend_from_slice(&length.to_be_bytes());
    let mut input = payload;
    loop {
        if out.capacity() - out.len() < 1024 {
            out.reserve(out.capacity().max(4096));
        }
        let before = deflate.total_in();
        deflate
            .compress_vec(input, &mut out, flate2::FlushCompress::Sync)
            .map_err(std::io::Error::other)?;
        input = &input[(deflate.total_in() - before) as usize..];
        // 輸入都吃完、輸出還有空位：這一則的 flush 已經寫完。
        if input.is_empty() && out.len() < out.capacity() {
            return Ok(out);
        }
    }
}

fn allows_nearby_json(sender: &Sender, value: &Value) -> bool {
    !sender.nearby_events
        || matches!(
            value["type"].as_str(),
            Some(
                "sessions"
                    | "session"
                    | "shells"
                    | "shell"
                    | "output"
                    | "transcript"
                    | "subagent-transcript"
                    | "subagents"
                    | "pong"
                    | "error"
            )
        )
}

pub(crate) async fn send(sender: &mut Sender, value: Value) -> anyhow::Result<()> {
    if !allows_nearby_json(sender, &value) {
        return Ok(());
    }
    sender.deliver(0, value.to_string().into_bytes()).await
}

async fn feed_json(sender: &mut Sender, value: Value) -> anyhow::Result<()> {
    if !allows_nearby_json(sender, &value) {
        return Ok(());
    }
    sender.feed(0, value.to_string().into_bytes()).await
}

fn encode_output_header(sequence: u64, capacity: usize) -> Vec<u8> {
    let mut data = Vec::with_capacity(9 + capacity);
    data.push(0x11);
    data.extend_from_slice(&sequence.to_be_bytes());
    data
}

fn update_output_sequence(raw: &mut [u8], sequence: u64) {
    raw[1..9].copy_from_slice(&sequence.to_be_bytes());
}

/// 回放裡記著的一次改大小：序號 `after` 那一框之後 PTY 是這個大小（後端記下改大小之前的頁面不認得，不理它）。
async fn feed_resize(sender: &mut Sender, size: Resize) -> anyhow::Result<()> {
    let message = json!({"type":"resize","after":size.after,"cols":size.cols,"rows":size.rows});
    feed_json(sender, message).await
}

#[derive(Debug, PartialEq, Eq)]
enum ReplayItem {
    Resize(Resize),
    Output { sequence: u64, raw: Vec<u8> },
}

/// 依序合併中間沒有 `Resize` 邊界的連續回放輸出訊框（每框上限 `COALESCE_LIMIT`，序號取合併後最後一框，
/// 與用戶端 `_cursor = frame.sequence` 及 `Resize.after` 核對完全一致）。
/// 初次回放保留第一框不合併（`keep_first_unmerged`），確保用戶端若在收到 `size` 前斷線，`_dropEarly`
/// 以 `first - 1` 回退游標時不會漏掉第一批被合併的訊框。
struct CoalescedReplay<F: Iterator<Item = Frame>, S: Iterator<Item = Resize>> {
    frames: std::iter::Peekable<F>,
    sizes: std::iter::Peekable<S>,
    keep_first_unmerged: bool,
    merge_after: u64,
}

impl<F: Iterator<Item = Frame>, S: Iterator<Item = Resize>> CoalescedReplay<F, S> {
    fn new(
        frames: impl IntoIterator<Item = Frame, IntoIter = F>,
        sizes: impl IntoIterator<Item = Resize, IntoIter = S>,
        keep_first_unmerged: bool,
        merge_after: u64,
    ) -> Self {
        Self {
            frames: frames.into_iter().peekable(),
            sizes: sizes.into_iter().peekable(),
            keep_first_unmerged,
            merge_after,
        }
    }
}

impl<F: Iterator<Item = Frame>, S: Iterator<Item = Resize>> Iterator for CoalescedReplay<F, S> {
    type Item = ReplayItem;

    fn next(&mut self) -> Option<Self::Item> {
        if let Some(frame) = self.frames.peek() {
            if let Some(size) = self.sizes.next_if(|size| size.after < frame.sequence) {
                return Some(ReplayItem::Resize(size));
            }
        } else {
            return self.sizes.next().map(ReplayItem::Resize);
        }
        let frame = self.frames.next()?;
        let mut sequence = frame.sequence;
        let unmerged = self.keep_first_unmerged || sequence <= self.merge_after;
        self.keep_first_unmerged = false;
        let mut raw = encode_output_header(sequence, frame.data.len());
        raw.extend_from_slice(&frame.data);
        drop(frame);
        if !unmerged {
            while let Some(next) = self.frames.peek() {
                if self
                    .sizes
                    .peek()
                    .is_some_and(|size| size.after < next.sequence)
                {
                    break;
                }
                if (raw.len() - 9) + next.data.len() > COALESCE_LIMIT {
                    break;
                }
                let next = self.frames.next().unwrap();
                sequence = next.sequence;
                raw.extend_from_slice(&next.data);
            }
            update_output_sequence(&mut raw, sequence);
        }
        Some(ReplayItem::Output { sequence, raw })
    }
}
struct Attachment {
    session: Arc<Runtime>,
    id: String,
}
impl Drop for Attachment {
    fn drop(&mut self) {
        self.session.leave(&self.id);
        // 離開的頁面不再參與終端尺寸的協商；若它原本決定尺寸，稍後才縮小。
        if self.session.view(&self.id, None) {
            defer_settle(&self.session);
        }
    }
}
/// 決定尺寸的頁面離開後等 10 秒再縮小，期間回來就不必重排。
fn defer_settle(session: &Arc<Runtime>) {
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        let session = Arc::clone(session);
        handle.spawn(async move {
            tokio::time::sleep(Duration::from_secs(10)).await;
            session.settle();
        });
    }
}
async fn feed_control(sender: &mut Sender, attachment: &Attachment) -> anyhow::Result<()> {
    let (mine, occupied, reserved) = attachment.session.control_state(&attachment.id);
    feed_json(
        sender,
        json!({"type":"control","mine":mine,"occupied":occupied,"reserved":reserved}),
    )
    .await
}

enum Step {
    Continue,
    Break,
}

async fn feed_non_output_event(
    sender: &mut Sender,
    attachment: &Attachment,
    event: Event,
) -> anyhow::Result<Step> {
    match event {
        Event::Output(_) => unreachable!(),
        Event::Control => {
            feed_control(sender, attachment).await?;
            feed_json(sender, attachment.session.devices_message()).await?;
        }
        Event::Devices => {
            feed_json(sender, attachment.session.devices_message()).await?;
        }
        Event::Kick(target) => {
            if target == attachment.id {
                feed_json(
                    sender,
                    json!({"type":"error","code":"kicked","message":"这个页面已在另一台设备上断开"}),
                )
                .await?;
                sender.flush().await?;
                return Ok(Step::Break);
            }
        }
        // 同一頁已重新連上（見 `Runtime::attend`）：這一條是網路斷掉時留下的，直接斷開。
        Event::Replaced(target) => {
            if target == attachment.id {
                sender.flush().await?;
                return Ok(Step::Break);
            }
        }
        // 照事件帶著的大小（改的那一刻的）：之後又改了也不會把前面的輸出照後來的大小解析。
        Event::Resize { cols, rows } => {
            feed_json(sender, json!({"type":"size","cols":cols,"rows":rows})).await?;
        }
        Event::Status => {
            let info = attachment.session.info.lock().unwrap().clone();
            feed_json(
                sender,
                json!({"type":"status","status":info.status,"exitCode":info.exit_code}),
            )
            .await?;
        }
        Event::Error(message) => {
            feed_json(
                sender,
                json!({"type":"error","code":"replay_error","message":message}),
            )
            .await?;
        }
        Event::Screen => {
            feed_json(sender, attachment.session.screen_message()).await?;
        }
    }
    Ok(Step::Continue)
}

// 持回放鎖訂閱，記住另一條連線能立即取到的最後序號；不能等傳送時才看還有幾個人。
fn subscribe(
    events: &tokio::sync::broadcast::Sender<Event>,
    merge_after: &AtomicU64,
    latest: u64,
) -> tokio::sync::broadcast::Receiver<Event> {
    let rx = events.subscribe();
    if events.receiver_count() > 1 {
        merge_after.store(latest, Ordering::Release);
    }
    rx
}

// 回放鎖內一起取快照與訂閱。舊佇列中的大小沒有序號，不能靠輸出游標去重。
fn catch_up(
    journal: &crate::replay::Journal,
    after: u64,
    events: &tokio::sync::broadcast::Sender<Event>,
) -> (
    crate::replay::Batch,
    tokio::sync::broadcast::Receiver<Event>,
) {
    (journal.after(after), events.subscribe())
}

/// 廣播通道落後（`RecvError::Lagged`）時原地從回放補齊遺漏的輸出與改大小，不斷開 WebSocket；
/// 僅在回放環形緩衝已被超過 8 MiB 新輸出覆寫（`catchup.gap`）或此附著已被移除時才要求重連。
async fn recover_lagged(
    sender: &mut Sender,
    attachment: &Attachment,
    cursor: &mut u64,
    events: &mut tokio::sync::broadcast::Receiver<Event>,
) -> anyhow::Result<Step> {
    if !attachment.session.has_attendee(&attachment.id) {
        sender.flush().await?;
        return Ok(Step::Break);
    }
    let after = *cursor;
    let session = Arc::clone(&attachment.session);
    let (catchup, (cols, rows), info, pending) = tokio::task::spawn_blocking(move || {
        let journal = session.journal.lock().unwrap();
        let size = *session.size.lock().unwrap();
        let (catchup, pending) = catch_up(&journal, after, &session.events);
        let info = session.info.lock().unwrap().clone();
        (catchup, size, info, pending)
    })
    .await?;
    *events = pending;
    // 舊佇列可能也有斷開通知，換好訂閱再核對一次。
    if !attachment.session.has_attendee(&attachment.id) {
        sender.flush().await?;
        return Ok(Step::Break);
    }
    if catchup.gap {
        feed_json(sender, json!({"type":"resync_required"})).await?;
        sender.flush().await?;
        return Ok(Step::Break);
    }
    if !catchup.frames.is_empty() {
        let merge_after = attachment.session.merge_after.load(Ordering::Acquire);
        for item in CoalescedReplay::new(catchup.frames, catchup.sizes, false, merge_after) {
            match item {
                ReplayItem::Resize(size) => feed_resize(sender, size).await?,
                ReplayItem::Output { sequence, raw } => {
                    sender.feed(1, raw).await?;
                    *cursor = sequence;
                }
            }
        }
    }
    *cursor = (*cursor).max(catchup.latest);
    feed_json(sender, json!({"type":"size","cols":cols,"rows":rows})).await?;
    feed_control(sender, attachment).await?;
    feed_json(sender, attachment.session.devices_message()).await?;
    feed_json(
        sender,
        json!({"type":"status","status":info.status,"exitCode":info.exit_code}),
    )
    .await?;
    feed_json(sender, attachment.session.screen_message()).await?;
    sender.flush().await?;
    Ok(Step::Continue)
}

async fn handle(
    socket: WebSocket,
    state: Arc<AppState>,
    id: String,
    agent: Option<String>,
    relayed_header: bool,
    nearby: Option<crate::http::nearby::Link>,
    first_permit: Option<crate::http::nearby::Lease>,
) -> anyhow::Result<()> {
    let (sink, mut receiver) = socket.split();
    let mut sender = Sender::new(sink);
    let first = timeout(Duration::from_secs(5), receiver.next()).await?;
    let auth = match first {
        Some(Ok(Message::Text(text))) => serde_json::from_str::<Auth>(&text).ok(),
        _ => None,
    };
    let token = auth
        .as_ref()
        .filter(|v| v.r#type == "auth")
        .map(|v| v.token.as_str());
    let (credential, _slot) = if let Some(l) = &nearby {
        match l
            .authenticate(token.unwrap_or(""), &state.store, true)
            .await
        {
            Ok((c, permit, _)) => (Some(c), Some(permit)),
            Err(crate::http::nearby::Failure::Busy) => {
                crate::stream::busy(&mut sender).await?;
                return Ok(());
            }
            Err(_) => (None, None),
        }
    } else {
        (token.and_then(|t| state.store.authenticate(t)), None)
    };
    drop(first_permit);
    let Some(credential) = credential else {
        send(
            &mut sender,
            json!({"type":"error","code":"unauthorized","message":"访问凭据无效或已被撤销"}),
        )
        .await?;
        sender.close().await?;
        return Ok(());
    };
    if auth.as_ref().unwrap().deflate {
        sender.compress();
    }
    let after = auth.as_ref().unwrap().after;
    let acquire = auth.as_ref().unwrap().acquire == Some(true);
    let tail = auth.as_ref().unwrap().tail.filter(|_| after == 0);
    let tail_lines = auth.as_ref().unwrap().tail_lines.unwrap_or(u64::MAX);
    let client = auth
        .as_ref()
        .unwrap()
        .client
        .as_deref()
        .and_then(client_label);
    let page = auth.as_ref().unwrap().page.as_deref().and_then(page_key);
    let owner_key = auth
        .as_ref()
        .unwrap()
        .owner_key
        .as_deref()
        .and_then(page_key);
    // 僅在帶有中轉標頭（`x-tap-code-relay: 1`）時採信 `Auth.relay`：瀏覽器直連不可自訂此標頭；
    // 無論中轉以配對裝置憑據或訪問憑據連上，都能分開經同一中轉的各裝置。
    let relay_source = relayed_header
        .then(|| {
            auth.as_ref().unwrap().relay.as_ref().and_then(|relay| {
                Some((
                    page_key(&relay.device)?,
                    relay.name.as_deref().and_then(client_label),
                ))
            })
        })
        .flatten();
    drop(auth);
    let runtime = match state.sessions.find(&id) {
        Ok(runtime) => runtime,
        Err(_) => {
            send(
                &mut sender,
                json!({"type":"error","code":"not_found","message":"会话或回放不可用"}),
            )
            .await?;
            return Ok(());
        }
    };
    let attachment = Attachment {
        session: runtime,
        id: Uuid::new_v4().to_string(),
    };
    // 已結束的會話的輸出不在記憶體裡，要從檔案讀（最多 8 MB）：放到可以等檔案的執行緒做。在回放的鎖裡訂閱、讀現在的
    // 大小：輸出與改大小都在這個鎖裡送出事件，之後收到的正好接在這一份回放後面，不重複也不漏。
    let session = Arc::clone(&attachment.session);
    let (batch, mut events, (cols, rows)) = tokio::task::spawn_blocking(move || {
        let journal = session.journal.lock().unwrap();
        let events = subscribe(&session.events, &session.merge_after, journal.latest());
        let size = *session.size.lock().unwrap();
        let batch = match tail {
            Some(bytes) => journal.tail(bytes, tail_lines),
            None => journal.after(after),
        };
        (batch, events, size)
    })
    .await?;
    // 列進會話的「设备」（訂閱之後才列：自己也會收到更新後的清單）；正在看沒有等頁面自己回報。在送回放、輸入權之前列：
    // 同一頁網路斷掉時留下的舊連線在這裡換掉，它握著的輸入權交過來，下面送的第一則輸入權就是這一條的。
    let name = state
        .store
        .credential_name(&credential)
        .unwrap_or_else(|| "未命名设备".into());
    // 經中轉的：原裝置的名稱照中轉那台給的，`via` 寫中轉那台在這裡的名稱（它的憑據名稱）。
    let relayed = relay_source.map(|(device, original)| crate::sessions::Relayed {
        device,
        name: original,
        via: name.clone(),
    });
    attachment.session.attend_from_with_acquire(
        Attendee {
            id: attachment.id.clone(),
            device: credential.id.clone(),
            name,
            agent,
            client,
            active: false,
            since: crate::storage::now(),
            page,
            owner_key,
        },
        relayed,
        acquire,
    );
    let info = attachment.session.info.lock().unwrap().clone();
    let mut attached = json!({
        "type": "attached",
        "session": info,
        "attachmentId": attachment.id,
        "latest": batch.latest,
        "first": batch.first,
    });
    if !batch.modes.is_empty() {
        attached["modes"] = Value::String(batch.modes);
    }
    feed_json(&mut sender, attached).await?;
    if batch.gap {
        feed_json(&mut sender,json!({"type":"gap","first":batch.first,"latest":batch.latest,"message":"终端较早的输出没有保留，下面从还留着的部分接着显示"})).await?;
    }
    let mut cursor = batch.latest;
    // 回放裡記著的改大小（replay.rs 的 `Resize`）照位置夾在輸出之間送：先是第一框那時的大小，之後每一次都在它記著的
    // 那一框後面。中間無改大小的連續輸出合併至 32 KiB 並經 `feed` 批次送出，送一框放一框，最後統一 `flush`。
    for item in CoalescedReplay::new(batch.frames, batch.sizes, true, 0) {
        match item {
            ReplayItem::Resize(size) => feed_resize(&mut sender, size).await?,
            ReplayItem::Output { raw, .. } => sender.feed(1, raw).await?,
        }
    }
    feed_json(&mut sender, json!({"type":"size","cols":cols,"rows":rows})).await?;
    feed_control(&mut sender, &attachment).await?;
    feed_json(
        &mut sender,
        json!({"type":"status","status":info.status,"exitCode":info.exit_code}),
    )
    .await?;
    // 退路卡片的等待區域（CLI 等你時的畫面原文）只經這個會話自己的串流送：接上時送一次，之後變了再送（`Event::Screen`）。
    feed_json(&mut sender, attachment.session.screen_message()).await?;
    sender.flush().await?;
    let token_id = credential.id;
    let mut interval = tokio::time::interval(Duration::from_secs(2));
    let mut shutdown = state.shutdown.subscribe();
    let mut last_input = 0u32;
    // 輸入照收到的順序一個一個寫（在另一個工作裡，會話的輸入入口被別的訊息占著時要等）；
    // 這條迴圈照樣轉送輸出，寫完的確認或錯誤再從 `replies` 送回頁面。
    let (inputs, replies) = input_worker(
        Arc::clone(&state),
        id.clone(),
        Arc::clone(&attachment.session),
        attachment.id.clone(),
    );
    let mut replies = replies;
    loop {
        tokio::select! {
            reply=replies.recv()=>match reply{
                Some(reply)=>send(&mut sender,reply).await?,
                None=>break,
            },
            _=shutdown.changed()=>break,
            _=interval.tick()=>{
                if !state.store.credential_exists(&token_id){send(&mut sender,json!({"type":"error","code":"unauthorized","message":"访问凭据已被撤销"})).await?;break;}
                // A protocol heartbeat also detects dead mobile connections.
                sender.raw(Message::Ping(Vec::new().into())).await?;
            }
            event=events.recv()=>match event{
                Ok(Event::Output(frame))=>{
                    let mut current:Option<(u64,Vec<u8>)>=None;
                    let mut total_fed=0usize;
                    if frame.sequence>cursor{
                        let mut raw=encode_output_header(frame.sequence,frame.data.len());
                        raw.extend_from_slice(&frame.data);
                        cursor=frame.sequence;
                        current=Some((frame.sequence,raw));
                    }
                    let mut step=Step::Continue;
                    let mut lagged=false;
                    while total_fed<LIVE_BURST_LIMIT{
                        match events.try_recv(){
                            Ok(Event::Output(next))=>{
                                if next.sequence<=cursor{continue;}
                                cursor=next.sequence;
                                if let Some((seq,raw))=&mut current{
                                    if *seq>attachment.session.merge_after.load(Ordering::Acquire)&&(raw.len()-9)+next.data.len()<=COALESCE_LIMIT{
                                        *seq=next.sequence;
                                        raw.extend_from_slice(&next.data);
                                        continue;
                                    }
                                    update_output_sequence(raw,*seq);
                                    let finished=std::mem::take(raw);
                                    total_fed+=finished.len()-9;
                                    sender.feed(1,finished).await?;
                                }
                                let mut raw=encode_output_header(next.sequence,next.data.len());
                                raw.extend_from_slice(&next.data);
                                current=Some((next.sequence,raw));
                            }
                            Ok(other)=>{
                                if let Some((seq,mut raw))=current.take(){
                                    update_output_sequence(&mut raw,seq);
                                    total_fed+=raw.len()-9;
                                    sender.feed(1,raw).await?;
                                }
                                step=feed_non_output_event(&mut sender,&attachment,other).await?;
                                if matches!(step,Step::Break){break;}
                            }
                            Err(tokio::sync::broadcast::error::TryRecvError::Empty)
                            |Err(tokio::sync::broadcast::error::TryRecvError::Closed)=>break,
                            Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))=>{
                                lagged=true;
                                break;
                            }
                        }
                    }
                    if let Some((seq,mut raw))=current.take(){
                        update_output_sequence(&mut raw,seq);
                        sender.feed(1,raw).await?;
                    }
                    if matches!(step,Step::Break){break;}
                    if lagged{
                        if matches!(recover_lagged(&mut sender,&attachment,&mut cursor,&mut events).await?,Step::Break){
                            break;
                        }
                    }else{
                        sender.flush().await?;
                    }
                }
                Ok(other)=>{
                    let step=feed_non_output_event(&mut sender,&attachment,other).await?;
                    if matches!(step,Step::Break){break;}
                    sender.flush().await?;
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_))=>{
                    if matches!(recover_lagged(&mut sender,&attachment,&mut cursor,&mut events).await?,Step::Break){
                        break;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed)=>{
                    send(&mut sender,json!({"type":"resync_required"})).await?;
                    break;
                }
            },
            message=receiver.next()=>match message{
                Some(Ok(Message::Binary(data)))=>{
                    if data.len()<5 || data[0]!=1 || data.len()>64*1024{send(&mut sender,json!({"type":"error","code":"invalid_input","message":"输入帧无效"})).await?;continue;}
                    if !state.store.credential_exists(&token_id){break;}
                    let input_id=u32::from_be_bytes(data[1..5].try_into()?);
                    if input_id<=last_input{send(&mut sender,json!({"type":"error","code":"duplicate_input","message":"重复输入未执行"})).await?;continue;}
                    last_input=input_id;
                    let _=inputs.send(Input::Keys{id:input_id,data:data[5..].to_vec(),ticket:attachment.session.handover_ticket()});
                }
                Some(Ok(Message::Text(text)))=>{
                    if !state.store.credential_exists(&token_id){break;}
                    let value:Value=match serde_json::from_str(&text){Ok(value)=>value,Err(_)=>continue};
                    match value["type"].as_str(){
                        // 頁面送出的一則訊息（對話頁的輸入卡）：跟排隊、插入當前回合走同一個輸入入口。
                        Some("submit")=>{
                            let Some(id)=value["id"].as_u64().and_then(|id|u32::try_from(id).ok()) else{continue};
                            let text=value["text"].as_str().unwrap_or_default();
                            if text.len()>64*1024{send(&mut sender,json!({"type":"error","code":"invalid_input","message":"单次输入过长，请缩短后发送","id":id})).await?;continue;}
                            if id<=last_input{send(&mut sender,json!({"type":"error","code":"duplicate_input","message":"重复输入未执行","id":id})).await?;continue;}
                            last_input=id;
                            let _=inputs.send(Input::Message{id,text:text.to_string(),enter:value["enter"].as_bool().unwrap_or(true),ticket:attachment.session.handover_ticket()});
                        }
                        Some("acquire")=>attachment.session.claim_control(&attachment.id,false),
                        Some("takeover")=>attachment.session.claim_control(&attachment.id,true),
                        // 這個頁面正在看（分頁選中、頁面在前景）或沒在看這個會話：會話的「设备」寫出來。
                        Some("presence")=>attachment.session.presence(&attachment.id,value["active"].as_bool().unwrap_or(false)),
                        // 在「设备」裡斷開另一個頁面（不用的、忘了關的）；自己不斷自己。
                        Some("kick")=>{
                            let target=value["id"].as_str().unwrap_or_default();
                            attachment.session.kick(&attachment.id,target);
                        }
                        // 喚醒探測：手機從背景回來時確認連線仍然有效。
                        Some("ping")=>send(&mut sender,json!({"type":"pong"})).await?,
                        Some("seen")=>{
                            if attachment.session.clear_attention(){state.sessions.changed.notify_waiters();}
                        }
                        // 這個頁面是否正在看終端畫面，以及它剛好塞滿的欄列數；PTY 取所有在看的頁面中最小的。
                        Some("view")=>{
                            let size=if value["active"].as_bool()==Some(true){
                                value["cols"].as_u64().zip(value["rows"].as_u64()).filter(|(cols,rows)|*cols<=500&&*rows<=300).map(|(cols,rows)|(cols as u16,rows as u16))
                            }else{None};
                            if attachment.session.view(&attachment.id,size){defer_settle(&attachment.session);}
                        }
                        Some("resize")=>{
                            let size=value["cols"].as_u64().zip(value["rows"].as_u64()).filter(|(cols,rows)|*cols<=500&&*rows<=300);
                            if let Some((cols,rows))=size{let _=attachment.session.resize(&attachment.id,cols as u16,rows as u16);}
                        }
                        _=>{}
                    }
                }
                Some(Ok(Message::Ping(data)))=>{sender.raw(Message::Pong(data)).await?;}
                Some(Ok(Message::Pong(_)))=>{},
                _=>break,
            }
        }
    }
    let _ = sender.close().await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_page_says_what_it_is_in_a_short_clean_label() {
        assert_eq!(client_label(" 主屏幕 App ").as_deref(), Some("主屏幕 App"));
        assert_eq!(client_label("Tap\nCode").as_deref(), Some("TapCode"));
        assert_eq!(client_label("   "), None);
        assert_eq!(client_label(&"长".repeat(60)).unwrap().chars().count(), 40);
        // 舊的頁面不送：登入訊息照樣讀得懂。
        let auth: Auth = serde_json::from_str(r#"{"type":"auth","token":"t"}"#).unwrap();
        assert!(auth.client.is_none());
        assert!(auth.page.is_none());
    }

    #[test]
    fn the_page_key_is_a_short_plain_word_or_nothing() {
        let uuid = "0f8c1d2e-3b4a-4c5d-8e6f-7a8b9c0d1e2f";
        assert_eq!(page_key(uuid).as_deref(), Some(uuid));
        assert_eq!(page_key("tab_1").as_deref(), Some("tab_1"));
        // 其他的字、太長、空的都當成沒帶（照舊的頁面處理），不改寫成別的。
        for bad in ["", "页面", "a b", "a/b", "a\nb", &"x".repeat(65)] {
            assert!(page_key(bad).is_none(), "{bad:?}");
        }
        let auth: Auth =
            serde_json::from_str(&format!(r#"{{"type":"auth","token":"t","page":"{uuid}"}}"#))
                .unwrap();
        assert_eq!(auth.page.as_deref(), Some(uuid));
        assert!(auth.relay.is_none());
        // 經中轉時，中轉那台另寫原裝置的識別與名稱。
        let auth: Auth = serde_json::from_str(
            r#"{"type":"auth","token":"t","relay":{"device":"0a1b2c","name":"iPhone"}}"#,
        )
        .unwrap();
        let relay = auth.relay.unwrap();
        assert_eq!(relay.device, "0a1b2c");
        assert_eq!(relay.name.as_deref(), Some("iPhone"));
    }

    #[test]
    fn packed_messages_decode_one_by_one_from_the_shared_stream() {
        let mut deflate = flate2::Compress::new(flate2::Compression::default(), false);
        let mut inflate = flate2::Decompress::new(false);
        let snapshot =
            r#"{"type":"session","session":{"id":"a","title":"修复登录页","status":"running"}}"#
                .as_bytes();
        let messages: [&[u8]; 3] = [snapshot, snapshot, &[b'x'; 50_000]];
        let mut sizes = Vec::new();
        for (index, message) in messages.iter().enumerate() {
            let packed = pack(&mut deflate, (index == 2) as u8, message).unwrap();
            assert_eq!(packed[0], 0x5A);
            assert_eq!(packed[1], (index == 2) as u8);
            let length = u32::from_be_bytes(packed[2..6].try_into().unwrap()) as usize;
            assert_eq!(length, message.len());
            // 只拿到這一段就能解出整則（不必等下一則）。
            let mut out = Vec::with_capacity(length + 64);
            inflate
                .decompress_vec(&packed[6..], &mut out, flate2::FlushDecompress::Sync)
                .unwrap();
            assert_eq!(out, *message);
            sizes.push(packed.len());
        }
        // 共用前面的內容：第二則一樣的快照只剩幾個位元組；一長串重複的字也很小。
        assert!(sizes[1] < 40 && sizes[1] * 3 < sizes[0], "{sizes:?}");
        assert!(sizes[2] < 200, "{sizes:?}");
    }

    #[test]
    fn auth_parses_optional_zero_rtt_acquire_flag() {
        let legacy: Auth = serde_json::from_str(r#"{"type":"auth","token":"t"}"#).unwrap();
        assert_eq!(legacy.acquire, None);
        let null_flag: Auth =
            serde_json::from_str(r#"{"type":"auth","token":"t","acquire":null}"#).unwrap();
        assert_eq!(null_flag.acquire, None);
        let false_flag: Auth =
            serde_json::from_str(r#"{"type":"auth","token":"t","acquire":false}"#).unwrap();
        assert_eq!(false_flag.acquire, Some(false));
        let true_flag: Auth =
            serde_json::from_str(r#"{"type":"auth","token":"t","acquire":true}"#).unwrap();
        assert_eq!(true_flag.acquire, Some(true));
    }

    #[test]
    fn adopted_boundary_survives_second_receiver_closing() {
        let tmp = tempfile::tempdir().unwrap();
        let mut journal = crate::replay::Journal::open(tmp.path(), 4096, 8192).unwrap();
        let (tx, _primary) = tokio::sync::broadcast::channel::<Event>(4);
        for b in 1..=2 {
            journal.append(&[b]).unwrap();
        }
        let floor = AtomicU64::new(0);
        let fetch = subscribe(&tx, &floor, journal.latest());
        let adopted = journal.latest();
        drop(fetch);
        for b in 3..=5 {
            journal.append(&[b]).unwrap();
        }
        let batch = journal.after(0);
        let mut output = vec![1, 2];
        let mut ends = vec![];
        for item in CoalescedReplay::new(
            batch.frames,
            batch.sizes,
            false,
            floor.load(Ordering::Acquire),
        ) {
            if let ReplayItem::Output { sequence, raw } = item {
                ends.push(sequence);
                if sequence > adopted {
                    output.extend_from_slice(&raw[9..]);
                }
            }
        }
        assert_eq!(output, [1, 2, 3, 4, 5]);
        assert!(ends.contains(&2) && ends.last() == Some(&5) && ends.len() < 5);
    }

    #[test]
    fn lag_recovery_keeps_only_events_after_snapshot() {
        let tmp = tempfile::tempdir().unwrap();
        let mut journal = crate::replay::Journal::open(tmp.path(), 4096, 8192).unwrap();
        let (tx, mut rx) = tokio::sync::broadcast::channel(4);
        for cols in 80..83 {
            journal.resized(cols, 24).unwrap();
            assert!(tx.send(Event::Resize { cols, rows: 24 }).is_ok());
            assert!(tx
                .send(Event::Output(journal.append(&[cols as u8]).unwrap()))
                .is_ok());
        }
        assert!(matches!(
            rx.try_recv(),
            Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_))
        ));
        let (batch, mut rx) = catch_up(&journal, 0, &tx);
        assert_eq!(batch.latest, 3);
        assert!(tx
            .send(Event::Resize {
                cols: 100,
                rows: 25
            })
            .is_ok());
        assert!(matches!(
            rx.try_recv(),
            Ok(Event::Resize {
                cols: 100,
                rows: 25
            })
        ));
    }

    #[test]
    fn coalesced_replay_merges_contiguous_frames_without_crossing_resize_boundaries() {
        let frame = |sequence: u64, data: &[u8]| Frame {
            sequence,
            data: data.to_vec(),
        };
        let resize = |after: u64, cols: u16, rows: u16| Resize { after, cols, rows };
        let decode = |item: ReplayItem| match item {
            ReplayItem::Resize(r) => (0, Some(r), Vec::new()),
            ReplayItem::Output { sequence, raw } => {
                assert_eq!(raw[0], 0x11);
                let header_seq = u64::from_be_bytes(raw[1..9].try_into().unwrap());
                assert_eq!(header_seq, sequence);
                (sequence, None, raw[9..].to_vec())
            }
        };

        // 初次回放：第 1 框保持獨立以保護斷線游標回退，第 2 框停在 Resize(after=2) 前，第 3–5 框合併為單框（seq=5），最後緊跟 Resize(after=5)。
        let items: Vec<_> = CoalescedReplay::new(
            vec![
                frame(1, b"a"),
                frame(2, b"b"),
                frame(3, b"c"),
                frame(4, b"d"),
                frame(5, b"e"),
            ],
            vec![resize(0, 80, 24), resize(2, 100, 30), resize(5, 120, 40)],
            true,
            0,
        )
        .map(decode)
        .collect();
        assert_eq!(
            items,
            vec![
                (0, Some(resize(0, 80, 24)), Vec::new()),
                (1, None, b"a".to_vec()),
                (2, None, b"b".to_vec()),
                (0, Some(resize(2, 100, 30)), Vec::new()),
                (5, None, b"cde".to_vec()),
                (0, Some(resize(5, 120, 40)), Vec::new()),
            ]
        );

        // 超過 32 KiB 合併上限時自動分段，單框本身大於 32 KiB 時亦原樣送出。
        let chunk_20k = vec![b'x'; 20 * 1024];
        let chunk_48k = vec![b'y'; 48 * 1024];
        let large_items: Vec<_> = CoalescedReplay::new(
            vec![
                frame(10, &chunk_20k),
                frame(11, &chunk_20k),
                frame(12, &chunk_48k),
                frame(13, b"!"),
            ],
            Vec::new(),
            false,
            0,
        )
        .map(decode)
        .collect();
        assert_eq!(large_items.len(), 4);
        assert_eq!(large_items[0].0, 10);
        assert_eq!(large_items[1].0, 11);
        assert_eq!(large_items[2].0, 12);
        assert_eq!(large_items[2].2.len(), 48 * 1024);
        assert_eq!(large_items[3], (13, None, b"!".to_vec()));
    }
}

pub(crate) async fn busy(sender: &mut Sender) -> anyhow::Result<()> {
    send(
        sender,
        json!({"type":"error","code":"busy","message":"连接繁忙，请重试"}),
    )
    .await?;
    sender
        .raw(Message::Close(Some(axum::extract::ws::CloseFrame {
            code: 1013,
            reason: "busy".into(),
        })))
        .await
}
