import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import test from 'node:test';

const runner = `
import { startDevWeb } from ${JSON.stringify(new URL('./dev-web.mjs', import.meta.url).href)};
const [lock, slot, directory] = process.argv.slice(1);
try { process.exitCode = await startDevWeb(directory, '.', 900000, { lock, slot }); }
catch (error) { console.error(error.message); process.exitCode = 1; }
`;

async function fixture(t) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'preview-dev-lock-'));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const lock = path.join(root, 'dev-web.lock');
  const slot = path.join(root, 'fake-slot');
  // 模擬已進工作槽，不啟動 Flutter，也完全不使用遠端共用鎖。
  await fs.writeFile(slot, '#!/bin/sh\necho "slot $$"\nexec sleep 30\n', { mode: 0o700 });
  const start = (name) => {
    const directory = path.join(root, name);
    const child = spawn(process.execPath, ['--input-type=module', '-e', runner, lock, slot, directory]);
    const exit = once(child, 'close');
    const exited = once(child, 'exit');
    let output = '';
    let error = '';
    let worker;
    child.stdout.on('data', chunk => { output += chunk; });
    child.stderr.on('data', chunk => { error += chunk; });
    const rl = readline.createInterface({ input: child.stdout });
    const entered = Promise.race([
      once(rl, 'line').then(([line]) => (worker = Number(line.match(/^slot (\d+)$/)[1]))),
      exit.then(() => { throw new Error(error || '未進入測試工作槽'); }),
    ]);
    // 被拒絕的執行個體只檢查退出，不等工作槽。
    entered.catch(() => {});
    t.after(async () => {
      if (child.exitCode === null && child.signalCode === null) child.kill('SIGTERM');
      await exited;
      // 異常退出可能留下測試用的 sleep。若斷言提早失敗，也要先收掉它再等管線關閉。
      if (worker && child.exitCode === 137) {
        try { process.kill(worker, 'SIGTERM'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
      }
      await exit;
    });
    return { child, directory, entered, exit, exited, messages: () => ({ output, error }) };
  };
  return { start, lock };
}

async function rejected(start) {
  const [code] = await start.exit;
  assert.equal(code, 1);
  const { output, error } = start.messages();
  assert.equal(output, '', '衝突時不能進工作槽');
  return error.trim();
}

test('第二份 serve 在工作槽前失敗，顯示控制目錄，停止後可再次啟動', { timeout: 5000 }, async (t) => {
  const { start, lock } = await fixture(t);
  const first = start('第一份 control');
  await first.entered;
  const owner = JSON.parse(await fs.readFile(lock, 'utf8'));
  assert.equal(owner.directory, first.directory);
  const error = await rejected(start('第二份'));
  assert.ok(error.includes(first.directory), error);
  assert.ok(error.includes(`PID ${owner.pid}`), error);
  // 用不同的控制目錄作探針，確認失敗訊息只使用鎖檔內容。
  const marker = `${first.directory}-marker`;
  await fs.writeFile(lock, JSON.stringify({ ...owner, directory: marker }));
  assert.ok((await rejected(start('探針'))).includes(JSON.stringify(marker)));
  first.child.kill('SIGTERM');
  await first.exit;
  const next = start('第二份');
  assert.ok(await next.entered);
  next.child.kill('SIGTERM');
  await next.exit;
});

test('鎖檔內容不完整時只顯示已有一份在跑', { timeout: 5000 }, async (t) => {
  const { start, lock } = await fixture(t);
  const first = start('第一份');
  await first.entered;
  for (const invalid of ['', '{"pid":', '{"pid":23}', '{"pid":23,"directory":"relative"}']) {
    await fs.writeFile(lock, invalid);
    assert.equal(await rejected(start('衝突')), '已有一份在跑');
  }
});

test('flock 持有者異常退出後，子程序仍在也不會留住鎖', { timeout: 5000 }, async (t) => {
  const { start, lock } = await fixture(t);
  const first = start('異常退出');
  const worker = await first.entered;
  const owner = JSON.parse(await fs.readFile(lock, 'utf8'));
  const error = await rejected(start('衝突'));
  assert.ok(error.includes(first.directory), error);
  process.kill(owner.pid, 'SIGKILL');
  // 第一份的 stdout 仍由工作程序持有，因此只等鎖持有者退出所造成的 Node 結束，不等 pipe 關閉。
  await first.exited;
  const next = start('接替');
  assert.ok(await next.entered);
  next.child.kill('SIGTERM');
  await next.exit;
  process.kill(worker, 'SIGTERM');
});
