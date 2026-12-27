#!/usr/bin/env node
// 寫回衝突逐檔處理的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：A（kit 開的那台，頁面連它，共享資料夾）
// 與 B（這裡另開的第二台，取得副本並推送）。推送收下、寫回之前用掛勾改掉 A 的兩個檔，製造兩個衝突：
// 1. 衝突頁展開差異：看得到本機目前的內容與推送過來的內容。
// 2. 一個採用 B、一個保留本機；沒選完不能送出，選完才能確認。
// 3. 處理後 A 的檔案照選擇寫好，沒有衝突的檔案照常寫回，共享恢復同步。
import fs from 'node:fs';
import path from 'node:path';
import { click, find, openFresh, run, sleep, startBackend, until, waitText } from './kit.mjs';

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 5000, ...match }).then(
    () => true,
    () => false,
  );

const CONFIG = (port, mode) =>
  ['[server]', 'host = "0.0.0.0"', `port = ${port}`, `mode = "${mode}"`, '', '[log]', 'level = "info"', ''].join('\n');

await run(async ({ backend: a, report, opts, eachView }) => {
  const b = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
  try {
    await a.api('PUT', '/system/identity', { name: 'MacBook' });
    await b.api('PUT', '/system/identity', { name: 'dev-linux' });
    const bId = (await b.api('GET', '/info')).backendId;
    const aId = (await a.api('GET', '/info')).backendId;
    const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
    await until(
      'A 登記 B',
      async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
      30000,
    );
    let share = null;
    let source = null;
    const read = (name) => fs.readFileSync(path.join(source, name), 'utf8');

    await eachView(
      async ({ page, view, shoot, check }) => {
        // 電腦的設定是對話框：被框裁掉的按鈕仍在視窗內，先把要按的捲到畫面中間。
        const tap = async (target, match = {}) => {
          for (let turn = 0; turn < 12; turn++) {
            const node = await find(page, target, { timeout: 8000, ...match });
            const y = node.y - view.height / 2;
            if (Math.abs(y) < view.height * 0.22) break;
            await page.mouse.move(view.width / 2 + (view.mobile ? 0 : 120), view.height / 2);
            await page.mouse.wheel(0, Math.max(-400, Math.min(400, y)));
            await sleep(350);
            const after = await find(page, target, { timeout: 8000, ...match });
            if (Math.abs(after.y - node.y) < 2) break;
          }
          await click(page, view, target, match);
          await sleep(500);
        };

        await openFresh(page, a, view, `#/pool/share/${share}?server=${aId}`);
        // 通知的網址直接到處理頁。
        await find(page, '确认处理并恢复同步', { role: 'button', timeout: 20000 });
        await tap('查看差异', { role: 'button', nth: 0 });
        check('差異寫明哪一邊是哪一邊', await has(page, '− 本机当前内容，＋ 「dev-linux」推送的内容'));
        await sleep(800);
        await shoot('01-compare');

        const theirs = (n) => /^采用对方$/.test(n.label);
        const mine = (n) => /^保留本机$/.test(n.label);
        await tap(theirs, { nth: 0 });
        check('沒選完時寫明還差幾個', await has(page, '还有 1 个冲突文件未选择版本。'));
        await tap(mine, { nth: 1 });
        await shoot('02-picked');
        await tap('确认处理并恢复同步', { role: 'button' });
        check('確認前寫明各幾個', await has(page, (n) => /1 个采用「dev-linux」的版本，1 个保留本机内容/.test(n.label)));
        await sleep(800);
        await shoot('03-confirm');
        await tap('确认按选择处理', { role: 'button' });
        await waitText(page, '该目录的写回冲突已处理完成', { timeout: 20000 });
        await sleep(500);
        await shoot('04-done');
        check('採用 B 的檔案已寫入', read('config.toml') === CONFIG(8080, 'release'));
        check('保留本機的檔案沒有動', read('notes.md') === '# 笔记\n\n- MacBook 改的\n');
        check('沒有衝突的檔案照常寫回', read('added.md') === '新增的文件\n');
        const now = (await a.api('GET', '/pool/shares')).shares.find((s) => s.id === share);
        check('共享恢復同步', now.state === 'active', now.state);
      },
      {
        open: async (view) => {
          source = path.join(a.root, `share-${view.id}`);
          fs.mkdirSync(source, { recursive: true });
          fs.writeFileSync(path.join(source, 'config.toml'), CONFIG(3000, 'debug'));
          fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n');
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
          const dir = (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === replica.id).path;
          // 收下之後、寫回之前，A 的使用者改了同樣兩個檔。
          const mine = path.join(a.root, `mine-${view.id}`);
          fs.mkdirSync(mine, { recursive: true });
          fs.writeFileSync(path.join(mine, 'config.toml'), CONFIG(4000, 'debug'));
          fs.writeFileSync(path.join(mine, 'notes.md'), '# 笔记\n\n- MacBook 改的\n');
          const hooks = path.join(a.dirs.data, 'pool', 'shares', share, 'shadow.git', 'hooks');
          fs.mkdirSync(hooks, { recursive: true });
          fs.writeFileSync(path.join(hooks, 'post-receive'), `#!/bin/sh\ncp '${mine}'/* '${source}'/\n`, { mode: 0o755 });
          fs.writeFileSync(path.join(dir, 'config.toml'), CONFIG(8080, 'release'));
          fs.writeFileSync(path.join(dir, 'notes.md'), '# 笔记\n\n- 副本改的\n');
          fs.writeFileSync(path.join(dir, 'added.md'), '新增的文件\n');
          await b.api('POST', `/pool/replicas/${replica.id}/push`, { message: '更新配置' }).catch(() => {});
          fs.rmSync(path.join(hooks, 'post-receive'), { force: true });
          await until(
            'A 停止寫回',
            async () => (await a.api('GET', '/pool/shares')).shares.find((s) => s.id === share).state === 'blocked',
            20000,
          );
        },
      },
    );
  } finally {
    await b.stop().catch(() => {});
    const left = b.leftovers();
    report.check('', '收尾：B 測試後端已結束', left.length === 0, left.join('；'));
    b.cleanup();
  }
});
