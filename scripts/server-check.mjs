// 內建伺服器的驗收（用假的 Claude Code 與一個跑 `git status` 要等 3 秒的 git）：
// - 工作區事件的推送不互相擋：先 follow 會話目錄的 git 狀態、緊接著 follow 對話，對話的第一頁應在
//   git 狀態之前、1 秒內送到（以前同一條連線逐個等，對話要排在 git 後面）；紀錄多了一則回覆時，
//   新的那則應在 1 秒內送到；讀 git 的時候頁面的 ping 照樣馬上有 pong。
// - HTTP 壓縮：對話紀錄這類 JSON 壓縮後送（br），解開跟原文一樣；很小的回應、圖片不壓。
// - Flutter 入口與主程式每次確認更新（no-cache），可壓縮的靜態檔照常壓縮。
// - 縮圖：同一張圖第二次直接拿伺服器做好的，內容一樣。
//
// 用法：npm run test:server（靜態頁用暫時的 Flutter 形狀夾具，伺服器預設用 release，沒有就用 debug；
// TAP_TEST_SERVER 可以指定）。
import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import http from 'node:http';
import { brotliDecompressSync, deflateSync } from 'node:zlib';
import { appendFileSync, existsSync } from 'node:fs';
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import WebSocket from 'ws';

const directory = await mkdtemp(join(tmpdir(), 'tap-code-events-'));
const binary =
  process.env.TAP_TEST_SERVER ||
  [
    resolve('server/target/release/tap-code-server'),
    resolve('server/target/debug/tap-code-server'),
  ].find(existsSync);
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
// 一張 1600×900、不透明、有點變化的 PNG（像截圖），base64。
function screenshot(width = 1600, height = 900) {
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc = (buffer) => {
    let c = 0xffffffff;
    for (const byte of buffer) c = crcTable[(c ^ byte) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
  const chunk = (type, data) => {
    const length = Buffer.alloc(4);
    length.writeUInt32BE(data.length);
    const body = Buffer.concat([Buffer.from(type), data]);
    const sum = Buffer.alloc(4);
    sum.writeUInt32BE(crc(body));
    return Buffer.concat([length, body, sum]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header[8] = 8;
  header[9] = 2;
  const rows = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) {
    const at = y * (width * 3 + 1);
    for (let x = 0; x < width; x++) {
      rows[at + 1 + x * 3] = x % 256;
      rows[at + 2 + x * 3] = y % 256;
      rows[at + 3 + x * 3] = (x * y) % 256;
    }
  }
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', deflateSync(rows)),
    chunk('IEND', Buffer.alloc(0)),
  ]).toString('base64');
}
let server, socket, terminate;
try {
  assert.ok(binary, '找不到 tap-code-server，先 cargo build');
  const created = spawnSync(binary, ['--data-dir', directory, 'token', 'create'], {
    encoding: 'utf8',
  });
  assert.equal(created.status, 0, created.stderr);
  const { token } = JSON.parse(created.stdout);
  const fakeBin = join(directory, 'bin');
  await mkdir(fakeBin, { recursive: true });
  await writeFile(
    join(fakeBin, 'claude'),
    `#!/bin/sh\nexec node ${resolve('scripts/fixtures/fake-claude.mjs')} "$@"\n`,
    { mode: 0o755 },
  );
  // 很慢的 git：`git status` 要等 3 秒（大倉庫、慢磁碟），其他命令照常。
  const realGit = execFileSync('sh', ['-c', 'command -v git'], { encoding: 'utf8' }).trim();
  await writeFile(
    join(fakeBin, 'git'),
    `#!/bin/sh\nfor arg in "$@"; do if [ "$arg" = status ]; then sleep 3; break; fi; done\nexec ${realGit} "$@"\n`,
    { mode: 0o755 },
  );
  const workspace = join(directory, 'work');
  await mkdir(workspace, { recursive: true });
  execFileSync(realGit, ['init', '-q', workspace]);
  await writeFile(join(workspace, 'README.md'), '# 事件验收\n');
  const config = join(directory, 'claude-config');
  const pages = join(directory, 'pages');
  await mkdir(pages);
  await writeFile(join(pages, 'index.html'), '<html>Flutter test entry</html>');
  await writeFile(join(pages, 'main.dart.js'), 'console.log("fixture");\n'.repeat(1000));
  server = spawn(
    binary,
    [
      '--data-dir',
      directory,
      'serve',
      '--listen',
      '127.0.0.1:0',
      '--origin',
      'http://localhost',
      '--app-dir',
      pages,
      '--main-site',
      'flutter',
    ],
    {
      env: {
        ...process.env,
        PATH: `${fakeBin}:${process.env.PATH}`,
        CLAUDE_CONFIG_DIR: config,
        CODEX_HOME: join(directory, 'codex-home'),
      },
    },
  );
  const base = await new Promise((done, fail) => {
    const timer = setTimeout(() => fail(new Error('服务器启动超时')), 10000);
    server.on('error', fail);
    server.stdout.on('data', (data) => {
      const found = String(data).match(/http:\/\/127\.0\.0\.1:\d+/);
      if (found) {
        clearTimeout(timer);
        done(found[0]);
      }
    });
    server.stderr.on('data', (data) => process.stderr.write(data));
  });
  const api = async (path, body) =>
    (
      await fetch(`${base}/api/v1${path}`, {
        method: body ? 'POST' : 'GET',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
        body: body ? JSON.stringify(body) : undefined,
      })
    ).json();
  const project = await api('/projects', { name: '事件验收', path: workspace });
  const session = await api('/sessions', { projectId: project.id, agent: 'claude' });
  terminate = () => api(`/sessions/${session.id}/terminate`, {});
  const file = join(
    config,
    'projects',
    workspace.replace(/[^A-Za-z0-9]/g, '-'),
    `${session.agentSessionId}.jsonl`,
  );
  for (let tries = 0; tries < 40 && !existsSync(file); tries++) await sleep(250);
  assert.ok(existsSync(file), '假的 Claude Code 应写下对话纪录');
  await sleep(800);

  socket = new WebSocket(base.replace('http:', 'ws:') + '/api/v1/events');
  const messages = [];
  const waiters = new Set();
  socket.on('message', (data) => {
    const message = { at: performance.now(), ...JSON.parse(data) };
    messages.push(message);
    for (const waiter of waiters) waiter();
  });
  await new Promise((done, fail) => {
    socket.once('open', done);
    socket.once('error', fail);
  });
  socket.send(JSON.stringify({ type: 'auth', token }));
  const next = (predicate, label, ms = 8000) =>
    new Promise((done, fail) => {
      const check = () => {
        const found = messages.find(predicate);
        if (!found) return;
        waiters.delete(check);
        clearTimeout(timer);
        done(found);
      };
      const timer = setTimeout(() => {
        waiters.delete(check);
        fail(new Error(`没有收到：${label}`));
      }, ms);
      waiters.add(check);
      check();
    });
  await next((message) => message.type === 'sessions', '会话清单');

  // 先 follow git 狀態，緊接著 follow 對話。
  const asked = performance.now();
  socket.send(JSON.stringify({ type: 'follow', id: session.id, git: true }));
  socket.send(JSON.stringify({ type: 'follow', id: session.id }));
  socket.send(JSON.stringify({ type: 'ping' }));
  const first = await next(
    (message) => message.type === 'transcript' && message.id === session.id,
    '对话的第一页',
  );
  const pong = await next((message) => message.type === 'pong', '应用层 pong');
  const git = await next(
    (message) => message.type === 'git' && message.id === session.id,
    'git 状态',
  );
  assert.ok(
    first.at - asked < 1000,
    `对话的第一页应在 1 秒内送到（花了 ${Math.round(first.at - asked)}ms）`,
  );
  assert.ok(first.at < git.at, '对话的第一页应比很慢的 git 状态先到');
  assert.ok(git.at - asked >= 2500, 'git 状态本来就要等 3 秒（假的 git 没有生效？）');
  assert.ok(
    pong.at - asked < 1000,
    `读 git 的时候页面的 ping 应马上有回应（花了 ${Math.round(pong.at - asked)}ms）`,
  );

  appendFileSync(file, '{"type":"file-history-snapshot","snapshot":{}}\n');
  await sleep(250);
  const text = `新的回复 ${randomUUID().slice(0, 8)}`;
  const appended = performance.now();
  appendFileSync(
    file,
    `${JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd: workspace,
      sessionId: session.agentSessionId,
      uuid: randomUUID(),
      timestamp: new Date().toISOString(),
      type: 'assistant',
      message: { role: 'assistant', model: 'fake', content: [{ type: 'text', text }] },
    })}\n`,
  );
  const update = await next(
    (message) =>
      message.type === 'transcript' &&
      message.id === session.id &&
      JSON.stringify(message.page.events ?? []).includes(text),
    '新的回复',
  );
  const delivered = messages.filter(
    (message) => message.type === 'transcript' && message.id === session.id,
  );
  const previous = delivered[delivered.indexOf(update) - 1];
  assert.equal(update.page.start, previous.page.cursor, '不显示的记录之后，回复应能接上页面的游标');
  const agent = 'agent-live';
  const agentDir = join(file.slice(0, -'.jsonl'.length), 'subagents');
  const agentFile = join(agentDir, `agent-${agent}.jsonl`);
  await mkdir(agentDir, { recursive: true });
  await writeFile(agentFile, '{"type":"file-history-snapshot","snapshot":{}}\n');
  socket.send(JSON.stringify({ type: 'follow', id: session.id, agent }));
  const fromAgent = (message) => message.type === 'subagent-transcript' && message.agent === agent;
  const agentFirst = await next(fromAgent, '子代理的第一页');
  appendFileSync(agentFile, '{"type":"file-history-snapshot","snapshot":{}}\n');
  await sleep(250);
  appendFileSync(
    agentFile,
    `${JSON.stringify({
      type: 'assistant',
      uuid: randomUUID(),
      isSidechain: true,
      message: { role: 'assistant', content: [{ type: 'text', text }] },
    })}\n`,
  );
  const agentUpdate = await next(
    (message) => fromAgent(message) && message.page.events.length,
    '子代理的新回复',
  );
  assert.equal(
    agentUpdate.page.start,
    agentFirst.page.cursor,
    '子代理跳过不显示的记录后也应接续推送',
  );
  await writeFile(agentFile, '{"type":"file-history-snapshot","snapshot":{}}\n');
  const reset = await next((message) => fromAgent(message) && message.page.reset, '子代理记录重置');
  assert.equal(reset.page.start, 0, '记录变短时应从新记录开头读取');
  const burst = Array.from({ length: 16 }, (_, index) => `${text} · ${index}`);
  for (const message of burst) {
    appendFileSync(
      file,
      `${JSON.stringify({
        type: 'assistant',
        uuid: randomUUID(),
        isSidechain: false,
        message: { role: 'assistant', model: 'fake', content: [{ type: 'text', text: message }] },
      })}\n`,
    );
    await sleep(5);
  }
  await next(
    (message) =>
      message.type === 'transcript' &&
      message.page.events.some((event) => event.text === burst.at(-1)),
    '连续回复的最后一段',
  );
  const received = messages
    .filter((message) => message.type === 'transcript')
    .flatMap((message) => message.page.events.map((event) => event.text))
    .filter((value) => burst.includes(value));
  assert.deepEqual(received, burst, '连续写入的回复应依次出现，不重复也不遗漏');
  assert.ok(
    update.at - appended < 1000,
    `新的回复应在 1 秒内送到（花了 ${Math.round(update.at - appended)}ms）`,
  );

  // ---------- HTTP 壓縮與快取 ----------
  // 用 node:http 自己送 Accept-Encoding（fetch 會自動解壓，看不到原本的回應）。
  const raw = (path, headers = {}) =>
    new Promise((done, fail) => {
      const request = http.get(`${base}${path}`, { headers }, (response) => {
        const chunks = [];
        response.on('data', (chunk) => chunks.push(chunk));
        response.on('end', () =>
          done({
            status: response.statusCode,
            headers: response.headers,
            body: Buffer.concat(chunks),
          }),
        );
      });
      request.on('error', fail);
    });
  const auth = { Authorization: `Bearer ${token}` };
  const zipped = { ...auth, 'Accept-Encoding': 'br, gzip' };
  const transcriptPath = `/api/v1/sessions/${session.id}/transcript`;
  const plain = await raw(transcriptPath, auth);
  const packed = await raw(transcriptPath, zipped);
  assert.equal(plain.status, 200);
  assert.equal(plain.headers['content-encoding'], undefined, '没说接受压缩时不应压缩');
  assert.equal(packed.headers['content-encoding'], 'br', '对话纪录的 JSON 应压缩后送');
  assert.ok(packed.body.length < plain.body.length, '压缩后应比较小');
  assert.deepEqual(JSON.parse(brotliDecompressSync(packed.body)), JSON.parse(plain.body));
  const health = await raw('/healthz', { 'Accept-Encoding': 'br, gzip' });
  assert.equal(health.headers['content-encoding'], undefined, '很小的回应不必压缩');
  assert.equal(health.headers['cache-control'], undefined, 'API 不加静态档的缓存设定');
  const page = await raw('/', { 'Accept-Encoding': 'br, gzip' });
  assert.equal(page.status, 200);
  assert.equal(page.headers['cache-control'], 'no-cache', '入口 HTML 每次都应确认有没有更新');
  const asset = await raw('/main.dart.js', { 'Accept-Encoding': 'br, gzip' });
  assert.equal(asset.status, 200);
  assert.equal(asset.headers['cache-control'], 'no-cache');
  assert.equal(asset.headers['content-encoding'], 'br', '静态的 JS 应压缩后送');
  // 縮圖：紀錄裡一張 1600×900 的截圖（PNG），縮進 640×240 的框。
  const shot = randomUUID();
  appendFileSync(
    file,
    `${JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd: workspace,
      sessionId: session.agentSessionId,
      uuid: shot,
      timestamp: new Date().toISOString(),
      type: 'user',
      message: {
        role: 'user',
        content: [
          { type: 'text', text: '看这张截图' },
          {
            type: 'image',
            source: { type: 'base64', media_type: 'image/png', data: screenshot() },
          },
        ],
      },
    })}\n`,
  );
  await sleep(300);
  const imagePath = `/api/v1/sessions/${session.id}/transcript/image?uuid=${shot}&index=0&w=640&h=240`;
  const thumb = await raw(imagePath, zipped);
  assert.equal(thumb.status, 200, '应拿得到缩图');
  assert.equal(thumb.headers['content-type'], 'image/jpeg', '不透明的截图缩成 JPEG');
  assert.equal(thumb.headers['content-encoding'], undefined, '图片本来就压缩过，不再压');
  const again = await raw(imagePath, zipped);
  assert.ok(again.body.equals(thumb.body), '同一张缩图第二次应一样');
  console.log(
    `PASS: 事件推送不互相挡（第一页 ${Math.round(first.at - asked)}ms、pong ${Math.round(pong.at - asked)}ms、git ${Math.round(git.at - asked)}ms；新的回复 ${Math.round(update.at - appended)}ms）、对话纪录压缩（${plain.body.length} → ${packed.body.length} 字节）、静态档缓存、缩图`,
  );
} finally {
  socket?.terminate();
  if (terminate) await terminate().catch(() => {});
  if (server && server.exitCode === null) {
    const done = new Promise((resolve) => server.once('exit', resolve));
    server.kill('SIGTERM');
    await done;
  }
  await rm(directory, { recursive: true, force: true });
}
