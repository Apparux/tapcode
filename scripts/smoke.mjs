import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import http from 'node:http';
import WebSocket from 'ws';

const binary = resolve('server/target/debug/tap-code-server');
const data = await mkdtemp(join(tmpdir(), 'tap-code-smoke-'));
const cli = (...args) => {
  const result = spawnSync(binary, ['--data-dir', data, ...args], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr || '后端可执行文件尚未构建');
  return JSON.parse(result.stdout);
};
let server;
const sockets = [];
async function start() {
  server = spawn(binary, [
    '--data-dir',
    data,
    'serve',
    '--listen',
    '127.0.0.1:0',
    '--origin',
    'http://localhost:5173',
  ]);
  let text = '';
  return await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('server startup timeout')), 10000);
    server.on('error', reject);
    server.stdout.on('data', (chunk) => {
      text += chunk;
      const match = text.match(/http:\/\/127\.0\.0\.1:\d+/);
      if (match) {
        clearTimeout(timer);
        resolve(match[0]);
      }
    });
    server.stderr.on('data', (chunk) => process.stderr.write(chunk));
  });
}
async function stop() {
  if (!server || server.exitCode !== null) return;
  const done = new Promise((resolve) => server.once('exit', resolve));
  server.kill('SIGTERM');
  await done;
}
function attach(base, id, token, after = 0) {
  const ws = new WebSocket(base.replace('http:', 'ws:') + `/api/v1/sessions/${id}/stream`, {
    origin: 'http://localhost:5173',
  });
  const messages = [];
  sockets.push(ws);
  ws.on('open', () =>
    ws.send(JSON.stringify({ type: 'auth', token, after, controllerId: crypto.randomUUID() })),
  );
  ws.on('message', (data, binary) =>
    messages.push(binary ? { binary: Buffer.from(data) } : JSON.parse(data)),
  );
  const until = async (predicate) => {
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const found = messages.find(predicate);
      if (found) return found;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    throw new Error('未收到预期会话事件: ' + JSON.stringify(messages.filter((m) => !m.binary)));
  };
  return {
    ws,
    messages,
    until,
    input(text, id = 1) {
      const input = Buffer.from(text);
      const frame = Buffer.alloc(5 + input.length);
      frame[0] = 1;
      frame.writeUInt32BE(id, 1);
      input.copy(frame, 5);
      ws.send(frame);
    },
  };
}
try {
  const owner = cli('token', 'create', '--label', 'smoke-owner');
  const revoked = cli('token', 'create', '--label', 'smoke-revoke');
  let base = await start();
  const request = (path, init = {}, token = owner.token) =>
    fetch(base + '/api/v1' + path, {
      ...init,
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${token}`,
        ...init.headers,
      },
    });
  assert.equal((await request('/info', {}, 'bad')).status, 401);
  assert.equal(
    (await request('/info', { headers: { Origin: 'https://untrusted.invalid' } })).status,
    403,
  );
  const info = await (await request('/info')).json();
  assert.ok(info.backendId);
  const proxyOrigin = 'https://tap-app.cdn.invalid';
  // Node fetch overrides Host; use the real HTTP client that preserves proxy Host.
  const proxyRequest = (origin) =>
    new Promise((resolve, reject) => {
      const req = http.get(
        `${base}/api/v1/info`,
        {
          headers: {
            Host: 'tap-app.cdn.invalid',
            Origin: origin,
            Authorization: `Bearer ${owner.token}`,
          },
        },
        (res) => {
          res.resume();
          res.on('end', () => resolve({ status: res.statusCode, headers: res.headers }));
        },
      );
      req.on('error', reject);
    });
  const sameOrigin = await proxyRequest(proxyOrigin);
  assert.equal(sameOrigin.status, 200, '同源反向代理应保留 Host，无需猜测公网域名');
  assert.equal(sameOrigin.headers['access-control-allow-origin'], proxyOrigin);
  assert.equal((await proxyRequest('http://tap-app.cdn.invalid')).status, 200);
  assert.equal((await proxyRequest('https://untrusted.invalid')).status, 403);
  for (const invalid of [
    'null',
    'https://tap-app.cdn.invalid/extra',
    'https://tap-app.cdn.invalid?token=invalid',
    'https://tap-app.cdn.invalid#fragment',
  ]) {
    assert.equal((await proxyRequest(invalid)).status, 403, `无效 Origin 必须被拒绝：${invalid}`);
  }
  assert.equal(
    (
      await request('/info', {
        headers: { Origin: 'https://untrusted.invalid', 'X-Forwarded-Host': 'untrusted.invalid' },
      })
    ).status,
    403,
    '不得信任客户端伪造的转发 Host',
  );
  const response = await request('/projects', {
    method: 'POST',
    body: JSON.stringify({ name: '测试项目', path: data }),
  });
  assert.equal(response.status, 201);
  const project = await response.json();
  const create = await request('/sessions', {
    method: 'POST',
    body: JSON.stringify({
      projectId: project.id,
      agent: 'shell',
      args: [
        '-c',
        'printf "\\033[31m原样输出\\033[0m\\n"; read value; printf "received:%s\\n" "$value"; read next; printf "received:%s\\n" "$next"; sleep 2',
      ],
    }),
  });
  assert.equal(create.status, 201);
  const session = await create.json();
  const denied = attach(base, session.id, 'invalid');
  await denied.until((m) => m.type === 'error' && m.code === 'unauthorized');
  assert.equal(
    denied.messages.some((m) => m.binary || m.type === 'attached'),
    false,
    '未认证连接不能获取会话或输出',
  );
  const first = attach(base, session.id, owner.token);
  await first.until((m) => m.type === 'attached');
  // 附著時告知 PTY 目前尺寸，旁觀的頁面依此原尺寸顯示。
  await first.until((m) => m.type === 'size' && m.cols === 80 && m.rows === 28);
  await first.until((m) => m.binary?.includes(Buffer.from('原样输出')));
  first.ws.send(JSON.stringify({ type: 'acquire' }));
  await first.until((m) => m.type === 'control' && m.mine);
  const second = attach(base, session.id, owner.token);
  await second.until((m) => m.type === 'attached');
  second.input('WRONG\r');
  await second.until((m) => m.type === 'error' && m.code === 'not_controller');
  // 明确接管：只有用户主动发送 takeover 才改变输入权，原持有者随即变为只读。
  const latestControl = (connection) =>
    connection.messages.filter((m) => m.type === 'control').at(-1);
  const controlled = async (connection, mine) => {
    const deadline = Date.now() + 5000;
    while (latestControl(connection)?.mine !== mine) {
      if (Date.now() > deadline) throw new Error('输入权未按预期变化');
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
  };
  second.ws.send(JSON.stringify({ type: 'takeover' }));
  await controlled(second, true);
  await controlled(first, false);
  second.ws.send(JSON.stringify({ type: 'resize', cols: 52, rows: 30 }));
  await first.until((m) => m.type === 'size' && m.cols === 52 && m.rows === 30);
  second.input('接管输入\r', 2);
  await second.until((m) => m.type === 'input_ack' && m.id === 2);
  await first.until((m) => m.binary?.includes(Buffer.from('received:接管输入')));
  first.input('WRONG-AFTER-TAKEOVER\r', 2);
  await first.until((m) => m.type === 'error' && m.code === 'not_controller');
  first.ws.send(JSON.stringify({ type: 'takeover' }));
  await controlled(first, true);
  await controlled(second, false);
  first.input('保持透传\r', 3);
  await first.until((m) => m.type === 'input_ack' && m.id === 3);
  await first.until((m) => m.binary?.includes(Buffer.from('received:保持透传')));
  const frames = first.messages.filter((m) => m.binary).map((m) => m.binary);
  assert.ok(frames.every((m) => m[0] === 0x11));
  const cursor = frames.at(-1).readBigUInt64BE(1);
  first.ws.close();
  second.ws.close();
  const replay = attach(base, session.id, owner.token, Number(cursor));
  await replay.until((m) => m.type === 'attached');
  assert.ok(
    replay.messages.filter((m) => m.binary).every((m) => m.binary.readBigUInt64BE(1) > cursor),
  );
  // 工作区事件：只采用 CLI 自己送出的标题与通知序列，查看后清除提醒。
  const events = new WebSocket(base.replace('http:', 'ws:') + '/api/v1/events', {
    origin: 'http://localhost:5173',
  });
  sockets.push(events);
  const updates = [];
  events.on('open', () => events.send(JSON.stringify({ type: 'auth', token: owner.token })));
  events.on('message', (data) => updates.push(JSON.parse(data)));
  const eventually = async (predicate, label) => {
    const deadline = Date.now() + 6000;
    while (Date.now() < deadline) {
      const found = updates.find(predicate);
      if (found) return found;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    throw new Error('未收到工作区事件：' + label);
  };
  const snapshot = await eventually((m) => m.type === 'sessions', '会话快照');
  // 手机从后台回来时用应用层 ping 确认连接仍有效。
  events.send(JSON.stringify({ type: 'ping' }));
  await eventually((m) => m.type === 'pong', '工作区 pong');
  assert.ok(snapshot.sessions.some((item) => item.id === session.id));
  const signalling = await (
    await request('/sessions', {
      method: 'POST',
      body: JSON.stringify({
        projectId: project.id,
        agent: 'shell',
        args: [
          '-c',
          "printf '\\033]2;修复登录流程\\007'; printf '\\033]9;需要你的确认\\033\\\\'; sleep 4",
        ],
      }),
    })
  ).json();
  const noticed = await eventually(
    (m) =>
      m.type === 'session' &&
      m.session.id === signalling.id &&
      m.session.terminalTitle === '修复登录流程' &&
      m.session.activity?.attention?.message === '需要你的确认',
    '标题与通知',
  );
  assert.equal(noticed.session.activity.attention.kind, 'notify');
  assert.ok(noticed.session.activity.lastOutputAt > 0);
  const listed = await (await request('/sessions')).json();
  assert.equal(
    listed.find((item) => item.id === signalling.id).activity.attention.message,
    '需要你的确认',
  );
  const viewer = attach(base, signalling.id, owner.token);
  await viewer.until((m) => m.type === 'attached');
  viewer.ws.send(JSON.stringify({ type: 'ping' }));
  await viewer.until((m) => m.type === 'pong');
  viewer.ws.send(JSON.stringify({ type: 'seen' }));
  await eventually(
    (m) =>
      m.type === 'session' &&
      m.session.id === signalling.id &&
      m.session.activity &&
      !m.session.activity.attention,
    '查看后清除提醒',
  );
  viewer.ws.close();
  const revokedSocket = attach(base, session.id, revoked.token);
  await revokedSocket.until((m) => m.type === 'attached');
  const closed = new Promise((resolve) => revokedSocket.ws.once('close', resolve));
  cli('token', 'revoke', revoked.id);
  assert.equal((await request('/info', {}, revoked.token)).status, 401);
  await Promise.race([
    closed,
    new Promise((_, reject) => setTimeout(() => reject(new Error('撤销未断开连接')), 6500)),
  ]);
  await replay.until((m) => m.type === 'status' && m.status === 'exited');
  await stop();
  base = await start();
  assert.equal((await (await request('/info')).json()).backendId, info.backendId);
  const history = attach(base, session.id, owner.token);
  await history.until((m) => m.binary?.includes(Buffer.from('原样输出')));
  console.log(
    'PASS: Bearer/Origin、真实 PTY 中文/ANSI、输入确认、独占输入与明确接管、PTY 尺寸广播、工作区标题/通知/已读、回放、凭据撤销与后端重启历史',
  );
} finally {
  for (const ws of sockets) ws.terminate();
  await stop();
  await rm(data, { recursive: true, force: true });
}
