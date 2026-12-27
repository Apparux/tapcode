#!/usr/bin/env node
// 共享同步狀態與授權面板掃描失效的預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它，背景檢查縮短為 INTERVAL 秒）與 A（這裡另開的第二台，共享資料夾給 B）。每種畫面：
// 1. 授權面板（B 的本地項目授權給 A）：掃描出疑似敏感檔，確認後改自定義排除規則，舊的掃描結果與確認一起失效、授權停用；
//    重新掃描後要再確認一次。
// 2. 會話的同步膠囊：剛取得副本時「已同步」；A 改檔、B 背景檢查一輪後改為「有新版本」，不再寫已同步；
//    A 暫停共享、重新檢查後為「已暂停」。
import fs from 'node:fs';
import path from 'node:path';
import {
  click,
  enableSemantics,
  fill,
  find,
  reveal,
  run,
  startBackend,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';
const INTERVAL = 4;
/// 從新會話選了未授權的遠端：面板底部的主按鈕，停用時左邊寫明原因。
const GRANT = '授权并继续';
const ACK = '已确认上述疑似敏感文件可纳入远程同步';
const STALE = '排除规则已更改，上方的文件数与安全检查结果已失效。重新扫描后才能授权。';
const chip = (status) => `共享同步状态：${status}，点击查看详情`;

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 2500, ...match }).then(
    () => true,
    () => false,
  );

/// 電腦版授權對話框自己捲動、下緣有「授权并继续」那一列：把節點捲到那一列上方（kit 的 reveal 只看視窗，會點到被裁切的位置）。
async function inSheet(page, view, target, match = {}) {
  if (view.mobile) return reveal(page, view, target, match);
  for (let i = 0; i < 16; i++) {
    const node = await find(page, target, match);
    const footer = await find(page, GRANT, { role: 'button', exact: true });
    if (node.bottom <= footer.top - 16 && node.top >= 200) return node;
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, node.bottom > footer.top - 16 ? 200 : -200);
    await page.waitForTimeout(400);
  }
  throw new Error(`「${String(target)}」捲不到對話框的可見範圍`);
}

async function tapInSheet(page, view, target, match = {}) {
  const node = await inSheet(page, view, target, match);
  if (node.disabled) throw new Error(`「${String(target)}」是停用的，沒有點`);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
}

await run(
  async ({ backend: b, report, opts, eachView }) => {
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
      const cleanup = async () => {
        if (current) {
          await b.api('POST', `/sessions/${current.session.id}/terminate`, {}).catch(() => {});
          await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
          await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
          current = null;
        }
        if (project) await b.api('DELETE', `/projects/${project.id}`).catch(() => {});
        project = null;
        // 副本會話留下的項目也收掉：新會話頁預設選最近用過的項目。
        for (const p of await b.api('GET', '/projects').catch(() => [])) {
          if (String(p.name).startsWith('api-core-'))
            await b.api('DELETE', `/projects/${p.id}`).catch(() => {});
        }
      };

      /// A 共享一個目錄給 B，B 取得副本並在副本裡開一個會話。
      async function replicaSession(view) {
        const source = path.join(a.root, `share-${view.id}`);
        fs.mkdirSync(source, { recursive: true });
        fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- 第一版\n');
        const share = await a.api('POST', '/pool/shares', {
          path: source,
          name: `api-core-${view.id}`,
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
        const session = await b.api('POST', '/sessions', { agent: 'claude', replicaId: added.id });
        await until(
          '會話空閒',
          async () => (await b.live(session.id))?.cli?.state === 'idle',
          60000,
        );
        current = { share: share.id, source, replica: added, session };
        return current;
      }

      await eachView(
        async ({ page, view, shoot, check }) => {
          // 1. 授權面板：改了排除規則，舊的掃描與敏感檔確認失效。
          await waitText(page, project.name, { timeout: 20000 });
          await click(page, view, '执行位置：本机');
          await click(
            page,
            view,
            (node) =>
              node.role === 'button' &&
              node.label === A_NAME &&
              node.description.includes('未授权'),
          );
          await waitText(page, '首次同步范围与安全检查', { timeout: 20000 });
          await waitText(page, '检测到 1 个疑似包含凭据或密钥的文件', { timeout: 20000 });
          check(
            '有疑似敏感文件、未確認時授權停用',
            (await find(page, GRANT, { role: 'button' })).disabled === true,
          );
          check('按鈕旁寫明要先確認敏感文件', await has(page, '请先确认疑似敏感文件。', { exact: true }));
          await click(page, view, ACK);
          check('確認後可以授權', (await find(page, GRANT, { role: 'button' })).disabled !== true);
          await shoot('01-sensitive-confirmed');

          await click(
            page,
            view,
            (node) => node.role === 'button' && node.label.startsWith('自定义与预设排除规则'),
          );
          // 電腦版對話框裡的輸入框在下緣被裁切：先在對話框內往下捲。
          if (!view.mobile) {
            await page.mouse.move(view.width / 2, view.height / 2);
            await page.mouse.wheel(0, 400);
            await page.waitForTimeout(500);
          }
          await fill(page, view, '每行一条，例如', 'tmp-cache/');
          await waitText(page, STALE);
          check('改了規則後敏感文件的確認收起', !(await has(page, ACK)));
          check(
            '改了規則後授權停用',
            (await find(page, GRANT, { role: 'button' })).disabled === true,
          );
          check('按鈕旁寫明要重新掃描', await has(page, '排除规则已更改，请重新扫描。', { exact: true }));
          await inSheet(page, view, STALE);
          await shoot('02-rules-changed');

          await tapInSheet(page, view, '重新扫描', { role: 'button', exact: true });
          await waitText(page, STALE, { gone: true });
          await waitText(page, ACK);
          await inSheet(page, view, ACK);
          check(
            '重新掃描後要再確認一次，授權仍停用',
            (await find(page, GRANT, { role: 'button' })).disabled === true,
          );
          await shoot('03-rescanned');
          await page.keyboard.press('Escape');
          await page.waitForTimeout(500);
          if (await has(page, '首次同步范围与安全检查'))
            await click(page, view, '关闭', { role: 'button', exact: true });
          await waitText(page, '首次同步范围与安全检查', { gone: true });

          // 2. 會話的同步膠囊。
          const { session } = await replicaSession(view);
          await page.goto(`${b.url}/#/s/${session.id}`);
          await page.waitForTimeout(1200);
          await enableSemantics(page);
          await takeInputHere(page, view);
          await waitText(page, chip('已同步'), { timeout: 30000 });
          check('剛取得副本時顯示已同步', true);
          await shoot('04-ready');

          fs.writeFileSync(
            path.join(current.source, 'notes.md'),
            '# 笔记\n\n- 第一版\n- A 加了第二条\n',
          );
          await until('B 的背景檢查記下來源有改動', async () => {
            const row = (await b.api('GET', '/pool/replicas')).replicas.find(
              (r) => r.id === current.replica.id,
            );
            return row?.sourceChanged === true;
          });
          await waitText(page, chip('来源有新版本'), { timeout: 30000 });
          check(
            '來源有新版本時膠囊不再寫已同步',
            !(await has(page, chip('已同步'), { exact: true })),
          );
          await click(page, view, chip('来源有新版本'), { exact: true });
          await waitText(page, `共享同步 · 来自 ${A_NAME}`);
          await shoot('05-behind');
          await page.keyboard.press('Escape');
          await page.waitForTimeout(500);

          await a.api('PATCH', `/pool/shares/${current.share}`, { state: 'paused' });
          await click(page, view, chip('来源有新版本'), { exact: true });
          await click(page, view, '重新检查状态', { role: 'button', exact: true });
          const paused = chip(`「${A_NAME}」已暂停共享`);
          await waitText(page, paused, { timeout: 20000 });
          check('來源暫停共享時膠囊寫已暫停', true);
          check('暫停時浮層說明無法拉取或推送', await has(page, '暂停期间无法拉取或推送'));
          await shoot('06-paused');
        },
        {
          open: async (view) => {
            await cleanup();
            const name = `local-demo-${view.id}`;
            const dir = path.join(b.root, name);
            fs.mkdirSync(dir, { recursive: true });
            fs.writeFileSync(path.join(dir, 'README.md'), `# ${name}\n`);
            fs.writeFileSync(path.join(dir, 'deploy-secret.txt'), 'TOKEN=preview\n');
            project = await b.api('POST', '/projects', { name, path: dir });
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
  },
  { env: { TAP_CODE_POOL_FETCH_INTERVAL_SECS: String(INTERVAL) } },
);
