#!/usr/bin/env node
// 共享副本推送前確認的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它）與 A（這裡另開的第二台，共享資料夾給 B）。B 的副本裡改、刪、新增檔案（含名稱疑似敏感的檔），
// 另開一個佔著同一副本的會話，在會話裡按「推送本地改动」：
// 1. 同步浮層：先列出要提交的檔、各類數量、另有會話在用與疑似敏感檔，點檔案展開差異；填好說明後按「取消」不推送。
// 2. 輸入框上方的提示條：確認畫面開著時副本又多了一個檔，按下推送後不提交也不推送，寫「改动有变化，未推送」。
// 3. 按「重新确认」：清單多出那個檔，確認後全部提交並寫回 A，提交說明是第 1 步填的。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, find, run, sleep, startBackend, until, waitText } from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';
const PUSH = '推送本地改动';
const MESSAGE = '整理笔记与待办';
const CONFIRM = '提交全部修改并推送';
const SUMMARY = (n) => `将提交以下 ${n} 个文件的改动，并推送到「${A_NAME}」。`;
const OTHERS = '另有 1 个会话正在使用这个副本，它们尚未提交的改动也会一起提交。';
const chip = (node) => node.role === 'button' && node.label.startsWith('共享同步状态：');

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

    let current = null;
    const cleanup = async () => {
      for (const s of await b.sessions().catch(() => [])) {
        if (s.status === 'running')
          await b.api('POST', `/sessions/${s.id}/terminate`, {}).catch(() => {});
      }
      await until(
        'B 的會話都已結束',
        async () => (await b.sessions()).every((s) => s.status !== 'running'),
        30000,
      );
      if (current) {
        await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
        await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
        current = null;
      }
      for (const p of await b.api('GET', '/projects').catch(() => [])) {
        if (String(p.name).startsWith('api-core-'))
          await b.api('DELETE', `/projects/${p.id}`).catch(() => {});
      }
    };

    await eachView(
      async ({ page, view, shoot, check }) => {
        const { source, replica: row } = current;

        /// 按「推送本地改动」（[bar]：輸入框上方的提示條；否則先打開會話的同步浮層），等推送前確認出現。
        async function openConfirm({ bar = false } = {}) {
          if (!bar) {
            await click(page, view, chip);
            await sleep(500);
          }
          // 浮層開著時提示條上另有一個同名按鈕，浮層的在後面。
          await click(page, view, PUSH, { role: 'button', exact: true, nth: bar ? 0 : 1, timeout: 15000 });
          // 手機的頁首標題不在讀屏標籤裡：等確認按鈕。
          await find(page, CONFIRM, { role: 'button', exact: true, timeout: 20000 });
          check('確認畫面開著時還沒開始推送', !(await has(page, '正在推送并写回…')));
          await sleep(600);
        }

        await waitText(page, '共享同步状态：', { timeout: 30000 });
        // 1. 列出要提交的檔；取消時不推送。
        await openConfirm();
        check('摘要寫明要提交幾個檔、推送到哪裡', await has(page, SUMMARY(4)));
        check('寫出各類數量', await has(page, '新增 2 · 修改 1 · 删除 1'));
        check('另有會話在用時提醒會一起提交', await has(page, OTHERS));
        check(
          '疑似敏感的檔另外提醒',
          await has(page, '其中 1 个文件疑似包含凭据或密钥：config/deploy-secret.txt。'),
        );
        check('逐檔列出改動種類', await has(page, '删除：old.md'));
        check(
          '有未提交的改動時主按鈕寫明會全部提交',
          await has(page, CONFIRM, { role: 'button', exact: true }),
        );
        await shoot('01-confirm');
        // 點檔案就地展開差異；填好說明再取消，下次打開還在。
        await click(page, view, '修改：notes.md，查看差异', { role: 'button' });
        await waitText(page, 'B 改了这一行', { timeout: 15000 });
        check('改過的檔展開差異', true);
        await fill(page, view, '提交说明（可留空）', MESSAGE);
        await shoot('01b-diff');
        await click(page, view, '取消', { role: 'button', exact: true });
        await waitText(page, CONFIRM, { gone: true });
        check('取消後 A 的目錄不變', !fs.existsSync(path.join(source, 'todo.md')));

        // 2. 確認畫面開著時副本又多了一個檔：不提交也不推送。
        await page.keyboard.press('Escape').catch(() => {});
        await sleep(400);
        await openConfirm({ bar: true });
        fs.writeFileSync(path.join(row.path, 'late.md'), '# 后来才加的\n');
        await click(page, view, CONFIRM, { role: 'button', exact: true });
        await waitText(page, '改动有变化，未推送', { timeout: 20000 });
        check('改動有變化時沒有推送', !fs.existsSync(path.join(source, 'todo.md')));
        await shoot('02-changed');

        // 3. 提示列直接「重新确认」：重新列出，確認後全部提交並寫回 A。
        await page.keyboard.press('Escape').catch(() => {});
        await sleep(400);
        await click(page, view, '重新确认', { role: 'button', exact: true });
        await find(page, CONFIRM, { role: 'button', exact: true, timeout: 20000 });
        await sleep(600);
        check('重新列出時多了那個檔', await has(page, SUMMARY(5)));
        await click(page, view, CONFIRM, { role: 'button', exact: true });
        await until(
          '寫回 A',
          async () =>
            fs.existsSync(path.join(source, 'late.md')) &&
            fs.existsSync(path.join(source, 'todo.md')),
          30000,
        );
        check('刪掉的檔在 A 也刪了', !fs.existsSync(path.join(source, 'old.md')));
        check(
          '改過的檔寫回 A',
          fs.readFileSync(path.join(source, 'notes.md'), 'utf8').includes('B 改了这一行'),
        );
        const subject = execFileSync('git', ['-C', row.path, 'log', '-1', '--format=%s'], { encoding: 'utf8' }).trim();
        check('取消與重新確認之後，提交說明照填的寫', subject === MESSAGE, subject);
        await sleep(800);
        await shoot('03-pushed');
      },
      {
        // 副本在頁面打開前取得並改好：會話頁一打開就是「改动未推送」。
        open: async (view) => {
          await cleanup();
          const source = path.join(a.root, `share-${view.id}`);
          fs.mkdirSync(source, { recursive: true });
          fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- 第一版\n');
          fs.writeFileSync(path.join(source, 'old.md'), '# 过时的说明\n');
          const share = await a.api('POST', '/pool/shares', {
            path: source,
            name: `api-core-${view.id}`,
            excludes: [],
            peers: [bId],
            useGitignore: true,
          });
          await b.api('GET', `/pool/servers/${server.id}/available`);
          const replica = await b.api('POST', '/pool/replicas', {
            serverId: server.id,
            folderId: share.id,
          });
          await b.api('POST', `/pool/replicas/${replica.id}/clone`);
          fs.writeFileSync(path.join(replica.path, 'notes.md'), '# 笔记\n\n- B 改了这一行\n');
          fs.rmSync(path.join(replica.path, 'old.md'));
          fs.writeFileSync(path.join(replica.path, 'todo.md'), '# 待办\n');
          fs.mkdirSync(path.join(replica.path, 'config'), { recursive: true });
          fs.writeFileSync(
            path.join(replica.path, 'config', 'deploy-secret.txt'),
            'TOKEN=preview\n',
          );
          const session = await b.api('POST', '/sessions', {
            agent: 'claude',
            replicaId: replica.id,
          });
          await until(
            '會話空閒',
            async () => (await b.live(session.id))?.cli?.state === 'idle',
            60000,
          );
          // 另一個佔著同一副本的會話。
          const other = await b.api('POST', '/sessions', {
            agent: 'claude',
            replicaId: replica.id,
          });
          await until(
            '另一個會話空閒',
            async () => (await b.live(other.id))?.cli?.state === 'idle',
            60000,
          );
          current = { share: share.id, source, replica, session };
          return { hash: `#/s/${session.id}` };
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
