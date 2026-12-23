//! 通道兩端（helper 與 A 端的服務）共用的轉送。
//!
//! - 送出佇列（`Outbox`）：一個工作專門把訊息寫到連線上，讀連線的迴圈從不阻塞在寫連線上。佇列關閉（全部的
//!   傳送端都放掉）時才 `finish`：Unix stream 半關閉寫的那一半，WebSocket 送 Close。背景工作（訊號、父程序
//!   監看）只拿弱參照（`WeakOutbox`），不會擋住收尾。
//! - 送出額度（`Credit`）：對方宣告的接收窗口，收到 WINDOW 才補回。
//! - 接收帳（`Inbound`）：自己宣告的窗口；收到的未確認資料超過窗口就是協定錯誤。
//! - 本機的寫出（`Sink`）與讀入（`source`）各一個工作：寫管線卡住時，讀連線的迴圈照樣處理 WINDOW；資料寫進
//!   管線之後才回 WINDOW。

use super::frame::{self, Frame, MAX_DATA};
use std::{
    collections::VecDeque,
    future::Future,
    io,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, Notify, Semaphore},
    task::JoinHandle,
};

/// 讀對方送來的訊息；在訊息之間碰到結尾時傳回 `None`。
pub trait FrameRead: Send {
    fn recv(&mut self) -> impl Future<Output = io::Result<Option<Frame>>> + Send;
}

/// 送訊息給對方；`finish` 表示之後不再送。
pub trait FrameWrite: Send + 'static {
    fn send(&mut self, frame: Frame) -> impl Future<Output = io::Result<()>> + Send;
    fn finish(&mut self) -> impl Future<Output = io::Result<()>> + Send;
    fn heartbeat(&mut self) -> impl Future<Output = io::Result<()>> + Send {
        std::future::ready(Ok(()))
    }
}

/// Unix stream 的讀取那一半（每框前面有長度）。
pub struct StreamRead<R>(pub R);

impl<R: AsyncRead + Unpin + Send> FrameRead for StreamRead<R> {
    async fn recv(&mut self) -> io::Result<Option<Frame>> {
        frame::read_frame(&mut self.0).await
    }
}

/// Unix stream 的寫入那一半；`finish` 是半關閉（shutdown 寫的那一半）。
pub struct StreamWrite<W>(pub W);

impl<W: AsyncWrite + Unpin + Send + 'static> FrameWrite for StreamWrite<W> {
    async fn send(&mut self, frame: Frame) -> io::Result<()> {
        frame::write_frame(&mut self.0, &frame).await
    }

    async fn finish(&mut self) -> io::Result<()> {
        self.0.shutdown().await
    }
}

/// 讀連線的工作：一則一則讀出來放進有界的佇列。`select!` 的迴圈裡不能直接等 `recv`（讀到一半被別的分支打斷，
/// 已讀的位元組就丟了），改等這個佇列。佇列滿時暫停讀連線，對方送得再快也只佔有限的記憶體。
pub struct Inbox {
    rx: mpsc::Receiver<io::Result<Frame>>,
    task: JoinHandle<()>,
}

impl Inbox {
    pub fn spawn<R: FrameRead + 'static>(mut reader: R) -> Self {
        let (tx, rx) = mpsc::channel(64);
        let task = tokio::spawn(async move {
            loop {
                match reader.recv().await {
                    Ok(Some(frame)) => {
                        if tx.send(Ok(frame)).await.is_err() {
                            return;
                        }
                    }
                    Ok(None) => return,
                    Err(error) => {
                        let _ = tx.send(Err(error)).await;
                        return;
                    }
                }
            }
        });
        Self { rx, task }
    }

    /// 下一則；連線已結束時是 `None`。
    pub async fn recv(&mut self) -> Option<io::Result<Frame>> {
        self.rx.recv().await
    }

    /// 收尾：自己的送出佇列已關閉（`finish` 已送出）之後，繼續讀到對方也關閉，最多 `limit`。不讀完就直接關閉
    /// TCP 時，核心會因為還有沒讀的資料送 RST，對方還沒讀到的最後幾則（EXIT）會一起被丟掉。
    pub async fn drain(mut self, limit: Duration) {
        let _ =
            tokio::time::timeout(limit, async { while self.rx.recv().await.is_some() {} }).await;
        self.task.abort();
    }
}

impl Drop for Inbox {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl FrameRead for Inbox {
    async fn recv(&mut self) -> io::Result<Option<Frame>> {
        self.rx.recv().await.transpose()
    }
}

enum QueuedFrame {
    Frame(Frame),
    Window(u32, Inbound),
}

/// 資料有背壓；取消與協定錯誤不需要等資料送完。
#[derive(Clone)]
pub struct Outbox {
    queue: mpsc::Sender<QueuedFrame>,
    stop: mpsc::Sender<Frame>,
}

#[derive(Clone)]
pub struct WeakOutbox {
    queue: mpsc::WeakSender<QueuedFrame>,
    stop: mpsc::WeakSender<Frame>,
}

impl Outbox {
    pub fn send(&self, frame: Frame) -> bool {
        if matches!(frame, Frame::Cancel(_) | Frame::Error(_)) {
            self.stop.try_send(frame).is_ok()
        } else {
            self.queue.try_send(QueuedFrame::Frame(frame)).is_ok()
        }
    }

    pub(super) async fn send_wait(&self, frame: Frame) -> bool {
        self.queue.send(QueuedFrame::Frame(frame)).await.is_ok()
    }

    async fn window(&self, bytes: usize, inbound: Inbound) -> bool {
        self.queue
            .send(QueuedFrame::Window(bytes as u32, inbound))
            .await
            .is_ok()
    }

    pub fn downgrade(&self) -> WeakOutbox {
        WeakOutbox {
            queue: self.queue.downgrade(),
            stop: self.stop.downgrade(),
        }
    }
}

impl WeakOutbox {
    pub fn send(&self, frame: Frame) -> bool {
        if matches!(frame, Frame::Cancel(_) | Frame::Error(_)) {
            self.stop
                .upgrade()
                .is_some_and(|tx| tx.try_send(frame).is_ok())
        } else {
            self.queue
                .upgrade()
                .is_some_and(|tx| tx.try_send(QueuedFrame::Frame(frame)).is_ok())
        }
    }
}

/// 開一個工作把佇列裡的訊息依序寫到連線上；全部的傳送端都放掉之後 `finish`，工作結束。
pub fn outbox<W: FrameWrite>(mut writer: W) -> (Outbox, JoinHandle<io::Result<()>>) {
    let (queue, mut rx) = mpsc::channel(64);
    let (stop, mut stop_rx) = mpsc::channel(1);
    let task = tokio::spawn(async move {
        let interval = Duration::from_secs(30);
        let mut tick = tokio::time::interval_at(tokio::time::Instant::now() + interval, interval);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                biased;
                Some(frame) = stop_rx.recv() => {
                    writer.send(frame).await?;
                    return writer.finish().await;
                }
                _ = tick.tick() => writer.heartbeat().await?,
                frame = rx.recv() => match frame {
                    Some(QueuedFrame::Frame(frame)) => writer.send(frame).await?,
                    Some(QueuedFrame::Window(bytes, inbound)) => {
                        // 直到真正要寫 WINDOW 才歸還額度，避免不讀回應的對方繼續灌資料。
                        inbound.release(bytes as usize);
                        writer.send(Frame::Window(bytes)).await?;
                    }
                    None => return writer.finish().await,
                }
            }
        }
    });
    (Outbox { queue, stop }, task)
}

/// 送出額度：對方宣告的接收窗口減去送出、還沒確認的位元組數。
#[derive(Clone)]
pub struct Credit {
    permits: Arc<Semaphore>,
    window: usize,
}

impl Credit {
    pub fn new(window: u32) -> Self {
        let window = frame::clamp_window(window) as usize;
        Self {
            permits: Arc::new(Semaphore::new(window)),
            window,
        }
    }

    /// 收到 WINDOW。補回之後超過對方宣告的窗口，表示對方確認了沒送過的資料：協定錯誤，傳回 false。
    pub fn grant(&self, n: u32) -> bool {
        let n = n as usize;
        if self.permits.available_permits().saturating_add(n) > self.window {
            return false;
        }
        self.permits.add_permits(n);
        true
    }

    /// 不再送：讀入的工作把剩下的讀完丟掉後結束。
    pub fn close(&self) {
        self.permits.close();
    }
}

/// 接收帳：自己宣告的窗口與收到、還沒寫進管線的位元組數。
#[derive(Clone)]
pub struct Inbound {
    window: u64,
    outstanding: Arc<AtomicU64>,
}

impl Inbound {
    pub fn new(window: u32) -> Self {
        Self {
            window: u64::from(window),
            outstanding: Arc::new(AtomicU64::new(0)),
        }
    }

    /// 收到 n 位元組；超出自己宣告的窗口時傳回 false（協定錯誤）。
    pub fn receive(&self, n: usize) -> bool {
        let now = self.outstanding.fetch_add(n as u64, Ordering::SeqCst) + n as u64;
        now <= self.window
    }

    fn release(&self, n: usize) {
        self.outstanding.fetch_sub(n as u64, Ordering::SeqCst);
    }
}

/// 最近一次有 DATA（任一方向）的時間，用來判斷閒置。
#[derive(Clone)]
pub struct Activity {
    start: Instant,
    last: Arc<AtomicU64>,
}

impl Default for Activity {
    fn default() -> Self {
        Self {
            start: Instant::now(),
            last: Arc::new(AtomicU64::new(0)),
        }
    }
}

impl Activity {
    pub fn touch(&self) {
        let now = self.start.elapsed().as_millis() as u64;
        self.last.store(now, Ordering::Relaxed);
    }

    pub fn idle(&self) -> Duration {
        let now = self.start.elapsed().as_millis() as u64;
        Duration::from_millis(now.saturating_sub(self.last.load(Ordering::Relaxed)))
    }
}

/// 本機寫出那一頭的狀況。
#[derive(Debug)]
pub enum SinkEvent {
    /// 寫不進去（git 已結束、服務已關閉 stdin）。
    Failed(io::Error),
}

enum SinkItem {
    Data(Vec<u8>),
    Eof,
}

#[derive(Default)]
struct SinkBuffer {
    pending: VecDeque<SinkItem>,
    closed: bool,
}

#[derive(Default)]
struct PipeQueue {
    buffer: Mutex<SinkBuffer>,
    changed: Notify,
}

impl PipeQueue {
    async fn next(&self) -> Option<SinkItem> {
        loop {
            let changed = self.changed.notified();
            {
                let mut buffer = self.buffer.lock().unwrap();
                if let Some(item) = buffer.pending.pop_front() {
                    return Some(item);
                }
                if buffer.closed {
                    return None;
                }
            }
            changed.await;
        }
    }
}

/// 把收到的 DATA 寫進本機的管線（helper 是 git 的 stdout，A 是服務的 stdin），寫進去之後才回 WINDOW。
pub struct Sink {
    queue: Arc<PipeQueue>,
    task: JoinHandle<()>,
}

impl Sink {
    /// `keep_acking`：寫不進去之後是否照樣回 WINDOW、丟掉資料。A 端要（服務先結束、不再讀 stdin 時，helper
    /// 不會卡在等額度，之後照樣收到 EXIT）；helper 不要（git 已不在，直接取消）。
    pub fn spawn<W: AsyncWrite + Unpin + Send + 'static>(
        writer: W,
        outbox: Outbox,
        inbound: Inbound,
        keep_acking: bool,
        events: mpsc::UnboundedSender<SinkEvent>,
    ) -> Self {
        let queue = Arc::new(PipeQueue::default());
        let receive = Arc::clone(&queue);
        let task = tokio::spawn(async move {
            let mut writer = Some(writer);
            while let Some(item) = receive.next().await {
                match item {
                    SinkItem::Data(bytes) => {
                        if let Some(target) = writer.as_mut() {
                            let written = async {
                                target.write_all(&bytes).await?;
                                target.flush().await
                            }
                            .await;
                            if let Err(error) = written {
                                writer = None;
                                let _ = events.send(SinkEvent::Failed(error));
                                if !keep_acking {
                                    return;
                                }
                            }
                        }
                        // 回不了 WINDOW（對方已關閉連線）也要寫完管線：對方送完 EXIT 就關閉連線，在那之前
                        // 送到、還在佇列裡的資料（最多一個窗口）git 或服務仍要讀到，不然 git 讀到不完整的
                        // pack（early EOF）。連線異常中斷時由呼叫端 `abort`。
                        let _ = outbox.window(bytes.len(), inbound.clone()).await;
                    }
                    SinkItem::Eof => {
                        // 關掉管線（放掉寫的那一頭）：服務讀到 stdin 的結尾。
                        if let Some(mut target) = writer.take() {
                            let _ = target.flush().await;
                        }
                    }
                }
            }
        });
        Self { queue, task }
    }

    pub fn data(&self, bytes: Vec<u8>) {
        let mut buffer = self.queue.buffer.lock().unwrap();
        // 把在窗口內積壓的小框合成區塊：每個位元組一框，也不會產生數百萬個佇列項目。
        match buffer.pending.back_mut() {
            Some(SinkItem::Data(tail)) if tail.len() + bytes.len() <= MAX_DATA => {
                tail.extend_from_slice(&bytes)
            }
            _ => buffer.pending.push_back(SinkItem::Data(bytes)),
        }
        self.queue.changed.notify_one();
    }

    pub fn eof(&self) {
        self.queue
            .buffer
            .lock()
            .unwrap()
            .pending
            .push_back(SinkItem::Eof);
        self.queue.changed.notify_one();
    }

    /// 不再有新資料：等已收到的全部寫完（最多 `limit`）。
    pub async fn finish(self, limit: Duration) {
        self.queue.buffer.lock().unwrap().closed = true;
        self.queue.changed.notify_one();
        let mut task = self.task;
        if tokio::time::timeout(limit, &mut task).await.is_err() {
            task.abort();
        }
    }

    /// 直接停下（不等寫完）。
    pub fn abort(self) {
        self.task.abort();
    }
}

/// 本機讀入那一頭的狀況。
#[derive(Debug)]
pub enum SourceEvent {
    /// 讀到結尾，已送出 EOF。
    Eof,
    Failed(io::Error),
}

/// 從本機的管線讀資料（helper 是 git 的 stdin，A 是服務的 stdout），照額度送 DATA；讀到結尾送 EOF。
pub fn source<R: AsyncRead + Unpin + Send + 'static>(
    mut reader: R,
    credit: Credit,
    outbox: Outbox,
    activity: Activity,
    events: mpsc::UnboundedSender<SourceEvent>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut buffer = vec![0u8; MAX_DATA];
        loop {
            // 至少要有 1 個位元組的額度才讀；讀的大小不超過目前的額度。
            let Ok(first) = credit.permits.acquire().await else {
                // 不再送（連線已斷）：剩下的讀完丟掉，服務才不會卡在寫 stdout。
                while matches!(reader.read(&mut buffer).await, Ok(n) if n > 0) {}
                let _ = events.send(SourceEvent::Eof);
                return;
            };
            first.forget();
            let room = 1 + credit.permits.available_permits().min(MAX_DATA - 1);
            let n = match reader.read(&mut buffer[..room]).await {
                Ok(0) => {
                    credit.permits.add_permits(1);
                    outbox.send_wait(Frame::Eof).await;
                    let _ = events.send(SourceEvent::Eof);
                    return;
                }
                Ok(n) => n,
                Err(error) => {
                    let _ = events.send(SourceEvent::Failed(error));
                    return;
                }
            };
            if n > 1 {
                // 額度只會被這個工作用掉，剛才看到的一定還在。
                match credit.permits.acquire_many((n - 1) as u32).await {
                    Ok(rest) => rest.forget(),
                    Err(_) => continue,
                }
            }
            activity.touch();
            if !outbox.send_wait(Frame::Data(buffer[..n].to_vec())).await {
                // 對方已斷開：仍要讀完已開始的 Git 服務輸出（接收批次會用到）。
                while matches!(reader.read(&mut buffer).await, Ok(n) if n > 0) {}
                let _ = events.send(SourceEvent::Eof);
                return;
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credit_refuses_acknowledging_more_than_the_window() {
        let credit = Credit::new(frame::MIN_WINDOW);
        assert!(!credit.grant(1), "還沒送任何資料，不能補回");
        let taken = credit.permits.try_acquire_many(1000).unwrap();
        taken.forget();
        assert!(credit.grant(1000));
        assert!(!credit.grant(1));
    }

    #[test]
    fn inbound_flags_data_beyond_the_window() {
        let inbound = Inbound::new(frame::MIN_WINDOW);
        assert!(inbound.receive(frame::MIN_WINDOW as usize));
        assert!(!inbound.receive(1));
        inbound.release(frame::MIN_WINDOW as usize + 1);
        assert!(inbound.receive(10));
    }

    #[tokio::test]
    async fn source_never_sends_more_than_the_credit() {
        let (queue, mut frames) = mpsc::channel(64);
        let (stop, _stop) = mpsc::channel(1);
        let credit = Credit::new(frame::MIN_WINDOW);
        let (events, _events) = mpsc::unbounded_channel();
        let total = frame::MIN_WINDOW as usize * 3 + 123;
        let task = source(
            std::io::Cursor::new(vec![7u8; total]),
            credit.clone(),
            Outbox { queue, stop },
            Activity::default(),
            events,
        );
        let (mut received, mut rounds, mut eof) = (0usize, 0, false);
        while !eof {
            let mut sent = 0usize;
            while let Ok(Some(frame)) =
                tokio::time::timeout(Duration::from_millis(200), frames.recv()).await
            {
                match frame {
                    QueuedFrame::Frame(Frame::Data(bytes)) => {
                        assert!(bytes.len() <= MAX_DATA);
                        sent += bytes.len();
                    }
                    QueuedFrame::Frame(Frame::Eof) => {
                        eof = true;
                        break;
                    }
                    _ => panic!("不該有其他訊息"),
                }
            }
            // 沒有補回額度時，一輪最多送出一個窗口；第一輪剛好一個窗口。
            assert!(sent <= frame::MIN_WINDOW as usize);
            if rounds == 0 {
                assert_eq!(sent, frame::MIN_WINDOW as usize);
            }
            received += sent;
            if sent > 0 {
                assert!(credit.grant(sent as u32));
            }
            rounds += 1;
            assert!(rounds < 20);
        }
        assert_eq!(received, total);
        task.await.unwrap();
    }

    /// 對方送完 EXIT 就關閉連線，之後回不了 WINDOW：已收到的資料仍要全部寫進管線。helper 這一頭若停在
    /// 第一塊，git 讀到不完整的 pack，報 early EOF（Windows 上 git 讀得慢，佇列裡常積著一整個窗口）。
    #[tokio::test]
    async fn sink_writes_everything_received_after_the_connection_closed() {
        let (queue, frames) = mpsc::channel(64);
        let (stop, _stop) = mpsc::channel(1);
        // 送出的那一頭已結束（寫連線失敗），WINDOW 送不出去。
        drop(frames);
        let (events, _events) = mpsc::unbounded_channel();
        let (writer, mut reader) = tokio::io::duplex(16 * MAX_DATA);
        let inbound = Inbound::new(frame::DEFAULT_WINDOW);
        let sink = Sink::spawn(
            writer,
            Outbox { queue, stop },
            inbound.clone(),
            false,
            events,
        );
        let mut sent = Vec::new();
        for round in 0..5u8 {
            let bytes = vec![round; MAX_DATA];
            assert!(inbound.receive(bytes.len()));
            sent.extend_from_slice(&bytes);
            sink.data(bytes);
        }
        sink.finish(Duration::from_secs(5)).await;
        let mut written = Vec::new();
        reader.read_to_end(&mut written).await.unwrap();
        assert_eq!(written.len(), sent.len());
        assert!(written == sent, "內容與順序要一致");
    }
}
