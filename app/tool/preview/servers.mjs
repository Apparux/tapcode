// 會話欄「其他伺服器」的預覽與驗收用的兩台測試後端（在這台 Linux 上跑）：甲是登入的那台，乙經配對碼加進甲的
// 「服务器」（跟在設定的「服务器」裡添加一樣：甲扮演一台新裝置向乙認領，乙按「允许」）。兩台各有暫時的資料目錄、
// 假的 Claude Code、一個專案與幾個會話：甲有「web-app」（兩個 Claude Code 會話），乙有「api-server」（三個 Claude
// Code 會話，第一個在等你允許安裝依賴、第二個置頂）。甲的位址與憑據寫到 <資料夾>/backend.json（measure.mjs、
// ctl.mjs 照環境變數 PREVIEW_DIR 讀），乙的寫到 remote.json。
//
// 用法（在 repo 根目錄；在會話的程序樹之外跑，背景）：
//   scripts/limit.sh --outside -- node app/tool/preview/servers.mjs [--dir <資料夾>] [--app-dir <Flutter 網頁版>]
// 資料夾預設 /var/tmp/tap-preview/flutter-servers。給了 --app-dir（app/build-web.sh 建的）時，甲另外在任意埠給 Flutter
// 網頁版（後端的 --app-listen），位址寫在 backend.json 的 app。模擬器的 App 連甲：經 SSH 反向通道把甲的埠轉到 Mac（見
// tunnel.sh），App 裡填那個位址與甲的憑據。換乙的狀態（另開一個殼層，同一個 --dir）：
//   node app/tool/preview/servers.mjs state <disconnected|connected|denied|offline> [--dir <資料夾>]
// - disconnected／connected：甲主動斷開、重新連上乙（PUT /servers/<id>/connection）。
// - denied：在乙的「设备与登录」撤銷甲（乙不再認甲的憑據；甲那一組寫「登录已失效」）。
// - offline：停掉乙（甲那一組寫「连接中断」與原因）；停了不再開，要再看其他狀態時整個重開。
// 收到 SIGTERM／SIGINT 時：甲移除乙（乙那邊發給甲的憑據一起撤銷）、結束兩台的會話、收掉保管程序與後端。
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '../../..');
const argv = process.argv.slice(2);
const option = (name, fallback) => (argv.includes(name) ? argv[argv.indexOf(name) + 1] : fallback);
const base = option('--dir', '/var/tmp/tap-preview/flutter-servers');
const pick = (relative) => [join(repo, relative)].find((path) => existsSync(path));
const binary = pick('server/target/debug/tap-code-server');
const dist = pick('app/build/web');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const call = async (url, token, path, method = 'GET', body) => {
  const response = await fetch(url + '/api/v1' + path, {
    method,
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: body && JSON.stringify(body),
  });
  return response.json().catch(() => ({ status: response.status }));
};

if (argv[0] === 'state') {
  const local = JSON.parse(readFileSync(join(base, 'backend.json'), 'utf8'));
  const remote = JSON.parse(readFileSync(join(base, 'remote.json'), 'utf8'));
  const what = argv[1];
  if (what === 'disconnected' || what === 'connected') {
    const result = await call(local.url, local.token, `/servers/${remote.server}/connection`, 'PUT', { connected: what === 'connected' });
    console.log(what, result.state ?? JSON.stringify(result));
  } else if (what === 'denied') {
    for (const device of await call(remote.url, remote.token, '/devices')) {
      console.log('revoke', device.name, JSON.stringify(await call(remote.url, remote.token, `/devices/${device.id}`, 'DELETE')));
    }
  } else if (what === 'offline') {
    process.kill(local.pid, 'SIGUSR1');
    console.log('offline');
  } else {
    console.error('用法：servers.mjs state <disconnected|connected|denied|offline>');
    process.exit(2);
  }
  process.exit(0);
}

const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !/^(CLAUDE|ANTHROPIC|DISABLE_TELEMETRY|OPENAI|CODEX|TAP_CODE_SESSION|TAP_CODE_HOLD)/.test(name)));

/** 開一台：暫時的資料目錄、一個 git 專案、假的 Claude Code，聽 127.0.0.1 的任意埠；`app` 是 Flutter 網頁版的資料夾。 */
async function backend(name, project, app) {
  const root = join(base, name);
  rmSync(root, { recursive: true, force: true });
  const [data, folder, claudeHome, bin] = ['d', 'p', 'claude', 'bin'].map((part) => join(root, part));
  for (const dir of [data, folder, claudeHome, bin]) mkdirSync(dir, { recursive: true });
  const git = (...args) => spawnSync('git', ['-C', folder, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args]);
  writeFileSync(join(folder, 'README.md'), `# ${project}\n`);
  git('init', '-q', '-b', 'main');
  git('add', '.');
  git('commit', '-q', '-m', 'init');
  writeFileSync(join(bin, 'claude'), `#!/bin/sh\nexec node ${join(here, 'fake-claude.mjs')} "$@"\n`);
  chmodSync(join(bin, 'claude'), 0o755);
  writeFileSync(join(claudeHome, 'version'), '2.1.321\n');
  const { token } = JSON.parse(spawnSync(binary, ['--data-dir', data, 'token', 'create'], { encoding: 'utf8' }).stdout);
  const appArgs = app ? ['--app-listen', '127.0.0.1:0'] : [];
  const pages = app ?? dist;
  const child = spawn(binary, ['--data-dir', data, 'serve', '--listen', '127.0.0.1:0', '--static-dir', pages, '--app-dir', pages, ...appArgs], {
    env: { ...env, PATH: `${bin}:${dirname(process.execPath)}:/usr/bin:/bin`, CLAUDE_CONFIG_DIR: claudeHome, SHELL: '/bin/bash' },
  });
  // 標準輸出寫「Tap-Code listening http://…」，有 Flutter 網頁版時另一行「Tap-Code app listening http://…」。
  let printed = '';
  const { url, appUrl } = await new Promise((resolve) =>
    child.stdout.on('data', (chunk) => {
      printed += String(chunk);
      const found = printed.match(/Tap-Code listening (http:\/\/127\.0\.0\.1:\d+)/);
      const appFound = printed.match(/Tap-Code app listening (http:\/\/127\.0\.0\.1:\d+)/);
      if (found && (!app || appFound)) resolve({ url: found[1], appUrl: appFound?.[1] });
    }),
  );
  const api = (path, method, body) => call(url, token, path, method, body);
  const created = await api('/projects', 'POST', { name: project, path: folder });
  return { name, root, data, url, appUrl, token, child, api, project: created };
}

/** 在專案裡開一個 Claude Code 會話，等假的 CLI 做完開頭那一輪（登記成 idle）。 */
async function session(server) {
  const made = await server.api('/sessions', 'POST', { projectId: server.project.id, agent: 'claude', args: [] });
  for (let i = 0; i < 50; i += 1) {
    const list = await server.api('/sessions');
    if (list.find((item) => item.id === made.id)?.cli?.state === 'idle') break;
    await sleep(200);
  }
  return made;
}

mkdirSync(base, { recursive: true });
const local = await backend('a', 'web-app', option('--app-dir'));
const remote = await backend('b', 'api-server');
await session(local);
await session(local);
const [waiting, pinned] = [await session(remote), await session(remote), await session(remote)];
// 乙的第一個會話在等你允許（安裝依賴），第二個置頂。
await remote.api(`/sessions/${waiting.id}/queue`, 'POST', { text: '请安装依赖' });
await remote.api(`/sessions/${pinned.id}/pin`, 'PUT', {});

// 乙開一個配對（像已登入的裝置按「扫码登录新设备」），甲拿配對碼認領，乙看到認領後允許。
const opened = await remote.api('/pairings', 'POST', { by: '预览的电脑' });
const started = await local.api('/servers', 'POST', { url: remote.url, code: opened.short });
if (!started.id) throw new Error(`甲没能开始添加：${JSON.stringify(started)}`);
for (let i = 0; i < 50; i += 1) {
  const status = await remote.api(`/pairings/${opened.id}`);
  if (status.claim) {
    await remote.api(`/pairings/${opened.id}/approve`, 'POST', { name: status.claim.name ?? '预览' });
    break;
  }
  await sleep(300);
}
let state = 'pairing';
for (let i = 0; i < 60 && state === 'pairing'; i += 1) {
  await sleep(500);
  state = (await local.api(`/servers/${started.id}`)).state;
}
await local.api(`/servers/${started.id}`, 'PATCH', { name: '构建机' });

writeFileSync(join(base, 'backend.json'), JSON.stringify({ url: local.url, port: Number(local.url.split(':').pop()), token: local.token, pid: process.pid, app: local.appUrl }));
writeFileSync(join(base, 'remote.json'), JSON.stringify({ url: remote.url, token: remote.token, server: started.id }));
console.log(`ready 甲 ${local.url}${local.appUrl ? `（Flutter 网页版 ${local.appUrl}）` : ''} 乙 ${remote.url} 乙在甲的服务器里：${state}`);

let remoteUp = true;
const stopRemote = () => {
  if (!remoteUp) return;
  remoteUp = false;
  remote.child.kill();
};
process.on('SIGUSR1', stopRemote);

let stopping = false;
const stop = async () => {
  if (stopping) return;
  stopping = true;
  // 甲移除乙：乙那邊發給甲的憑據一起撤銷（乙停了的話撤銷不了，資料目錄也會刪掉）。
  await local.api(`/servers/${started.id}`, 'DELETE').catch(() => {});
  for (const server of remoteUp ? [local, remote] : [local]) {
    for (const item of await server.api('/sessions').catch(() => [])) {
      if (item.status === 'running') await server.api(`/sessions/${item.id}/terminate`, 'POST', {}).catch(() => {});
    }
  }
  local.child.kill();
  stopRemote();
  for (const server of [local, remote]) spawnSync('pkill', ['-f', '--', `tap-code-serve[r] --data-dir ${server.data} hold`]);
  // 兩台的資料目錄（存著憑據與甲連乙用的憑據）一起刪掉。
  for (const server of [local, remote]) rmSync(server.root, { recursive: true, force: true });
  rmSync(join(base, 'backend.json'), { force: true });
  rmSync(join(base, 'remote.json'), { force: true });
  process.exit(0);
};
process.on('SIGTERM', stop);
process.on('SIGINT', stop);
// 最多留 6 小時，忘了關也會自己收掉。
setTimeout(stop, 6 * 60 * 60 * 1000);
