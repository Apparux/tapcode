#!/usr/bin/env node
// 取得共享副本的進度與取消的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它）與 A（這裡另開的第二台，共享一個 24 MB 的資料夾）。B 經這裡的限速轉發連 A，取得要十幾秒：
// 1. 副本詳情按「取得本地副本」：看得到已接收的比例與大小；取消後回到尚未取得，不顯示錯誤。
// 2. 共享清單裡同一列的進度（由另一個頁面開始的取得也跟得上）。
// 3. 新會話選這個副本送出：進度在頁面頂部；取消後草稿保留；再送一次，取得完成後會話開始。
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import {
  click,
  enableSemantics,
  find,
  labelList,
  openFresh,
  run,
  sleep,
  startBackend,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 5000, ...match }).then(
    () => true,
    () => false,
  );

/// 轉發到 [port]，回程每條連線限速（每秒位元組）；`rate` 可中途改。
async function throttle(port) {
  const link = { rate: Infinity, url: '', close: () => server.close() };
  const server = net.createServer((client) => {
    const upstream = net.connect(port, '127.0.0.1');
    const end = () => {
      client.destroy();
      upstream.destroy();
    };
    for (const side of [client, upstream]) side.on('error', end).on('close', end);
    client.pipe(upstream);
    upstream.on('data', (chunk) => {
      client.write(chunk);
      if (link.rate === Infinity) return;
      upstream.pause();
      setTimeout(() => upstream.resume(), (chunk.length / link.rate) * 1000);
    });
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  link.url = `http://127.0.0.1:${server.address().port}`;
  return link;
}

await run(async ({ backend: b, report, opts, eachView }) => {
  const a = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
  const link = await throttle(Number(new URL(a.url).port));
  try {
    await a.api('PUT', '/system/identity', { name: 'dev-linux' });
    await b.api('PUT', '/system/identity', { name: '笔记本' });
    const bId = (await b.api('GET', '/info')).backendId;
    const server = await b.api('POST', '/servers', { url: link.url, token: a.token });
    await b.api('PATCH', `/servers/${server.id}`, { name: 'dev-linux' });
    await until(
      'A 登記 B',
      async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
      30000,
    );
    let replica = null;
    const row = async () => (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === replica);
    const settled = (state) => until(`副本是 ${state}`, async () => (await row()).state === state, 40000);

    await eachView(
      async ({ page, view, shoot, check }) => {
        const name = `design-assets-${view.id}`;
        // 電腦的設定是對話框：被框裁掉的按鈕仍在視窗內，不先捲到底會點到框外而關閉。
        const scroll = async () => {
          await page.mouse.move(view.width / 2, view.height / 2);
          await page.mouse.wheel(0, 2000);
          await sleep(500);
        };
        const receiving = (node) => /正在接收 \d+% · [\d.]+ MB/.test(node.label);
        link.rate = 1.5 * 1024 * 1024;

        // 1. 副本詳情。
        await openFresh(page, b, view, `#/pool/replica/${replica}?server=${bId}`);
        await find(page, '取得本地副本', { role: 'button' });
        await scroll();
        await click(page, view, '取得本地副本', { role: 'button' });
        await find(page, receiving, { timeout: 15000 });
        await sleep(2500);
        await shoot('01-detail');
        check('詳情寫著已接收的比例與大小', await has(page, receiving), (await labelList(page)).join('｜').slice(0, 300));
        await click(page, view, '取消', { role: 'button', exact: true });
        await settled('not_cloned');
        check('取消後可再次取得', await has(page, '取得本地副本', { role: 'button' }));
        check('取消不當成錯誤', !(await has(page, '已取消', { timeout: 500 })));
        await shoot('02-cancelled');

        // 2. 清單：這次的取得由接口開始，頁面跟著看。
        await click(page, view, '返回共享文件夹', { role: 'button', exact: true });
        await sleep(600);
        await b.api('POST', `/pool/replicas/${replica}/clone`, { background: true });
        await find(page, receiving, { timeout: 15000 });
        await scroll();
        await sleep(1000);
        await shoot('03-list');
        check('清單跟得上別處開始的取得', await has(page, receiving));
        await click(page, view, '取消', { role: 'button', exact: true });
        await settled('not_cloned');

        // 3. 新會話。
        await page.goto(`${b.url}/#/`);
        await page.reload();
        await page.waitForSelector('flutter-view', { timeout: 30000 });
        await sleep(1200);
        await enableSemantics(page);
        await takeInputHere(page, view);
        const picker = (node) => node.role === 'button' && node.label.startsWith('项目目录：');
        if (!(await has(page, picker))) {
          if (view.mobile) {
            await click(page, view, '查看会话', { role: 'button', exact: true });
            await sleep(700);
          }
          await click(page, view, '新会话', { role: 'button', exact: true, nth: 0 });
          await sleep(700);
        }
        await click(page, view, picker);
        await sleep(300);
        await click(page, view, (node) => node.role === 'button' && node.label.startsWith(`${name}，`));
        await sleep(300);
        await click(page, view, (node) =>
          view.mobile
            ? node.role === 'textarea' && node.label.startsWith('第一句话')
            : node.role === 'input' && node.label === '第一句话',
        );
        await sleep(250);
        if (view.mobile) await page.keyboard.insertText('整理素材清单');
        else await page.keyboard.type('整理素材清单', { delay: 20 });
        await sleep(300);
        await click(page, view, '发送并开始会话', { role: 'button' });
        await find(page, receiving, { timeout: 15000 });
        await sleep(1500);
        await shoot('04-new-session');
        await click(page, view, '取消', { role: 'button', exact: true });
        await settled('not_cloned');
        await sleep(1500);
        await shoot('05-draft-kept');
        check('取消後沒有開會話', (await b.sessions()).every((s) => s.poolReplicaId !== replica));
        link.rate = Infinity;
        await click(page, view, '发送并开始会话', { role: 'button' });
        await waitText(page, '已处理：整理素材清单', { timeout: 40000 });
        check('再送一次：取得完成後會話開始，草稿沒有丟', (await row()).state === 'ready');
      },
      {
        open: async (view) => {
          link.rate = Infinity;
          const source = path.join(a.root, `share-${view.id}`);
          fs.mkdirSync(source, { recursive: true });
          for (let n = 1; n <= 12; n++) {
            fs.writeFileSync(path.join(source, `cover-${n}.bin`), crypto.randomBytes(2 * 1024 * 1024));
          }
          const share = await a.api('POST', '/pool/shares', {
            path: source,
            name: `design-assets-${view.id}`,
            excludes: [],
            peers: [bId],
            useGitignore: true,
          });
          await b.api('GET', `/pool/servers/${server.id}/available`);
          replica = (await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share.id })).id;
        },
      },
    );
  } finally {
    link.close();
    await a.stop().catch(() => {});
    const left = a.leftovers();
    report.check('', '收尾：A 測試後端已結束', left.length === 0, left.join('；'));
    a.cleanup();
  }
});
