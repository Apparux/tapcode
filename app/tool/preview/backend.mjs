// 預覽 Flutter App 用的測試後端（在這台 Linux 上跑）：暫時的資料目錄、假的 Claude Code（model-switch 的那一支，
// 做完一輪後登記成 idle），開一個專案與兩個會話（一個 Claude Code、一個終端）。位址與憑據寫到 backend.json，
// 收到 SIGTERM／SIGINT 時結束會話、收掉保管程序。Mac 上的模擬器經 SSH 反向通道連過來：
//   ssh macbook -f -N -o ExitOnForwardFailure=yes -R 127.0.0.1:18091:127.0.0.1:<port>
// 在會話的程序樹之外跑：scripts/limit.sh --outside -- node app/tool/preview/backend.mjs [--app-dir <資料夾>]
// 給了 --app-dir（app/build-web.sh 建的 Flutter 網頁版）時，另外在 9446 給 Flutter 網頁版（後端的 --app-listen）。
// 要另開一個（不動別人在用的那個）：PREVIEW_DIR 換資料夾，PREVIEW_PORT、PREVIEW_APP_PORT 換埠（預設 9445、9446）。
// PREVIEW_REMOTE=1：專案多一個遠端與一個還沒推送的提交（看 Git 推送那一層用，見下面）。
// 收到 SIGUSR2 時模擬後端重啟、CLI 跟著結束（在跑的會話標成中斷，驗收「全部恢复」用，見檔尾）。
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '../../..');
// 資料（暫時的資料目錄、專案、假 CLI 的設定與紀錄、backend.json）放在倉庫外面。
const base = process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter';
const binary = join(repo, 'server/target/debug/tap-code-server');
const env = Object.fromEntries(Object.entries(process.env).filter(([n]) => !/^(CLAUDE|ANTHROPIC|DISABLE_TELEMETRY|OPENAI|CODEX|TAP_CODE_SESSION|TAP_CODE_HOLD)/.test(n)));
const [data, project, claudeHome, bin] = ['d', 'p', 'claude', 'bin'].map((k) => join(base, k));
for (const d of [data, project, claudeHome, bin]) {
  rmSync(d, { recursive: true, force: true });
  mkdirSync(d, { recursive: true });
}
// 專案是一個 git 倉庫，有一個改過的檔、一個新檔：底部的分支與改動數、右側欄的「改动」「文件」看得到東西。page.html 給
// 「文件」的網頁預覽：寬 200 的方塊，量框裡的 CSS 像素跟畫面上的大小（電腦版整個畫面放大 14/13，框裡的網頁不該跟著放大）。
const git = (...args) => spawnSync('git', ['-C', project, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args]);
mkdirSync(join(project, 'src'));
writeFileSync(join(project, 'README.md'), '# web-app\n\n示例项目。\n');
writeFileSync(
  join(project, 'page.html'),
  '<!doctype html>\n<html lang="zh-CN">\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
    '<title>示例页面</title>\n<style>body{margin:0;font:14px/1.5 sans-serif}#box{width:200px;height:100px;background:#5b5bd6}</style>\n' +
    '<div id="box"></div>\n<p>示例页面。</p>\n</html>\n',
);
writeFileSync(join(project, 'src/login.ts'), 'export function login(name: string) {\n  return name.trim();\n}\n');
git('init', '-q', '-b', 'main');
git('add', '.');
git('commit', '-q', '-m', 'init');
// `PREVIEW_REMOTE=1`：專案多一個遠端 origin（資料夾裡的空倉庫，main 推上去了），再加一個還沒推送的空提交「修好登录」：
// Git 頂欄的推送那一層列得出「推送 1 个提交」（供 macOS 整合測試與預覽推送選單用）。預設不開：分支會多
// ↑1，別的量測照沒有遠端的樣子。
if (process.env.PREVIEW_REMOTE) {
  const origin = join(base, 'origin.git');
  rmSync(origin, { recursive: true, force: true });
  spawnSync('git', ['init', '-q', '--bare', '-b', 'main', origin]);
  git('remote', 'add', 'origin', origin);
  git('push', '-q', '-u', 'origin', 'main');
  git('commit', '-q', '--allow-empty', '-m', '修好登录');
}
writeFileSync(join(project, 'src/login.ts'), 'export function login(name: string, password: string) {\n  if (!password) throw new Error("需要密码");\n  return name.trim();\n}\n');
writeFileSync(join(project, 'src/token.ts'), 'export const token = () => crypto.randomUUID();\n');
writeFileSync(join(bin, 'claude'), `#!/bin/sh\nexec node ${join(here, 'fake-claude.mjs')} "$@"\n`);
chmodSync(join(bin, 'claude'), 0o755);
writeFileSync(join(claudeHome, 'version'), '2.1.321\n');
const { token } = JSON.parse(spawnSync(binary, ['--data-dir', data, 'token', 'create'], { encoding: 'utf8' }).stdout);
const port = Number(process.env.PREVIEW_PORT ?? 9445);
const appPort = Number(process.env.PREVIEW_APP_PORT ?? 9446);
const appAt = process.argv.indexOf('--app-dir');
const appDir = appAt > 0 ? process.argv[appAt + 1] : join(repo, 'app/build/web');
const appArgs = appAt > 0 ? ['--app-listen', `127.0.0.1:${appPort}`] : [];
const launch = () => spawn(binary, ['--data-dir', data, 'serve', '--listen', `127.0.0.1:${port}`, '--static-dir', appDir, '--app-dir', appDir, ...appArgs], {
  env: { ...env, PATH: `${bin}:${dirname(process.execPath)}:/usr/bin:/bin`, CLAUDE_CONFIG_DIR: claudeHome, SHELL: '/bin/bash' },
});
const listening = (child) => new Promise((resolve) => child.stdout.on('data', (c) => { const f = String(c).match(/http:\/\/127\.0\.0\.1:\d+/); if (f) resolve(f[0]); }));
// Flutter 網頁版的位址（PREVIEW_APP_PORT=0 時由系統挑埠）：後端另印一行「Tap-Code app listening …」。
let appUrl = null;
const appListening = (child) => child.stdout.on('data', (c) => { const f = String(c).match(/app listening (http:\/\/127\.0\.0\.1:\d+)/); if (f) appUrl = f[1]; });
let server = launch();
appListening(server);
const url = await listening(server);
const api = async (path, body) => {
  const response = await fetch(url + '/api/v1' + path, { method: body ? 'POST' : 'GET', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: body && JSON.stringify(body) });
  return response.json().catch(() => ({ status: response.status }));
};
const created = await api('/projects', { name: 'web-app', path: project });
const claude = await api('/sessions', { projectId: created.id, agent: 'claude', args: [] });
const shell = await api('/sessions', { projectId: created.id, agent: 'shell', args: [] });
// 等假的 Claude Code 做完一輪、登記成 idle。
for (let i = 0; i < 50; i += 1) {
  const list = await api('/sessions');
  if (list.find((s) => s.id === claude.id)?.cli?.state === 'idle') break;
  await new Promise((r) => setTimeout(r, 200));
}
const list = await api('/sessions');
writeFileSync(join(base, 'backend.json'), JSON.stringify({ url, port: Number(url.split(':').pop()), token, pid: process.pid, ...(appUrl ? { app: appUrl } : {}) }));
console.log(`ready ${url} sessions=${list.map((s) => `${s.agent}:${s.status}:${s.cli?.state ?? '-'}`).join(',')} claude=${claude.id ? 'ok' : JSON.stringify(claude)} shell=${shell.id ? 'ok' : JSON.stringify(shell)}`);
let stopping = false;
const stop = async () => {
  if (stopping) return;
  stopping = true;
  for (const s of await api('/sessions').catch(() => [])) if (s.status === 'running') await api(`/sessions/${s.id}/terminate`, {}).catch(() => {});
  server.kill();
  spawnSync('pkill', ['-f', '--', `tap-code-serve[r] --data-dir ${data} hold`]);
  rmSync(join(base, 'backend.json'), { force: true });
  process.exit(0);
};
process.on('SIGTERM', stop);
process.on('SIGINT', stop);
// 收到 SIGUSR2：模擬部署了新的後端、CLI 沒能接回來（「全部恢复」的驗收）。結束後端與保管程序（CLI 跟著結束），再用同一個
// 資料目錄、同一個埠開後端：之前在跑的會話標成中斷，interruptedAt 是新後端這次啟動的時間。憑據、會話照舊。
//   kill -USR2 <backend.json 的 pid>
process.on('SIGUSR2', async () => {
  if (stopping) return;
  server.kill('SIGKILL');
  spawnSync('pkill', ['-KILL', '-f', '--', `tap-code-serve[r] --data-dir ${data} hold`]);
  await new Promise((r) => setTimeout(r, 800));
  server = launch();
  appListening(server);
  await listening(server);
  console.log(`restarted ${url}`);
});
// 最多留 6 小時，忘了關也會自己收掉。埠預設固定 9445：重開之後到 Mac 的通道不用跟著換。
setTimeout(stop, 6 * 60 * 60 * 1000);
