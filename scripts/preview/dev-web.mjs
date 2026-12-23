// Flutter machine 控制保留於本機 Unix socket，HTTP 服務只開 loopback。
import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import readline from 'node:readline';
import { once } from 'node:events';
import { fileURLToPath, pathToFileURL } from 'node:url';

const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const controlAt = (directory) => path.join(directory, 'control.sock');
const defaultIdleSeconds = 15 * 60;
const defaultLock = '/var/tmp/locks/dev-web.lock';
const modeInSlot = '--serve-in-slot';

const modeWithLock = '--serve-with-lock';
const signalNumbers = { SIGHUP: 1, SIGINT: 2, SIGTERM: 15 };
const exitCode = (code, signal) => code ?? 128 + (signalNumbers[signal] ?? 15);

function readLockOwner(lock) {
  try {
    const owner = JSON.parse(fs.readFileSync(lock, 'utf8'));
    if (Number.isSafeInteger(owner?.pid) && owner.pid > 0 &&
        typeof owner.directory === 'string' && path.isAbsolute(owner.directory)) {
      return owner;
    }
  } catch {
    // 持有者可能還在寫入，略過讀不到或無效的內容。
  }
  return null;
}

async function serveWithLock(lock, slot, directory, source, idleMs) {
  // 只在 flock 成功後覆寫原檔，不換 inode。結束後內容可以留下，只有搶鎖失敗才會讀它。
  fs.writeFileSync(lock, `${JSON.stringify({ directory, pid: process.pid })}\n`);
  const worker = spawn(slot, [process.execPath, fileURLToPath(import.meta.url),
    modeInSlot, directory, source, idleMs], { stdio: ['ignore', 'inherit', 'inherit'] });
  // 即使外層異常結束，管線 EOF 也會要求工作槽清理，flock 要等這個命令退出才放鎖。
  const stop = () => worker.kill('SIGTERM');
  process.stdin.once('end', stop).resume();
  for (const signal of Object.keys(signalNumbers)) process.on(signal, stop);
  try {
    return exitCode(...await once(worker, 'exit'));
  } finally {
    for (const signal of Object.keys(signalNumbers)) process.off(signal, stop);
    process.stdin.destroy();
  }
}

export async function startDevWeb(directory, source, idleMs, {
  lock = defaultLock,
  slot = '/var/tmp/locks/web-slot',
} = {}) {
  directory = path.resolve(directory);
  source = path.resolve(source);
  // flock 不等待。由它持有鎖，-o 避免工作槽和 Flutter 子程序繼承鎖。
  const child = spawn('flock', ['-o', '-n', '-E', '75', lock, process.execPath,
    fileURLToPath(import.meta.url), modeWithLock, lock, slot, directory, source, String(idleMs)],
  { detached: true, stdio: ['pipe', 'inherit', 'inherit'] });
  child.stdin.on('error', () => {});
  let requestedSignal;
  const handlers = Object.keys(signalNumbers).map((signal) => [signal, () => {
    requestedSignal ??= signal;
    child.stdin.end();
  }]);
  for (const [signal, handle] of handlers) process.on(signal, handle);
  try {
    const [code, signal] = await once(child, 'exit');
    if (requestedSignal) return exitCode(null, requestedSignal);
    if (code === 75) {
      const owner = readLockOwner(lock);
      if (!owner) throw new Error('已有一份在跑');
      throw new Error(`已有一份常駐 Flutter debug 預覽（PID ${owner.pid}，控制目錄 ${JSON.stringify(owner.directory)}），請先用 stop 結束它`);
    }
    return exitCode(code, signal);
  } finally {
    child.stdin.destroy();
    for (const [signal, handle] of handlers) process.off(signal, handle);
  }
}

export async function devCommand(directory, action) {
  const socket = net.createConnection(controlAt(directory));
  try {
    socket.setTimeout(240_000, () => socket.destroy(new Error(`Flutter ${action} 逾時`)));
    await once(socket, 'connect');
    socket.write(`${action}\n`);
    let result = '';
    for await (const chunk of socket) result += chunk;
    const reply = JSON.parse(result);
    if (reply.error) throw new Error(reply.error);
    return reply;
  } finally {
    socket.destroy();
  }
}

async function freePort() {
  const probe = net.createServer();
  await new Promise((resolve, reject) => probe.once('error', reject).listen(0, '127.0.0.1', resolve));
  const port = probe.address().port;
  await new Promise((resolve) => probe.close(resolve));
  return port;
}

async function serveDevWeb(directory, source, idleMs) {
  const startedAt = Date.now();
  directory = path.resolve(directory);
  source = path.resolve(source);
  if (!Number.isFinite(idleMs) || idleMs <= 0) throw new Error('閒置期限須為正數');
  // 準備工作的目錄也要排隊，只讀取離線相依套件。
  fs.mkdirSync(directory, { mode: 0o700 });
  const project = path.join(directory, 'web-project');
  const staticDir = path.join(directory, 'static');
  let child;
  let idle;
  let stopping = false;
  let resolveStopped;
  const stopped = new Promise((resolve) => { resolveStopped = resolve; });
  let appId;
  let ready = false;
  let nextId = 0;
  const pending = new Map();
  let changing = false;
  const clients = new Set();
  const log = (line) => {
    if (!/debug service|Dart VM Service|DevTools debugger/i.test(line)) console.log(line);
  };
  const resetIdle = () => {
    clearTimeout(idle);
    idle = setTimeout(() => void stop(), idleMs);
  };
  const server = net.createServer((socket) => {
    clients.add(socket);
    socket.on('error', () => {});
    socket.once('close', () => clients.delete(socket));
    socket.setTimeout(240_000, () => socket.destroy());
    let input = '';
    const handle = async (chunk) => {
      input += chunk;
      if (input.length > 64) return socket.destroy();
      if (!input.includes('\n')) return;
      socket.off('data', handle);
      const action = input.trim();
      const reply = (value) => socket.end(JSON.stringify(value));
      if (action === 'stop') {
        reply({ stopped: true });
        return void stop();
      }
      if (!['status', 'reload', 'restart'].includes(action)) return reply({ error: '未知的 Flutter 控制命令' });
      resetIdle();
      if (action === 'status') return reply({ url, ready, staticDir, flutterPid: child?.pid, startedAt });
      if (!ready) return reply({ error: 'Flutter 尚未連上瀏覽器，先開啟預覽' });
      if (changing) return reply({ error: '另一個 Flutter 重新載入正在執行' });
      changing = true;
      const id = ++nextId;
      try {
        const result = await new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error('Flutter 未回應重新載入')), 180_000);
          pending.set(id, (message) => { clearTimeout(timer); resolve(message); });
          child.stdin.write(`${JSON.stringify([{ id, method: 'app.restart', params: {
            appId, fullRestart: action === 'restart', pause: false, reason: 'preview',
          } }])}\n`);
        });
        if (result.error || result.result?.code !== 0) {
          reply({ error: String(result.error?.message || result.result?.message || 'Flutter 重新載入失敗') });
        } else {
          reply({ result: result.result });
        }
      } catch (error) {
        reply({ error: error.message });
      } finally {
        pending.delete(id);
        changing = false;
        if (!stopping) resetIdle();
      }
    };
    socket.setEncoding('utf8').on('data', handle);
  });
  async function stop() {
    if (stopping) return stopped;
    stopping = true;
    clearTimeout(idle);
    server.close();
    // 只處理自己 spawn 並建立的程序群組。SIGTERM 給 Flutter 時必須連 compiler 和 DWDS 一起收掉。
    if (child?.pid) {
      const group = -child.pid;
      const signal = (name) => {
        try { process.kill(group, name); } catch (error) { if (error.code !== 'ESRCH') throw error; }
      };
      signal('SIGTERM');
      for (let i = 0; i < 30; i += 1) {
        try { process.kill(group, 0); } catch (error) { if (error.code === 'ESRCH') break; throw error; }
        await wait(100);
      }
      signal('SIGKILL');
    }
    for (const done of pending.values()) done({ error: { message: 'Flutter 已結束' } });
    for (const socket of clients) socket.destroy();
    resolveStopped();
    return stopped;
  }

  const port = await freePort();
  const url = `http://127.0.0.1:${port}`;
  for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.once(sig, () => void stop());
  try {
    execFileSync('python3', [path.join(source, 'tool/fonts/web_profile.py'), source, project], { stdio: 'inherit' });
    // 對預覽副本代入既有的 --fast 模板值，原始 web/ 維持原狀。
    fs.unlinkSync(path.join(project, 'web'));
    fs.cpSync(path.join(source, 'web'), path.join(project, 'web'), { recursive: true });
    const bootstrap = path.join(project, 'web/flutter_bootstrap.js');
    fs.writeFileSync(bootstrap, fs.readFileSync(bootstrap, 'utf8')
      .replace('__TAP_WASM_MODULE_MAP__', '{}').replace('__TAP_CANVASKIT_BASE_URL__', 'canvaskit/'));
    const flutter = fs.realpathSync(process.env.PREVIEW_FLUTTER || '/opt/flutter/bin/flutter');
    const fontData = fs.readFileSync(path.join(path.dirname(flutter),
      'cache/flutter_web_sdk/lib/ui/src/engine/font_fallback_data.dart'), 'utf8');
    const fonts = [...new Set(fontData.match(/[a-z0-9]+\/v[0-9]+\/[A-Za-z0-9_.-]+\.(?:woff2|ttf|otf)/g))].sort();
    fs.mkdirSync(staticDir);
    fs.writeFileSync(path.join(staticDir, 'index.html'), '<!DOCTYPE html><title>Debug preview support</title>');
    fs.writeFileSync(path.join(staticDir, 'fonts.txt'), `${fonts.join('\n')}\n`);
    execFileSync(flutter, ['pub', 'get', '--offline'], { cwd: project, stdio: 'inherit' });
    child = spawn(flutter, ['run', '-d', 'web-server', '--machine', '--no-dds', '--no-pub', '--web-hostname=127.0.0.1',
      `--web-port=${port}`, '--no-web-resources-cdn'], { cwd: project, detached: true, stdio: ['pipe', 'pipe', 'inherit'] });
    child.stdin.on('error', () => {});
    readline.createInterface({ input: child.stdout }).on('line', (line) => {
      let messages;
      try { messages = JSON.parse(line); } catch { log(line); return; }
      if (!Array.isArray(messages)) return;
      for (const message of messages) {
        if (message.event === 'app.start') appId = message.params.appId;
        if (message.event === 'app.started') ready = true;
        if (message.event === 'app.stop') ready = false;
        if (message.event === 'app.log') log(message.params.log);
        pending.get(message.id)?.(message);
      }
    });
    child.once('error', (error) => { console.error(error.message); process.exitCode = 1; void stop(); });
    child.once('exit', (code) => { if (!stopping) process.exitCode = code || 1; void stop(); });
    await new Promise((resolve, reject) => server.once('error', reject).listen(controlAt(directory), resolve));
    resetIdle();
    console.log(`Debug 預覽控制目錄 ${directory}`);
    await stopped;
  } finally {
    await stop();
    fs.rmSync(directory, { recursive: true, force: true });
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [action, directory, source = 'app', idle = defaultIdleSeconds] = process.argv.slice(2);
  try {
    if (action === modeWithLock) {
      process.exitCode = await serveWithLock(...process.argv.slice(3));
    } else if (!directory || !['serve', 'status', 'reload', 'restart', 'stop', modeInSlot].includes(action)) {
      console.error('用法：dev-web.mjs serve <控制目錄> [app] [閒置秒數]，或 dev-web.mjs status|reload|restart|stop <控制目錄>');
      process.exitCode = 2;
    } else if (action === 'serve') {
      if (process.env.WEB_SLOT_HELD) throw new Error('請直接執行 dev-web.mjs serve，工具會在取得常駐鎖後進工作槽');
      const idleMs = Number(idle) * 1000;
      if (!Number.isFinite(idleMs) || idleMs <= 0) throw new Error('閒置期限須為正數');
      process.exitCode = await startDevWeb(directory, source, idleMs);
    } else if (action === modeInSlot) {
      await serveDevWeb(directory, source, Number(idle));
    } else {
      console.log(JSON.stringify(await devCommand(directory, action)));
    }
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
