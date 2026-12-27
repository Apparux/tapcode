#!/usr/bin/env node
// 共享資料夾通知的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：A（kit 開的那台，頁面連它，共享資料夾）與
// B（這裡另開的第二台，取得副本並推送）。A 沒有頁面在眼前時，用寫回前的掛勾改掉同一個檔製造衝突：
// 1. A 的通知串流收到一則「已停止写回」，網址指到這個共享。
// 2. 用通知的網址打開頁面，直接到衝突的處理頁，返回是共享詳情；網址改回正在看的會話。
// 3. 頁面開著時再點同一則（改網址的 #）：關掉之後一樣打開。
import fs from 'node:fs';
import path from 'node:path';
import { click, find, openFresh, run, sleep, startBackend, until, waitText } from './kit.mjs';

/// 只有衝突的處理頁才有的主按鈕（詳情頁的橫幅也寫「写回已停止」）。
const RESOLVE = '确认处理并恢复同步';

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 5000, ...match }).then(
    () => true,
    () => false,
  );

/// 連著那台的通知串流，收到的每一則放進 [notices]。
async function listen(backend, notices, signal) {
  const response = await fetch(`${backend.url}/api/v1/push/stream`, {
    headers: { authorization: `Bearer ${backend.token}` },
    signal,
  });
  (async () => {
    let rest = '';
    for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
      rest += chunk;
      const parts = rest.split('\n\n');
      rest = parts.pop();
      for (const part of parts) if (part.startsWith('data:')) notices.push(JSON.parse(part.slice(5)));
    }
  })().catch(() => {});
}

await run(async ({ backend: a, report, opts, eachView }) => {
  const b = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
  const stop = new AbortController();
  const notices = [];
  try {
    await a.api('PUT', '/system/identity', { name: 'dev-linux' });
    await b.api('PUT', '/system/identity', { name: '笔记本' });
    const bId = (await b.api('GET', '/info')).backendId;
    const aId = (await a.api('GET', '/info')).backendId;
    const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
    await until(
      'A 登記 B',
      async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
      30000,
    );
    await listen(a, notices, stop.signal);
    let share = null;
    let link = null;

    await eachView(
      async ({ page, view, shoot, check }) => {
        const name = `api-core-${view.id}`;
        await openFresh(page, a, view, link);
        check('通知的網址直接到衝突的處理頁', await has(page, RESOLVE, { role: 'button', timeout: 20000 }));
        await shoot('01-from-notice');
        check(
          '網址不再停在通知的位置',
          !(await page.evaluate(() => location.hash)).startsWith('#/pool/'),
          await page.evaluate(() => location.hash),
        );
        await click(page, view, view.mobile ? `返回${name}` : '返回上一层', { role: 'button', exact: true });
        await waitText(page, RESOLVE, { gone: true });
        await sleep(1500);
        check(
          '返回後是共享詳情，不再自動打開',
          (await has(page, '处理冲突', { role: 'button', nth: 0 })) && !(await has(page, RESOLVE, { timeout: 500 })),
        );
        await shoot('01b-back');
        await page.keyboard.press('Escape');
        await sleep(600);
        await page.evaluate((hash) => (location.hash = hash), `/pool/share/${share}?server=${aId}`);
        check('頁面開著時再點一次一樣直達', await has(page, RESOLVE, { role: 'button', timeout: 20000 }));
        await sleep(600);
        await shoot('02-again');
      },
      {
        open: async (view) => {
          notices.length = 0;
          const source = path.join(a.root, `share-${view.id}`);
          fs.mkdirSync(source, { recursive: true });
          const file = path.join(source, 'notes.md');
          fs.writeFileSync(file, '# 笔记\n');
          share = (
            await a.api('POST', '/pool/shares', {
              path: source,
              name: `api-core-${view.id}`,
              excludes: [],
              peers: [bId],
              useGitignore: true,
            })
          ).id;
          await b.api('GET', `/pool/servers/${server.id}/available`);
          const replica = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share });
          await b.api('POST', `/pool/replicas/${replica.id}/clone`);
          const row = (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === replica.id);
          const hooks = path.join(a.dirs.data, 'pool', 'shares', share, 'shadow.git', 'hooks');
          fs.mkdirSync(hooks, { recursive: true });
          fs.writeFileSync(path.join(hooks, 'post-receive'), `#!/bin/sh\nprintf '# 来源改过\\n' > '${file}'\n`, {
            mode: 0o755,
          });
          fs.writeFileSync(path.join(row.path, 'notes.md'), '# 笔记本改过\n');
          await b.api('POST', `/pool/replicas/${replica.id}/push`, { message: '更新笔记' }).catch(() => {});
          fs.rmSync(path.join(hooks, 'post-receive'), { force: true });
          const mine = () => notices.filter((n) => n.event === 'shared_folder' && n.url.includes(share));
          await until('A 收到通知', async () => mine().length > 0, 20000);
          await sleep(1500);
          report.check(view, '衝突只通知一次', mine().length === 1, `${mine().length} 則`);
          report.check(view, '通知的標題寫明哪個共享', mine()[0].title.includes(`api-core-${view.id}`), mine()[0].title);
          link = mine()[0].url.slice(1);
        },
      },
    );
  } finally {
    stop.abort();
    await b.stop().catch(() => {});
    const left = b.leftovers();
    report.check('', '收尾：B 測試後端已結束', left.length === 0, left.join('；'));
    b.cleanup();
  }
});
