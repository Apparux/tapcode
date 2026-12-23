// 已啟動的 Flutter 與測試後端各自綁定 loopback，每次預覽有自己的代理與測試資料。
import http from 'node:http';

export function upstreamFor(target) {
  if (!target.startsWith('/') || target.startsWith('//') || target.includes('\\')) return null;
  const pathname = new URL(target, 'http://127.0.0.1').pathname;
  return ['/api/', '/fonts/', '/__tap/'].some((prefix) => pathname.startsWith(prefix)) || pathname === '/healthz'
    ? 'backend' : 'flutter';
}

function loopbackPort(address) {
  const url = new URL(address);
  if (url.protocol !== 'http:' || url.hostname !== '127.0.0.1' || !url.port || url.pathname !== '/' ||
      url.search || url.hash || url.username || url.password) {
    throw new Error('開發預覽只接受 127.0.0.1 的 HTTP 服務');
  }
  return Number(url.port);
}

export async function startDevProxy({ flutter, backend }) {
  const ports = { flutter: loopbackPort(flutter), backend: loopbackPort(backend) };
  const sockets = new Set();
  const server = http.createServer();
  const dial = (request) => {
    const target = upstreamFor(request.url);
    if (!target || request.headers.host !== `127.0.0.1:${server.address().port}`) return null;
    // 保留對外 Host 與 Origin，讓 DWDS 串流網址及後端的同源檢查以瀏覽器看到的入口為準。
    return http.request({ hostname: '127.0.0.1', port: ports[target], path: request.url,
      method: request.method, headers: request.headers });
  };
  server.on('connection', (socket) => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
  });
  server.on('request', (request, response) => {
    const upstream = dial(request);
    if (!upstream) return response.writeHead(400).end();
    upstream.once('response', (res) => {
      response.writeHead(res.statusCode, res.headers);
      res.on('error', () => response.destroy());
      res.pipe(response);
    });
    upstream.once('error', () => {
      if (!response.headersSent) response.writeHead(502).end();
      else response.destroy();
    });
    response.once('close', () => upstream.destroy());
    request.pipe(upstream);
  });
  server.on('upgrade', (request, socket, head) => {
    const upstream = dial(request);
    if (!upstream) return socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
    socket.on('error', () => upstream.destroy());
    socket.once('close', () => upstream.destroy());
    upstream.once('error', () => socket.destroy());
    upstream.once('response', (res) => {
      res.resume();
      socket.end(`HTTP/1.1 ${res.statusCode} ${res.statusMessage}\r\nConnection: close\r\n\r\n`);
    });
    upstream.once('upgrade', (response, peer, first) => {
      const headers = [];
      for (let i = 0; i < response.rawHeaders.length; i += 2) {
        headers.push(`${response.rawHeaders[i]}: ${response.rawHeaders[i + 1]}`);
      }
      socket.write(`HTTP/1.1 101 Switching Protocols\r\n${headers.join('\r\n')}\r\n\r\n`);
      if (first.length) socket.write(first);
      if (head.length) peer.write(head);
      peer.on('error', () => socket.destroy());
      socket.once('close', () => peer.destroy());
      peer.once('close', () => socket.destroy());
      peer.pipe(socket).pipe(peer);
    });
    upstream.end();
  });
  await new Promise((resolve, reject) => server.once('error', reject).listen(0, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    close() {
      server.close();
      for (const socket of sockets) socket.destroy();
    },
  };
}
