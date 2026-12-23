// 驗收網路不穩用的轉發：把請求原樣轉給測試後端（含 WebSocket）。
// - 配對時「網路一直不穩、憑據已領到」（app/lib/pages/login.dart 的 PairPhone）：打開「确认失败」時，帶著憑據的
//   GET /api/v1/info（領到憑據之後確認它能用的那一個）直接斷線，App 看到的是連不上，跟手機網路斷掉一樣；其他請求（認領、
//   領取、登入之後的連線）照常。
// - 輸入權被自己的舊連線佔著（手機進電梯、換網路：頁面那一頭的連線已中斷，後端看來還連著，要等 TCP 逾時）：「停住」時，
//   已接上的 WebSocket 不再轉送、也不關閉，兩頭送來的都收下丟掉（兩頭都以為連線還好）；「切斷」再把頁面那一頭關掉
//   （跟手機的系統在換網路時關掉舊連線一樣），後端那一頭仍停著、不關。之後新接上的連線照常轉送（網路已恢復）。
//   node app/tool/preview/flaky.mjs <聽的埠> <後端的埠>
//   POST http://127.0.0.1:<聽的埠>/__flaky/info-down  確認一律斷線
//   POST http://127.0.0.1:<聽的埠>/__flaky/up         恢復（停住的連線仍停著）
//   POST http://127.0.0.1:<聽的埠>/__flaky/freeze     已接上的 WebSocket 停住（可帶 ?path=<網址含有的字>，只停那幾條）
//   POST http://127.0.0.1:<聽的埠>/__flaky/cut        停住的連線把頁面那一頭關掉，後端那一頭仍停著
//   POST http://127.0.0.1:<聽的埠>/__flaky/release    停住的連線兩頭都關掉（收尾）
//   GET  http://127.0.0.1:<聽的埠>/__flaky             現在的狀態：斷掉的次數、轉送中與停住的連線（`closed`：後端那一頭
//                                                      已關閉，停住之後才關閉的是後端自己斷開的）
// 經 tunnel.sh 接到 Mac，App 的網址填 Mac 那一端的埠。整合測試（integration_test/pairing_resume_test.dart、
// integration_test/control_resume_test.dart）經同一條通道切換。
import { createServer, request } from 'node:http';
import { connect } from 'node:net';

const [listen, backend] = process.argv.slice(2).map(Number);
if (!listen || !backend) throw new Error('用法：node flaky.mjs <聽的埠> <後端的埠>');
let infoDown = false;
let dropped = 0;
/** 接上的 WebSocket：網址、頁面那一頭、後端那一頭、是否已停住、停住之後丟掉的位元組。 */
const pipes = new Set();

/** 停住：不再轉送，兩頭送來的收下丟掉，不關閉。 */
const freeze = (pipe) => {
  if (pipe.frozen) return;
  pipe.frozen = true;
  pipe.client.unpipe(pipe.upstream);
  pipe.upstream.unpipe(pipe.client);
  for (const side of [pipe.client, pipe.upstream]) {
    side.on('data', (chunk) => {
      pipe.discarded += chunk.length;
    });
    side.resume();
  }
};

const describe = () => ({
  infoDown,
  dropped,
  sockets: [...pipes].map(({ url, frozen, cut, discarded, closed }) => ({
    url,
    frozen,
    cut,
    discarded,
    closed,
  })),
});

const server = createServer((req, res) => {
  if (req.url.startsWith('/__flaky')) {
    const url = new URL(req.url, 'http://flaky');
    const only = url.searchParams.get('path');
    if (req.method === 'POST') {
      if (url.pathname === '/__flaky/info-down') infoDown = true;
      if (url.pathname === '/__flaky/up') infoDown = false;
      if (url.pathname === '/__flaky/freeze')
        for (const pipe of pipes) if (!only || pipe.url.includes(only)) freeze(pipe);
      if (url.pathname === '/__flaky/cut')
        for (const pipe of pipes)
          if (pipe.frozen && !pipe.cut) {
            pipe.cut = true;
            pipe.client.destroy();
          }
      if (url.pathname === '/__flaky/release')
        for (const pipe of [...pipes])
          if (pipe.frozen) {
            pipe.client.destroy();
            pipe.upstream.destroy();
            pipes.delete(pipe);
          }
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(describe()));
    return;
  }
  if (
    infoDown &&
    req.method === 'GET' &&
    req.url.split('?')[0] === '/api/v1/info' &&
    req.headers.authorization
  ) {
    dropped += 1;
    req.socket.destroy();
    return;
  }
  const upstream = request(
    { host: '127.0.0.1', port: backend, method: req.method, path: req.url, headers: req.headers },
    (answer) => {
      res.writeHead(answer.statusCode ?? 502, answer.headers);
      answer.pipe(res);
    },
  );
  upstream.on('error', () => res.destroy());
  req.pipe(upstream);
});

// WebSocket（事件連線、會話串流）：接上後整條原樣轉過去。停住的連線不跟著另一頭關閉（後端那一頭要一直停著）。
server.on('upgrade', (req, socket, head) => {
  const upstream = connect(backend, '127.0.0.1', () => {
    const lines = [`${req.method} ${req.url} HTTP/${req.httpVersion}`];
    for (let i = 0; i < req.rawHeaders.length; i += 2)
      lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
    upstream.write(`${lines.join('\r\n')}\r\n\r\n`);
    if (head.length) upstream.write(head);
    pipes.add(pipe);
    upstream.pipe(socket);
    socket.pipe(upstream);
  });
  const pipe = {
    url: req.url,
    client: socket,
    upstream,
    frozen: false,
    cut: false,
    discarded: 0,
    // 後端那一頭已關閉（停住之後才關閉的，是後端自己斷開的）。
    closed: false,
  };
  upstream.on('close', () => {
    pipe.closed = true;
    if (!pipe.frozen) pipes.delete(pipe);
  });
  socket.on('close', () => {
    if (!pipe.frozen) pipes.delete(pipe);
  });
  upstream.on('error', () => {
    if (!pipe.frozen) socket.destroy();
  });
  socket.on('error', () => {
    if (!pipe.frozen) upstream.destroy();
  });
});

server.listen(listen, '127.0.0.1', () => console.log(`flaky ${listen} -> ${backend}`));
