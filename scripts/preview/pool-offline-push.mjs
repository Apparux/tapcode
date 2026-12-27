#!/usr/bin/env node
// 來源離線時先記下推送的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它）與 A（這裡另開的第二台，共享資料夾）。B 經這裡的轉發連 A，關掉轉發就是離線：
// 1. 離線時在副本詳情按「恢复连接后推送」：寫明正在等待；恢復連線後自動送出，A 的檔案改好，B 收到一則結果通知。
// 2. 離線時再記下一次，等待期間 A 也改了：恢復連線後停下並寫明原因，兩邊的檔案都不動。
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { click, find, openFresh, run, sleep, startBackend, until, waitText } from './kit.mjs';

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 5000, ...match }).then(
    () => true,
    () => false,
  );

/// 可以關掉的轉發：關掉時結束現有的連線，也不接新的。
async function link(port) {
  const open = new Set();
  let online = true;
  const server = net.createServer((client) => {
    if (!online) return client.destroy();
    const upstream = net.connect(port, '127.0.0.1');
    for (const side of [client, upstream]) {
      open.add(side);
      side.on('error', () => side.destroy()).on('close', () => {
        open.delete(side);
        client.destroy();
        upstream.destroy();
      });
    }
    client.pipe(upstream).pipe(client);
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    set(value) {
      online = value;
      if (!value) for (const side of open) side.destroy();
    },
    close: () => server.close(),
  };
}

await run(
  async ({ backend: b, report, opts, eachView }) => {
    const a = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
    const wire = await link(Number(new URL(a.url).port));
    try {
      await a.api('PUT', '/system/identity', { name: 'MacBook' });
      await b.api('PUT', '/system/identity', { name: 'dev-linux' });
      const bId = (await b.api('GET', '/info')).backendId;
      const server = await b.api('POST', '/servers', { url: wire.url, token: a.token });
      await b.api('PATCH', `/servers/${server.id}`, { name: 'MacBook' });
      await until(
        'A 登記 B',
        async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
        30000,
      );
      let current = null;
      const row = async () => (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === current.id);
      const state = (want) => until(`副本是 ${want}`, async () => (await row()).state === want, 40000);

      await eachView(
        async ({ page, view, shoot, check }) => {
          const { source, dir, id } = current;
          const scroll = async () => {
            await page.mouse.move(view.width / 2, view.height / 2);
            await page.mouse.wheel(0, 2000);
            await sleep(500);
          };
          const queue = async () => {
            await find(page, '恢复连接后推送', { role: 'button', timeout: 20000 });
            await scroll();
            await click(page, view, '恢复连接后推送', { role: 'button' });
            await click(page, view, (n) => n.role === 'button' && /^提交全部修改并推送$|^推送提交$/.test(n.label));
            await waitText(page, '恢复连接后推送', { timeout: 10000 });
            await until('後端已記下', async () => (await row()).queuedPush?.commit, 15000);
          };

          fs.writeFileSync(path.join(dir, 'notes.md'), '# 笔记\n\n- 离线时写的\n');
          wire.set(false);
          await state('disconnected');
          await openFresh(page, b, view, `#/pool/replica/${id}?server=${bId}`);
          await scroll();
          await shoot('01-offline');
          await queue();
          await sleep(800);
          await scroll();
          await shoot('02-waiting');
          check('寫明正在等待恢復連線', await has(page, '等待「MacBook」恢复连接后推送'));
          check('等待中只有一則橫幅', !(await has(page, /已记录这次推送/, { timeout: 500 })));
          check('離線期間 A 沒有變', !fs.readFileSync(path.join(source, 'notes.md'), 'utf8').includes('离线'));
          wire.set(true);
          await until('自動送出', async () => (await row()).latestPush?.state === 'synced', 40000);
          check('A 的檔案已寫回', fs.readFileSync(path.join(source, 'notes.md'), 'utf8').includes('离线时写的'));
          await waitText(page, '等待「MacBook」恢复连接后推送', { gone: true, timeout: 15000 });
          await sleep(500);
          await shoot('03-sent');

          fs.writeFileSync(path.join(dir, 'notes.md'), '# 笔记\n\n- 副本又写的\n');
          wire.set(false);
          await state('disconnected');
          await queue();
          fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- MacBook 改的\n');
          wire.set(true);
          await waitText(page, '自动推送未完成', { timeout: 40000 });
          await sleep(500);
          await scroll();
          await shoot('04-stopped');
          check('停下時 A 的檔案不動', fs.readFileSync(path.join(source, 'notes.md'), 'utf8').includes('MacBook 改的'));
          check('副本的檔案不動', fs.readFileSync(path.join(dir, 'notes.md'), 'utf8').includes('副本又写的'));
        },
        {
          open: async (view) => {
            wire.set(true);
            const source = path.join(a.root, `share-${view.id}`);
            fs.mkdirSync(source, { recursive: true });
            fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n');
            const share = await a.api('POST', '/pool/shares', {
              path: source,
              name: `api-core-${view.id}`,
              excludes: [],
              peers: [bId],
              useGitignore: true,
            });
            await until(
              'B 看得到共享',
              async () =>
                (await b.api('GET', `/pool/servers/${server.id}/available`)).shares.some((s) => s.id === share.id),
              30000,
            );
            const { id } = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share.id });
            await b.api('POST', `/pool/replicas/${id}/clone`);
            current = { id, source };
            current.dir = (await row()).path;
          },
        },
      );
    } finally {
      wire.set(true);
      wire.close();
      await a.stop().catch(() => {});
      const left = a.leftovers();
      report.check('', '收尾：A 測試後端已結束', left.length === 0, left.join('；'));
      a.cleanup();
    }
  },
  { env: { TAP_CODE_POOL_FETCH_INTERVAL_SECS: '2' } },
);
