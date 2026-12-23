//! 在原入口的 HTTP socket 確實寫完這筆 202 再放行，不以回應物件已建立或 body 已被 poll 代替。
use std::{
    collections::HashMap,
    io,
    net::SocketAddr,
    pin::Pin,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, OnceLock, Weak,
    },
    task::{Context, Poll},
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    sync::oneshot,
};
type Key = (SocketAddr, SocketAddr);
#[derive(Default)]
pub(super) struct Gate {
    watching: AtomicBool,
    watch: Mutex<Option<Watch>>,
}
struct Watch {
    body: Vec<u8>,
    tail: Vec<u8>,
    written: bool,
    signal: oneshot::Sender<()>,
}
impl Gate {
    fn arm(&self, body: &[u8]) -> oneshot::Receiver<()> {
        let (tx, rx) = oneshot::channel();
        *self.watch.lock().unwrap() = Some(Watch {
            body: body.to_owned(),
            tail: Vec::new(),
            written: false,
            signal: tx,
        });
        self.watching.store(true, Ordering::Release);
        rx
    }
    fn wrote(&self, data: &[u8]) {
        if !self.watching.load(Ordering::Acquire) {
            return;
        }
        let mut w = self.watch.lock().unwrap();
        let Some(w) = w.as_mut() else { return };
        if w.written {
            return;
        }
        for &b in data {
            let n = w.tail.len();
            if b == w.body[n] {
                w.tail.push(b);
                if w.tail.len() == w.body.len() {
                    w.written = true;
                    break;
                }
            } else {
                w.tail.clear();
                if b == w.body[0] {
                    w.tail.push(b);
                }
            }
        }
    }
    fn flushed(&self) {
        if !self.watching.load(Ordering::Acquire) {
            return;
        }
        let mut w = self.watch.lock().unwrap();
        if w.as_ref().is_some_and(|w| w.written) {
            let _ = w.take().unwrap().signal.send(());
            self.watching.store(false, Ordering::Release);
        }
    }
}
fn gates() -> &'static Mutex<HashMap<Key, Weak<Gate>>> {
    static G: OnceLock<Mutex<HashMap<Key, Weak<Gate>>>> = OnceLock::new();
    G.get_or_init(Default::default)
}
pub(super) fn get(local: SocketAddr, peer: SocketAddr) -> Option<Arc<Gate>> {
    gates().lock().unwrap().get(&(local, peer))?.upgrade()
}
pub(super) fn acknowledged(g: &Gate, body: &[u8]) -> oneshot::Receiver<()> {
    g.arm(body)
}
pub struct DeliveryIo<I> {
    io: I,
    gate: Arc<Gate>,
    key: Key,
}
impl<I> DeliveryIo<I> {
    #[cfg(test)]
    pub(crate) fn inner(&self) -> &I {
        &self.io
    }
    pub(crate) fn new(io: I, local: SocketAddr, peer: SocketAddr) -> Self {
        let gate = Arc::new(Gate::default());
        let key = (local, peer);
        gates().lock().unwrap().insert(key, Arc::downgrade(&gate));
        Self { io, gate, key }
    }
}
impl<I> Drop for DeliveryIo<I> {
    fn drop(&mut self) {
        let mut g = gates().lock().unwrap();
        if g.get(&self.key)
            .is_some_and(|v| v.ptr_eq(&Arc::downgrade(&self.gate)))
        {
            g.remove(&self.key);
        }
    }
}
impl<I: AsyncRead + Unpin> AsyncRead for DeliveryIo<I> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        c: &mut Context<'_>,
        b: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_read(c, b)
    }
}
impl<I: AsyncWrite + Unpin> AsyncWrite for DeliveryIo<I> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        c: &mut Context<'_>,
        b: &[u8],
    ) -> Poll<io::Result<usize>> {
        let r = Pin::new(&mut self.io).poll_write(c, b);
        if let Poll::Ready(Ok(n)) = r {
            self.gate.wrote(&b[..n]);
        }
        r
    }
    fn poll_flush(mut self: Pin<&mut Self>, c: &mut Context<'_>) -> Poll<io::Result<()>> {
        let r = Pin::new(&mut self.io).poll_flush(c);
        if matches!(r, Poll::Ready(Ok(()))) {
            self.gate.flushed();
        }
        r
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, c: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(c)
    }
}
