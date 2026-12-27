#!/usr/bin/env node
// 開新會話前檢查共享副本的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它）與 A（這裡另開的第二台，共享資料夾給 B）。B 先取得副本，之後在新會話頁選這個副本送出：
// 1. A 改了檔、副本乾淨：開始前快進，上方提示「副本已更新到最新版本」，副本裡的檔案是新版。
// 2. 剛開的會話還在跑、A 又改了檔：不在它工作時換檔，提示「副本未自动更新」與原因，副本裡的檔案不變。
// 3. 會話都結束、副本有自己的改動、A 又改了檔：改動保留，提示「副本未自动更新」與原因。
import fs from 'node:fs';
import path from 'node:path';
import {
  click,
  enableSemantics,
  find,
  run,
  screenText,
  sleep,
  startBackend,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';
const UPDATED = '副本已更新到最新版本';
const NOT_UPDATED = '副本未自动更新';
const TITLES = [UPDATED, NOT_UPDATED, '暂时连不上来源', '无法确认副本是否最新'];

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 2500, ...match }).then(
    () => true,
    () => false,
  );

await run(async ({ backend: b, report, opts, eachView }) => {
  const a = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
  try {
    await a.api('PUT', '/system/identity', { name: A_NAME });
    await b.api('PUT', '/system/identity', { name: B_NAME });
    const bId = (await b.api('GET', '/info')).backendId;
    const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
    await b.api('PATCH', `/servers/${server.id}`, { name: A_NAME });
    report.check('', 'B 已連上 A', server.state === 'online', server.state);
    await until(
      'A 登記 B',
      async () =>
        ((await a.api('GET', '/pool/peers')).peers ?? []).some(
          (p) => p.backendId === bId && p.deviceValid,
        ),
      30000,
    );

    let project = null;
    let current = null;
    const stopSessions = async () => {
      for (const s of await b.sessions().catch(() => [])) {
        if (s.status === 'running')
          await b.api('POST', `/sessions/${s.id}/terminate`, {}).catch(() => {});
      }
      await until(
        'B 的會話都已結束',
        async () => (await b.sessions()).every((s) => s.status !== 'running'),
        30000,
      );
    };
    const cleanup = async () => {
      await stopSessions().catch(() => {});
      if (current) {
        await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
        await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
        current = null;
      }
      if (project) await b.api('DELETE', `/projects/${project.id}`).catch(() => {});
      project = null;
      for (const p of await b.api('GET', '/projects').catch(() => [])) {
        if (String(p.name).startsWith('api-core-'))
          await b.api('DELETE', `/projects/${p.id}`).catch(() => {});
      }
    };

    /// A 共享一個目錄給 B，B 取得副本（還沒有會話）。
    async function replica(view) {
      const source = path.join(a.root, `share-${view.id}`);
      fs.mkdirSync(source, { recursive: true });
      fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- 第一版\n');
      const name = `api-core-${view.id}`;
      const share = await a.api('POST', '/pool/shares', {
        path: source,
        name,
        excludes: [],
        peers: [bId],
        useGitignore: true,
      });
      await b.api('GET', `/pool/servers/${server.id}/available`);
      const added = await b.api('POST', '/pool/replicas', {
        serverId: server.id,
        folderId: share.id,
      });
      await b.api('POST', `/pool/replicas/${added.id}/clone`);
      current = { share: share.id, source, name, replica: added };
      return current;
    }

    const notes = (dir) => fs.readFileSync(path.join(dir, 'notes.md'), 'utf8');

    await eachView(
      async ({ page, view, shoot, check }) => {
        const { source, name, replica: row } = current;

        /// 回到新會話頁，選共享副本，送出一句話，等上方的提示出現。
        // 記下開會話的回應：沒有提示時分得出是後端沒回檢查結果，還是頁面收到了卻沒顯示。
        const launches = [];
        page.on('response', async (response) => {
          const request = response.request();
          if (request.method() !== 'POST' || !/\/sessions$/.test(new URL(response.url()).pathname))
            return;
          const body = await response.json().catch(() => null);
          launches.push({ status: response.status(), poolPresync: body?.poolPresync ?? null });
        });

        async function send(text, notice) {
          // 每次都整頁重新載入：剛打開的頁面上電腦版的輸入欄收不到按鍵。
          await page.goto(`${b.url}/#/`);
          await page.reload();
          await page.waitForSelector('flutter-view', { timeout: 30000 });
          await sleep(1200);
          await enableSemantics(page);
          await takeInputHere(page, view);
          const picker = (node) => node.role === 'button' && node.label.startsWith('项目目录：');
          if (!(await has(page, picker))) {
            // 手機先從左上角打開側欄；電腦的側欄一直在。
            if (view.mobile) {
              await click(page, view, '查看会话', { role: 'button', exact: true });
              await sleep(700);
            }
            await click(page, view, '新会话', { role: 'button', exact: true, nth: 0 });
            await sleep(700);
          }
          await click(
            page,
            view,
            (node) => node.role === 'button' && node.label.startsWith('项目目录：'),
          );
          await sleep(300);
          await click(
            page,
            view,
            // 左側欄也有同名的資料夾，選單的項目寫「来自 <來源> · 」。
            (node) => node.role === 'button' && node.label.startsWith(`${name}，来自 ${A_NAME} · `),
          );
          await sleep(300);
          await waitText(page, `项目目录：${name}`);
          // 電腦版的輸入欄是 input；手機版點 textarea 才拿得到焦點。
          await click(page, view, (node) =>
            view.mobile
              ? node.role === 'textarea' && node.label.startsWith('第一句话')
              : node.role === 'input' && node.label === '第一句话',
          );
          await sleep(250);
          if (view.mobile) await page.keyboard.insertText(text);
          else await page.keyboard.type(text, { delay: 20 });
          await sleep(300);
          await click(page, view, '发送并开始会话', { role: 'button' });
          // 提示只停 6 秒：先等它，換到會話頁之後再截圖。跳的不是預期那一則時寫出實際的標題與副本狀態。
          const seen = await until(
            `「${notice}」或其他開始前檢查的提示出現`,
            async () => {
              const text = await screenText(page);
              return TITLES.find((title) => text.includes(title)) ?? null;
            },
            20000,
            100,
          ).catch((error) => {
            throw new Error(`${error.message}；開會話的回應：${JSON.stringify(launches.at(-1))}`);
          });
          if (seen !== notice) {
            const now = (await b.api('GET', '/pool/replicas')).replicas.find(
              (r) => r.id === row.id,
            );
            throw new Error(
              `預期「${notice}」，實際是「${seen}」；副本：${JSON.stringify(now?.local)}`,
            );
          }
          await sleep(900);
        }

        // 1. A 改了檔、副本乾淨：開始前快進。
        fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- 第一版\n- A 加了第二条\n');
        await send('整理一下笔记', UPDATED);
        check(
          '提示寫明有幾個檔案改動',
          await has(page, '开始前取得了来源的新版本，1 个文件有改动。'),
        );
        check('副本裡的檔案已是新版', notes(row.path).includes('A 加了第二条'));
        await shoot('01-updated');
        await waitText(page, '已处理：整理一下笔记', { timeout: 30000 });

        // 2. 剛開的會話還在跑、A 又改了檔：不換檔。
        fs.writeFileSync(
          path.join(source, 'notes.md'),
          '# 笔记\n\n- 第一版\n- A 加了第二条\n- A 加了第三条\n',
        );
        await send('再看一遍', NOT_UPDATED);
        check(
          '提示寫明另有會話在用',
          await has(page, '另有会话正在使用这个副本，为免打断它，没有更新到来源的新版本。'),
        );
        check('沒有誤報已更新', !(await has(page, UPDATED)));
        check('副本裡的檔案沒有換', !notes(row.path).includes('第三条'));
        await shoot('02-busy');
        await waitText(page, '已处理：再看一遍', { timeout: 30000 });

        // 3. 會話都結束、副本有自己的改動：改動保留。
        await stopSessions();
        fs.writeFileSync(path.join(row.path, 'draft.md'), '# B 上的草稿\n');
        await send('继续写草稿', NOT_UPDATED);
        check(
          '提示寫明自己的改動已保留',
          await has(page, '副本有尚未推送的改动，已保留；来源的新版本可在会话中合并后再推送。'),
        );
        check('自己的改動還在', fs.existsSync(path.join(row.path, 'draft.md')));
        check('副本裡的檔案沒有換', !notes(row.path).includes('第三条'));
        await shoot('03-local-changes');
        await waitText(page, '已处理：继续写草稿', { timeout: 30000 });
      },
      {
        // 副本在頁面打開之前取得：新會話頁的目錄清單才有它。
        open: async (view) => {
          await cleanup();
          const dirName = `local-demo-${view.id}`;
          const dir = path.join(b.root, dirName);
          fs.mkdirSync(dir, { recursive: true });
          fs.writeFileSync(path.join(dir, 'README.md'), `# ${dirName}\n`);
          project = await b.api('POST', '/projects', { name: dirName, path: dir });
          await replica(view);
          return { hash: '#/' };
        },
      },
    );
    await cleanup();
  } finally {
    await a.stop().catch(() => {});
    const left = a.leftovers();
    report.check('', '收尾：A 測試後端已結束', left.length === 0, left.join('；'));
    a.cleanup();
  }
});
