//! 入口與位址皆由接收連線的伺服器提供，不採用代理或客端標頭。
use crate::update::lifecycle::delivery::DeliveryIo;
use axum::{
    extract::connect_info::Connected,
    serve::{IncomingStream, Listener},
};
use std::{io, net::SocketAddr};
use tokio::net::{TcpListener, TcpStream};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Entry {
    Main,
    App,
    Twin,
    NearbyTls,
}

/// 請求擴充欄位為 `ConnectInfo<Ingress>`；TLS listener 可依同一型別標記已握手的 socket。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Ingress {
    pub entry: Entry,
    pub peer: SocketAddr,
    pub local: SocketAddr,
}

pub struct TaggedListener {
    socket: TcpListener,
    entry: Entry,
}

impl TaggedListener {
    pub fn new(socket: TcpListener, entry: Entry) -> Self {
        Self { socket, entry }
    }
}

impl Listener for TaggedListener {
    type Io = DeliveryIo<TcpStream>;
    type Addr = Ingress;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        loop {
            let (socket, peer) = Listener::accept(&mut self.socket).await;
            if let Ok(local) = socket.local_addr() {
                // 按鍵確認與回顯接連送小封包，不等延遲確認。
                let _ = socket.set_nodelay(true);
                return (
                    DeliveryIo::new(socket, local, peer),
                    Ingress {
                        entry: self.entry,
                        peer,
                        local,
                    },
                );
            }
        }
    }

    fn local_addr(&self) -> io::Result<Self::Addr> {
        let local = self.socket.local_addr()?;
        Ok(Ingress {
            entry: self.entry,
            peer: local,
            local,
        })
    }
}

impl Connected<IncomingStream<'_, TaggedListener>> for Ingress {
    fn connect_info(stream: IncomingStream<'_, TaggedListener>) -> Self {
        *stream.remote_addr()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn guidance_listener_preserves_socket_addresses_and_tcp_nodelay() {
        let socket = TcpListener::bind("0.0.0.0:0").await.unwrap();
        let port = socket.local_addr().unwrap().port();
        let mut tagged = TaggedListener::new(socket, Entry::App);
        let client = TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port))
            .await
            .unwrap();
        let (connection, ingress) = tagged.accept().await;
        assert_eq!(ingress.entry, Entry::App);
        assert_eq!(ingress.local, client.peer_addr().unwrap());
        assert_eq!(ingress.peer, client.local_addr().unwrap());
        assert!(connection.inner().nodelay().unwrap());
    }
}
