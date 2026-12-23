//! socket 自上次收發起閒置 15 秒就關閉；WS 的 ping/pong 也會重設期限。
use std::{
    future::Future,
    io,
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    time::{sleep, Instant, Sleep},
};
#[derive(Default)]
pub(super) struct Activity(std::sync::Mutex<(usize, Option<Instant>)>);
pub(super) struct Work<'a>(&'a Activity);
impl Activity {
    pub(super) fn begin(&self) -> Work<'_> {
        self.0.lock().unwrap().0 += 1;
        Work(self)
    }
}
impl Drop for Work<'_> {
    fn drop(&mut self) {
        let mut state = self.0 .0.lock().unwrap();
        state.0 -= 1;
        state.1 = Some(Instant::now());
    }
}
const IDLE: Duration = Duration::from_secs(15);
pub(super) struct IdleIo<I> {
    io: I,
    activity: std::sync::Arc<Activity>,
    timer: Pin<Box<Sleep>>,
}
impl<I> IdleIo<I> {
    pub(super) fn new(io: I, activity: std::sync::Arc<Activity>) -> Self {
        Self {
            io,
            activity,
            timer: Box::pin(sleep(IDLE)),
        }
    }
    fn expired(&mut self, cx: &mut Context<'_>) -> io::Result<()> {
        let (working, last) = *self.activity.0.lock().unwrap();
        if working > 0 {
            self.active();
        } else if let Some(at) = last {
            if at + IDLE > self.timer.deadline() {
                self.timer.as_mut().reset(at + IDLE);
            }
        }
        if self.timer.as_mut().poll(cx).is_ready() {
            Err(io::ErrorKind::TimedOut.into())
        } else {
            Ok(())
        }
    }
    fn active(&mut self) {
        self.timer.as_mut().reset(Instant::now() + IDLE)
    }
}
impl<I: AsyncRead + Unpin> AsyncRead for IdleIo<I> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        self.expired(cx)?;
        let before = buf.filled().len();
        let r = Pin::new(&mut self.io).poll_read(cx, buf);
        if buf.filled().len() > before {
            self.active()
        }
        r
    }
}
impl<I: AsyncWrite + Unpin> AsyncWrite for IdleIo<I> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.expired(cx)?;
        let r = Pin::new(&mut self.io).poll_write(cx, buf);
        if matches!(r,Poll::Ready(Ok(n)) if n>0) {
            self.active()
        }
        r
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.expired(cx)?;
        Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}
