import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import http from 'node:http';
import test from 'node:test';
import { startDevProxy, upstreamFor } from './dev-web-proxy.mjs';

test('選擇固定上游而非採用用戶端提供的網址', () => {
  for (const path of ['/api/v1/events', '/fonts/xyz.woff2', '/__tap/bridge.js', '/healthz']) {
    assert.equal(upstreamFor(path), 'backend');
  }
  for (const path of ['/', '/main.dart.js', '/$dwdsSseHandler?x=1', '/apiary/x']) {
    assert.equal(upstreamFor(path), 'flutter');
  }
  for (const path of ['http://other.test/api', '//other.test/api', '/\\other.test/api']) {
    assert.equal(upstreamFor(path), null);
  }
});

test('API 與兩個上游的 WebSocket 都由同一個 loopback 入口送出', async (t) => {
  async function listen(name) {
    const peers = new Set();
    const server = http.createServer((req, res) => res.end(`${name}:${req.url}`));
    server.on('upgrade', (req, socket) => {
      peers.add(socket);
      socket.once('close', () => peers.delete(socket));
      socket.on('error', () => {});
      const accept = createHash('sha1').update(`${req.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
      const body = Buffer.from(name);
      socket.write(Buffer.concat([Buffer.of(0x81, body.length), body]));
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    t.after(() => { server.close(); server.closeAllConnections(); for (const socket of peers) socket.destroy(); });
    return `http://127.0.0.1:${server.address().port}`;
  }
  const proxy = await startDevProxy({ flutter: await listen('flutter'), backend: await listen('backend') });
  t.after(() => proxy.close());
  assert.equal(await (await fetch(`${proxy.url}/api/v1/info`)).text(), 'backend:/api/v1/info');
  assert.equal(await (await fetch(`${proxy.url}/flutter_bootstrap.js`)).text(), 'flutter:/flutter_bootstrap.js');
  assert.equal(await (await fetch(`${proxy.url}/__tap/bridge.js`)).text(), 'backend:/__tap/bridge.js');
  for (const [path, expected] of [['/api/v1/events', 'backend'], ['/$dwdsSseHandler', 'flutter']]) {
    const ws = new WebSocket(`${proxy.url.replace('http:', 'ws:')}${path}`);
    try {
      const message = await new Promise((resolve, reject) => {
        ws.addEventListener('message', resolve, { once: true });
        ws.addEventListener('error', reject, { once: true });
      });
      assert.equal(message.data, expected);
    } finally {
      ws.close();
    }
  }
});
