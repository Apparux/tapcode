#!/usr/bin/env node
// 檢查 scripts/preview/kit.mjs 的暫存目錄與呼叫端 root 收尾行為：
// 1. 傳入已存在且含檔案的 root：正常結束（即使未呼叫 cleanup）、中途 SIGINT、啟動失敗，收尾後目錄與原有檔案均保留且無殘留程序；
// 2. 未傳入 root（工具自建 mkdtemp）：正常結束與中途 SIGINT 後均確實刪除暫存目錄且無殘留程序。
//
// 可單獨執行（預設自建假後端，不需建置 Rust／Flutter），亦可透過 --server 與 --app 指向真實建置測試：
//   node scripts/preview/kit-check.mjs [--server <path> --app <path>]
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const KIT_URL = pathToFileURL(path.join(HERE, 'kit.mjs')).href;

function argValue(name) {
  const idx = process.argv.indexOf(`--${name}`);
  return idx >= 0 ? process.argv[idx + 1] : null;
}

const work = fs.realpathSync(fs.mkdtempSync(path.join(process.env.PREVIEW_TMP || os.tmpdir(), 'kit-check-')));

function makeFakeServer(dir, { failServe = false } = {}) {
  const file = path.join(dir, failServe ? 'fake-server-fail.mjs' : 'fake-server.mjs');
  const script = `#!/usr/bin/env node
import http from 'node:http';
const args = process.argv.slice(2);
if (args.includes('token') && args.includes('create')) {
  console.log(JSON.stringify({ token: 'fake-token' }));
  process.exit(0);
}
if (args.includes('serve')) {
  ${failServe ? 'console.error("simulated startup failure"); process.exit(2);' : `
  const srv = http.createServer((req, res) => {
    res.setHeader('content-type', 'application/json');
    if (req.url === '/api/v1/sessions') return res.end('[]');
    res.end('{}');
  });
  srv.listen(0, '127.0.0.1', () => {
    const { port } = srv.address();
    console.log('listening http://127.0.0.1:' + port);
  });
  process.on('SIGTERM', () => srv.close(() => process.exit(0)));
  `}
}
`;
  fs.writeFileSync(file, script, { mode: 0o755 });
  return file;
}

function makeFakeApp(dir) {
  const appDir = path.join(dir, 'fake-app');
  fs.mkdirSync(appDir, { recursive: true });
  fs.writeFileSync(path.join(appDir, 'index.html'), '<!doctype html><title>fake</title>');
  return appDir;
}

function runChild(code, env) {
  return spawnSync(process.execPath, ['--input-type=module', '-e', code], {
    encoding: 'utf8',
    env: { ...process.env, ...env },
    timeout: 30000,
  });
}

function runChildWithSigint(code, env) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ['--input-type=module', '-e', code], {
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    let sent = false;
    const timer = setTimeout(() => {
      try {
        child.kill('SIGKILL');
      } catch {}
      reject(new Error(`子程序逾時未結束\nstdout=${stdout}\nstderr=${stderr}`));
    }, 30000);
    child.stdout.on('data', (chunk) => {
      stdout += chunk.toString();
      if (!sent && stdout.includes('READY ')) {
        sent = true;
        child.kill('SIGINT');
      }
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk.toString();
    });
    child.on('exit', (status, signal) => {
      clearTimeout(timer);
      resolve({ status, signal, stdout, stderr });
    });
    child.on('error', (err) => {
      clearTimeout(timer);
      reject(err);
    });
  });
}

async function main() {
  const server = argValue('server') || makeFakeServer(work);
  const failServer = makeFakeServer(work, { failServe: true });
  const app = argValue('app') || makeFakeApp(work);
  const { leftovers } = await import(KIT_URL);

  // 1. 傳入已存在且含檔案的 root：正常 stop() 後不呼叫 cleanup() 直接結束程序，目錄與舊檔須保留。
  {
    const callerRoot = path.join(work, 'caller-normal');
    const keepFile = path.join(callerRoot, 'out', 'earlier-screenshot.png');
    fs.mkdirSync(path.dirname(keepFile), { recursive: true });
    fs.writeFileSync(keepFile, 'keep-me-normal');

    const res = runChild(
      `import { startBackend } from ${JSON.stringify(KIT_URL)};
       const b = await startBackend({ server: process.env.S, app: process.env.A, root: process.env.R });
       await b.stop();`,
      { S: server, A: app, R: callerRoot },
    );
    assert.equal(res.status, 0, `情境 1 失敗：${res.stderr}`);
    assert.equal(fs.existsSync(keepFile), true, '正常結束後呼叫端 root 內既有檔案不應被刪除');
    assert.equal(fs.readFileSync(keepFile, 'utf8'), 'keep-me-normal');
    assert.deepEqual(leftovers(path.join(callerRoot, 'data')), [], '正常結束後不應有殘留後端程序');
    console.log('通過：傳入既有 root 正常結束（未呼叫 cleanup）後目錄與檔案保留、無殘留程序');
  }

  // 2. 傳入已存在且含檔案的 root：執行中途收到 SIGINT，目錄與舊檔須保留且程序已收掉。
  {
    const callerRoot = path.join(work, 'caller-sigint');
    const keepFile = path.join(callerRoot, 'out', 'earlier-screenshot.png');
    fs.mkdirSync(path.dirname(keepFile), { recursive: true });
    fs.writeFileSync(keepFile, 'keep-me-sigint');

    const res = await runChildWithSigint(
      `import { startBackend, sleep } from ${JSON.stringify(KIT_URL)};
       const b = await startBackend({ server: process.env.S, app: process.env.A, root: process.env.R });
       console.log('READY ' + b.root);
       await sleep(60000);`,
      { S: server, A: app, R: callerRoot },
    );
    assert.equal(res.status, 130, `情境 2 結束碼應為 130，實際 ${res.status} (${res.signal})：${res.stderr}`);
    assert.equal(fs.existsSync(keepFile), true, 'SIGINT 後呼叫端 root 內既有檔案不應被刪除');
    assert.equal(fs.readFileSync(keepFile, 'utf8'), 'keep-me-sigint');
    await new Promise((r) => setTimeout(r, 300));
    assert.deepEqual(leftovers(path.join(callerRoot, 'data')), [], 'SIGINT 後不應有殘留後端程序');
    console.log('通過：傳入既有 root 中途 SIGINT 後目錄與檔案保留、無殘留程序');
  }

  // 3. 傳入已存在且含檔案的 root：後端啟動失敗，目錄與舊檔須保留。
  {
    const callerRoot = path.join(work, 'caller-fail');
    const keepFile = path.join(callerRoot, 'out', 'earlier-screenshot.png');
    fs.mkdirSync(path.dirname(keepFile), { recursive: true });
    fs.writeFileSync(keepFile, 'keep-me-fail');

    const res = runChild(
      `import { startBackend } from ${JSON.stringify(KIT_URL)};
       try {
         await startBackend({ server: process.env.S, app: process.env.A, root: process.env.R, startupTimeout: 5000 });
         process.exit(99);
       } catch (e) {
         console.error(e.message);
         process.exit(0);
       }`,
      { S: failServer, A: app, R: callerRoot },
    );
    assert.equal(res.status, 0, `情境 3 應捕捉啟動失敗：${res.stderr}`);
    assert.equal(fs.existsSync(keepFile), true, '啟動失敗後呼叫端 root 內既有檔案不應被刪除');
    assert.equal(fs.readFileSync(keepFile, 'utf8'), 'keep-me-fail');
    console.log('通過：傳入既有 root 啟動失敗後目錄與檔案保留');
  }

  // 4. 未傳入 root（工具自建 mkdtemp）：正常結束與中途 SIGINT 均應刪除暫存目錄。
  {
    const tmpRoot = path.join(work, 'auto-tmp');
    fs.mkdirSync(tmpRoot, { recursive: true });

    const normalRes = runChild(
      `import { startBackend } from ${JSON.stringify(KIT_URL)};
       const b = await startBackend({ server: process.env.S, app: process.env.A });
       console.log('ROOT ' + b.root);
       await b.stop();
       b.cleanup();`,
      { S: server, A: app, PREVIEW_TMP: tmpRoot },
    );
    assert.equal(normalRes.status, 0, `情境 4a 失敗：${normalRes.stderr}`);
    const normalDir = normalRes.stdout.match(/ROOT (.+)/)?.[1]?.trim();
    assert.ok(normalDir, `未印出 ROOT：${normalRes.stdout}`);
    assert.equal(fs.existsSync(normalDir), false, '工具自建暫存目錄於正常收尾後應刪除');

    const sigintRes = await runChildWithSigint(
      `import { startBackend, sleep } from ${JSON.stringify(KIT_URL)};
       const b = await startBackend({ server: process.env.S, app: process.env.A });
       console.log('READY ' + b.root);
       await sleep(60000);`,
      { S: server, A: app, PREVIEW_TMP: tmpRoot },
    );
    assert.equal(sigintRes.status, 130, `情境 4b 結束碼應為 130：${sigintRes.stderr}`);
    const sigintDir = sigintRes.stdout.match(/READY (.+)/)?.[1]?.trim();
    assert.ok(sigintDir, `未印出 READY：${sigintRes.stdout}`);
    assert.equal(fs.existsSync(sigintDir), false, '工具自建暫存目錄於 SIGINT 後應刪除');
    console.log('通過：未傳入 root 時正常結束與 SIGINT 皆確實刪除自建暫存目錄');
  }
}

try {
  await main();
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
