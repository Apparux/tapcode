#!/usr/bin/env node
// 按分支同步預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它，背景檢查縮短為 INTERVAL 秒）與 A（這裡另開的第二台，共享資料夾給 B）。
// 涵蓋第 2–6 項：
// 1. 非 Git 資料夾的「本地」標籤與點擊說明（「来源文件夹未使用 Git」）。
// 2. Git 倉庫（feature-a）不寫死 origin/main；A 切到 feature-b 後，會話膠囊顯示「来源已切换到 feature-b」，
//    面板內先在工作區有未提交改動時按「切换到 feature-b」顯示後端錯誤，清理後再按切換成功並核對真實 git 分支。
// 3. A 進入游離 HEAD（detached）：會話膠囊／面板與副本詳情顯示「「A」当前不在任何分支上，已暂停同步」，停用更新與推送。
// 4. 無共同歷史（local.unrelated）：副本詳情不提示「合并」，引導切換到來源分支（原分支改名保留）。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, find, openApp, openSettings, replicaRow, run, sleep, startBackend, until, waitText } from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';
const INTERVAL = 4;
const PAUSED_TEXT = `「${A_NAME}」当前不在任何分支上，已暂停同步`;
// 預設跑全套；加 --affected 時只重拍受影響的 03、04 與第 1 項 07、08（略過 01、02、05、06）；加 --pass2-only 時僅跑第 5 段（07、08、09）。
const AFFECTED_ONLY = process.argv.includes('--affected');
const PASS2_ONLY = process.argv.includes('--pass2-only');

/// 檢查同步浮層內（排除頂部／右上角 Toast）的讀屏標籤是否包含 [needle]：以浮層標題至底部「查看同步详情」的實際矩形為範圍。
async function popoverHasText(page, headerText, needle) {
  return page.evaluate(({ headerText, needle }) => {
    const all = [...document.querySelectorAll('flt-semantics')];
    const textOf = (el) => (el.getAttribute('aria-label') || el.textContent || '').trim();
    // 外層節點的文字含裡面全部的字：取最裡面那一個，範圍才是浮層，不會把上方的提示算進去。
    const header = all.filter((el) => textOf(el).includes(headerText)).at(-1);
    if (!header) return false;
    const hr = header.getBoundingClientRect();
    const footer = all.find((el) => {
      if (!textOf(el).includes('查看同步详情')) return false;
      const r = el.getBoundingClientRect();
      return r.top >= hr.top && r.left >= hr.left - 40 && r.left <= hr.right + 80;
    });
    const top = hr.top - 16;
    const bottom = footer ? footer.getBoundingClientRect().bottom + 16 : hr.bottom + 360;
    const left = hr.left - 32;
    const right = Math.max(hr.right, footer ? footer.getBoundingClientRect().right : hr.right) + 64;
    return all.some((el) => {
      if (el.querySelector('flt-semantics')) return false;
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return false;
      if (r.top < top || r.bottom > bottom || r.left < left || r.right > right) return false;
      return textOf(el).includes(needle);
    });
  }, { headerText, needle });
}

async function clipOf(page, node) {
  return page.evaluate(({ x, y }) => {
    const box = { top: 0, bottom: innerHeight };
    const hits = [...document.querySelectorAll('flt-semantics')].filter((el) => {
      const r = el.getBoundingClientRect();
      return Math.abs(r.left + r.width / 2 - x) < 0.5 && Math.abs(r.top + r.height / 2 - y) < 0.5;
    });
    for (let el = hits.at(-1)?.parentElement; el; el = el.parentElement) {
      const style = getComputedStyle(el);
      if (style.overflowY === 'visible' && style.overflowX === 'visible') continue;
      const r = el.getBoundingClientRect();
      box.top = Math.max(box.top, r.top);
      box.bottom = Math.min(box.bottom, r.bottom);
    }
    return box;
  }, { x: node.x, y: node.y });
}

async function scrollInto(page, target, { at, timeout = 12000, ...match } = {}) {
  await find(page, target, { timeout, ...match });
  for (let i = 0; i < 16; i++) {
    const node = await find(page, target, { timeout: 2000, ...match });
    const clip = await clipOf(page, node);
    const visible = node.y >= clip.top + 8 && node.y <= clip.bottom - 8;
    const want = clip.top + (clip.bottom - clip.top) * (at ?? 0.5);
    const edge = at !== undefined && at < 0.5 ? node.top : node.y;
    if (visible && (at === undefined || Math.abs(edge - want) <= 48)) return node;
    await page.mouse.move(node.x, (clip.top + clip.bottom) / 2);
    await page.mouse.wheel(0, Math.max(-600, Math.min(600, edge - want)));
    await page.waitForTimeout(450);
    const after = await find(page, target, { timeout: 2000, ...match });
    if (Math.abs(after.y - node.y) < 1 && after.y >= clip.top + 8 && after.y <= clip.bottom - 8) return after;
  }
  throw new Error(`捲動 16 次後「${String(target)}」仍在可見範圍外`);
}

async function tap(page, view, target, match = {}) {
  let node = await scrollInto(page, target, match);
  for (let i = 0; i < 8; i++) {
    await page.waitForTimeout(250);
    const again = await find(page, target, { timeout: 2000, ...match });
    const still = Math.abs(again.x - node.x) < 1 && Math.abs(again.y - node.y) < 1;
    node = again;
    if (still) break;
  }
  if (node.y > view.height) throw new Error(`「${String(target)}」在視窗外，已中止點擊`);
  if (node.disabled) throw new Error(`「${String(target)}」是停用的，沒有點`);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
  return node;
}

const has = (page, target, match = {}) => find(page, target, { timeout: 2500, ...match }).then(
  () => true,
  () => false,
);

const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(GIT_|TAP_CODE)/.test(key)));
Object.assign(gitEnv, { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' });
const git = (dir, ...args) =>
  execFileSync('git', ['-C', dir, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args], {
    encoding: 'utf8',
    env: gitEnv,
  }).trim();

await run(
  async ({ backend: b, browser, report, opts, eachView }) => {
    const a = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
    try {
      await a.api('PUT', '/system/identity', { name: A_NAME });
      await b.api('PUT', '/system/identity', { name: B_NAME });
      const bId = (await b.api('GET', '/info')).backendId;
      let current = null;

      if (!PASS2_ONLY) {
        const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
        report.check('', 'B 已連上 A', server.state === 'online', server.state);
        await until(
          'A 登記 B',
          async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
          30000,
        );

        // 非 Git 共享資料夾（跨四個視圖共用，只讀檢查「本地」標籤與說明；--affected 時略過）。
        if (!AFFECTED_ONLY) {
          const plainDir = path.join(a.root, 'plain-notes');
          fs.mkdirSync(plainDir, { recursive: true });
          fs.writeFileSync(path.join(plainDir, 'README.md'), '# 本地笔记\n');
          const plainShare = await a.api('POST', '/pool/shares', {
            path: plainDir,
            name: 'plain-notes',
            excludes: [],
            peers: [bId],
            useGitignore: false,
          });
          await b.api('GET', `/pool/servers/${server.id}/available`);
          const plainReplicaAdded = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: plainShare.id });
          await b.api('POST', `/pool/replicas/${plainReplicaAdded.id}/clone`);
        }

        const replicaOf = async (id) => (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === id);
        const waitReplica = (id, what, pred, timeout = 35000) =>
          until(what, async () => {
            const r = await replicaOf(id);
            return pred(r) ? r : null;
          }, timeout);

        async function setup(view) {
          if (current) {
            await b.api('POST', `/sessions/${current.session.id}/terminate`, {}).catch(() => {});
            await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
            await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
          }
          const gitDir = path.join(a.root, `git-proj-${view.id}`);
          fs.mkdirSync(gitDir, { recursive: true });
          git(gitDir, 'init', '-q', '-b', 'feature-a');
          fs.writeFileSync(path.join(gitDir, 'app.txt'), 'from feature-a\n');
          git(gitDir, 'add', '.');
          git(gitDir, 'commit', '-q', '-m', 'init feature-a');
          git(gitDir, 'checkout', '-q', '-b', 'feature-b');
          fs.writeFileSync(path.join(gitDir, 'feature-b.txt'), 'from feature-b\n');
          git(gitDir, 'add', '.');
          git(gitDir, 'commit', '-q', '-m', 'add feature-b');
          git(gitDir, 'checkout', '-q', 'feature-a');

          const share = await a.api('POST', '/pool/shares', {
            path: gitDir,
            name: `git-proj-${view.id}`,
            excludes: [],
            peers: [bId],
            useGitignore: true,
          });
          await b.api('GET', `/pool/servers/${server.id}/available`);
          const added = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share.id });
          const cloned = await b.api('POST', `/pool/replicas/${added.id}/clone`);
          const session = await b.api('POST', '/sessions', { agent: 'claude', replicaId: added.id });
          await until('會話空閒', async () => (await b.live(session.id))?.cli?.state === 'idle', 60000);
          current = {
            share: share.id,
            name: share.name,
            source: gitDir,
            replica: { ...added, path: cloned.path ?? added.path },
            session,
          };
          return { hash: `#/s/${session.id}` };
        }

        async function openReplicaDetail(view, name) {
          const page = await openApp(browser, b, view);
          await openSettings(page, view).catch(async () => {
            await page.waitForTimeout(1500);
            await openSettings(page, view);
          });
          await tap(page, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await tap(page, view, replicaRow(name), { timeout: 20000 });
          await waitText(page, '同步概览', { timeout: 20000 });
          return page;
        }

        await eachView(
          async ({ page, view, shoot, check }) => {
            const snapPage = (p, name) =>
              p.waitForTimeout(450).then(async () => {
                const file = path.join(report.dir, `${name}-${view.id}.png`);
                await p.screenshot({ path: file });
                report.shots.push(file);
              });

            // 1. 非 Git 資料夾：「本地」標籤與點擊說明。
            if (!AFFECTED_ONLY) {
              const plainPage = await openReplicaDetail(view, 'plain-notes');
              try {
                const localTag = await find(plainPage, '本地，来源文件夹未使用 Git', {
                  role: 'button',
                  exact: true,
                  nth: 0,
                  timeout: 15000,
                });
                check('非 Git 副本顯示「本地」標籤', Boolean(localTag));
                await plainPage.mouse.click(localTag.x, localTag.y);
                await waitText(plainPage, '来源文件夹未使用 Git', { nth: 0, timeout: 10000 });
                check('點擊「本地」顯示「来源文件夹未使用 Git」', true);
                await snapPage(plainPage, '01-local-tag');
              } finally {
                await plainPage.context().close().catch(() => {});
              }
            }

            // 2. A 從 feature-a 切到 feature-b；完整模式先測 dirty 失敗再成功；--affected 直接測切換成功（03）與暫停（04）。
            git(current.source, 'checkout', '-q', 'feature-b');
            if (!AFFECTED_ONLY) {
              fs.writeFileSync(path.join(current.replica.path, 'dirty.txt'), 'uncommitted\n');
            }
            await waitReplica(current.replica.id, 'B 偵測到來源切到 feature-b', (r) => r?.sourceBranch === 'feature-b');

            const chipLabel = '共享同步状态：来源已切换到 feature-b，点击查看详情';
            await find(page, chipLabel, { role: 'button', exact: true, timeout: 20000 });
            check('會話狀態列膠囊顯示來源已切換到 feature-b', true);
            await click(page, view, chipLabel, { role: 'button', exact: true });
            await waitText(page, '切换到 feature-b', { nth: 0, timeout: 10000 });
            if (!AFFECTED_ONLY) {
              await click(page, view, '切换到 feature-b', { role: 'button', exact: true, nth: 0 });
              await waitText(page, '未提交或未追踪的文件', { nth: 0, timeout: 15000 });
              check('有未提交改動時切換失敗並在面板內顯示後端錯誤', true);
              await shoot('02-session-switch-dirty');
              fs.rmSync(path.join(current.replica.path, 'dirty.txt'), { force: true });
            }

            await click(page, view, '切换到 feature-b', { role: 'button', exact: true, nth: 0 });
            await waitText(page, '已切换到分支 feature-b', { nth: 0, timeout: 20000 });
            // V1：切換成功後狀態列的分支按鈕立刻變成 feature-b，與同步面板一致。
            await find(
              page,
              (n) => n.role === 'button' && n.y > view.height - 60 && n.label.includes('feature-b'),
              { timeout: 10000, nth: 0 },
            );
            const panelHasBranchB = await popoverHasText(page, `共享同步 · 来自 ${A_NAME}`, 'feature-b');
            check('切換成功後同步面板與下方狀態列分支名同為 feature-b', panelHasBranchB);
            const actualBranch = git(current.replica.path, 'rev-parse', '--abbrev-ref', 'HEAD');
            check('切換成功後副本實際分支為 feature-b', actualBranch === 'feature-b', actualBranch);
            check('切換後 feature-b 檔案存在', fs.existsSync(path.join(current.replica.path, 'feature-b.txt')));
            await shoot('03-session-switched');

            // 3. A 進入游離 HEAD（detached）：會話膠囊／面板顯示暫停同步，更新與推送停用，且浮層內清掉上次切換的舊結果（不含右上角 Toast）。
            git(current.source, 'checkout', '-q', '--detach', 'HEAD');
            await waitReplica(current.replica.id, 'B 偵測到來源暫停', (r) => r?.sourcePaused === true);

            const pausedChip = `共享同步状态：${PAUSED_TEXT}，点击查看详情`;
            await find(page, pausedChip, { role: 'button', exact: true, timeout: 20000 });
            check('來源暫停時會話膠囊顯示暫停狀態', true);
            if (!(await has(page, PAUSED_TEXT, { nth: 0 }))) {
              await click(page, view, pausedChip, { role: 'button', exact: true });
            }
            await waitText(page, PAUSED_TEXT, { nth: 0, timeout: 10000 });
            const staleInPopover = await popoverHasText(page, `共享同步 · 来自 ${A_NAME}`, '已切换到分支 feature-b');
            check('狀態改變後會話同步面板內清掉上次切換的舊結果', !staleInPopover);
            const updPop = await find(page, '更新到最新', { role: 'button', exact: true, nth: 0, timeout: 10000 });
            const pushPop = await find(page, '推送本地改动', { role: 'button', exact: true, nth: 0, timeout: 10000 });
            check('來源暫停時會話面板更新與推送按鈕停用', updPop.disabled && pushPop.disabled, `upd=${updPop.disabled} push=${pushPop.disabled}`);
            await shoot('04-session-paused');

            if (!AFFECTED_ONLY) {
              const pausedDetail = await openReplicaDetail(view, current.name);
              try {
                // 副本詳情只在頁首橫幅出現一次暫停文案（不用 nth: 0，重複出現會失敗）。
                await waitText(pausedDetail, PAUSED_TEXT, { timeout: 15000 });
                const updBtn = await scrollInto(pausedDetail, '更新到最新', { role: 'button', exact: true, at: 0.5 });
                const pushBtn = await find(pausedDetail, '推送本地改动', { role: 'button', exact: true, timeout: 10000 });
                check('來源暫停時副本詳情更新與推送按鈕停用', updBtn.disabled && pushBtn.disabled, `upd=${updBtn.disabled} push=${pushBtn.disabled}`);
                check('副本詳情不使用寫死的 origin/main', !(await has(pausedDetail, (n) => n.label.includes('origin/main'), { nth: 0 })));
                await scrollInto(pausedDetail, PAUSED_TEXT, { at: 0.15 });
                await snapPage(pausedDetail, '05-replica-paused');

                // 4. 無共同歷史：先在 B 把本地 feature-b 換成無共同歷史的孤兒提交，再讓 A 切回 feature-b（觸發 sourcePaused
                // 變回 false 的核心池事件，副本詳情自動重讀並取得 local.unrelated=true）。
                // 副本詳情不提示「合并」，且只留橫幅上一顆「切换到 feature-b」按鈕（不用 nth: 0，重複會失敗）。
                git(current.replica.path, 'checkout', '-q', '--orphan', 'local-orphan');
                git(current.replica.path, 'rm', '-rfq', '.');
                fs.writeFileSync(path.join(current.replica.path, 'orphan.txt'), 'local orphan history\n');
                git(current.replica.path, 'add', '.');
                git(current.replica.path, 'commit', '-q', '-m', 'local orphan feature-b');
                git(current.replica.path, 'branch', '-M', 'local-orphan', 'feature-b');
                git(current.source, 'checkout', '-q', 'feature-b');
                await waitReplica(current.replica.id, 'A 恢復分支 feature-b 且 B 偵測到無共同歷史', (r) => r?.sourcePaused === false && r?.local?.unrelated === true);
                await waitText(pausedDetail, '本地分支与来源没有共同历史', { nth: 0, timeout: 15000 });
                check('無共同歷史時不提示「合并」', !(await has(pausedDetail, (n) => n.label.includes('合并'), { nth: 0 })));
                check('無共同歷史時只留橫幅上一顆切換按鈕', await has(pausedDetail, '切换到 feature-b', { role: 'button', exact: true }));
                await scrollInto(pausedDetail, '本地分支与来源没有共同历史', { nth: 0, at: 0.15 });
                await snapPage(pausedDetail, '06-replica-unrelated');
              } finally {
                await pausedDetail.context().close().catch(() => {});
              }
            }
          },
          { open: setup },
        );

        if (current) {
          await b.api('POST', `/sessions/${current.session.id}/terminate`, {}).catch(() => {});
          await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
          await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
          current = null;
        }
        await b.api('DELETE', `/servers/${server.id}`).catch(() => {});
      }

      // Pass 2（第 1 項與 V5）：待 Pass 1 的 B→A 檢查與收尾完成後再由 A 連向 B，避免雙向連線互相干擾背景輪詢。
      const bOnA = await a.api('POST', '/servers', { url: b.url, token: b.token });
      await a.api('PATCH', `/servers/${bOnA.id}`, { name: B_NAME });
      report.check('', 'A 已連上 B', bOnA.state === 'online', bOnA.state);

      async function openAndPickRemote(page, view, projName, text) {
        await waitText(page, projName, { timeout: 20000 });
        await click(page, view, '执行位置：本机', { nth: 0 });
        await sleep(300);
        await click(
          page,
          view,
          (node) =>
            node.role === 'button' &&
            `${node.label} ${node.description}`.includes(B_NAME) &&
            `${node.label} ${node.description}`.includes('已授权'),
          { nth: 0 },
        );
        await waitText(page, `执行位置：${B_NAME}`, { timeout: 10000 });
        await sleep(300);
        await click(
          page,
          view,
          (node) => node.role === 'textarea' && `${node.label} ${node.placeholder}`.includes('第一句话'),
          { nth: 0 },
        );
        await page.keyboard.type(text, { delay: 20 });
        await click(page, view, '发送并开始会话', { role: 'button', nth: 0 });
      }

      for (const view of opts.views) {
        const check = (name, ok, detail) => report.check(view, name, ok, detail);
        const snapPage = (p, name) =>
          p.waitForTimeout(450).then(async () => {
            const file = path.join(report.dir, `${name}-${view.id}.png`);
            await p.screenshot({ path: file });
            report.shots.push(file);
          });
        try {
          // 5. 開新會話的分支選擇（第 1 項）：在 A 建立本地 Git 專案（feature-a／feature-b），授權並先在 B 建好 feature-a 副本，
          //    再讓 A 切到 feature-b；打開 A 的新會話頁選執行位置 B 送出 -> 原位出現兩個按鈕，分別測試「继续使用 feature-a」
          //    與「切换到 feature-b」，並以後端 GET /sessions/{id}/git 與副本實際 git HEAD 核對。
          const execProjName = `exec-proj-${view.id}`;
          const execProjDir = path.join(a.root, execProjName);
          fs.mkdirSync(execProjDir, { recursive: true });
          git(execProjDir, 'init', '-q', '-b', 'feature-a');
          fs.writeFileSync(path.join(execProjDir, 'a.txt'), 'branch feature-a\n');
          git(execProjDir, 'add', '.');
          git(execProjDir, 'commit', '-q', '-m', 'init feature-a');
          git(execProjDir, 'checkout', '-q', '-b', 'feature-b');
          fs.writeFileSync(path.join(execProjDir, 'b.txt'), 'branch feature-b\n');
          git(execProjDir, 'add', '.');
          git(execProjDir, 'commit', '-q', '-m', 'add feature-b');
          git(execProjDir, 'checkout', '-q', 'feature-a');

          for (const p of await a.api('GET', '/projects').catch(() => [])) {
            await a.api('DELETE', `/projects/${p.id}`).catch(() => {});
          }
          const execProj = await a.api('POST', '/projects', { name: execProjName, path: execProjDir });
          await a.api('POST', '/pool/shares/authorize', {
            path: execProjDir,
            name: execProjName,
            excludes: [],
            useGitignore: true,
            grant: [bOnA.id],
          });
          const seedExec = await a.api('POST', '/pool/execute', {
            idempotencyKey: `seed-${view.id}-${Date.now()}`,
            projectId: execProj.id,
            serverId: bOnA.id,
            agent: 'claude',
            args: [],
          });
          await b.api('POST', `/sessions/${seedExec.session.id}/terminate`, {}).catch(() => {});
          await b.api('DELETE', `/sessions/${seedExec.session.id}`).catch(() => {});
          const execReplica = (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === seedExec.replicaId);

          git(execProjDir, 'checkout', '-q', 'feature-b');
          const choiceText = `「${B_NAME}」上的副本在 feature-a，本机当前在 feature-b。要在哪个分支开始？`;

          // 5A. 開新會話 -> 出現原位分支選擇 -> 選「继续使用 feature-a」。
          const draftKeep = await openApp(browser, a, view, { hash: '#/' });
          let keepSessionId = null;
          try {
            await openAndPickRemote(draftKeep, view, execProjName, 'verify keep branch');
            await waitText(draftKeep, choiceText, { timeout: 20000 });
            check('開新會話遇到來源切換時原位顯示分支選擇', true);
            check(
              '分支選擇提供「切换到 feature-b」與「继续使用 feature-a」',
              (await has(draftKeep, '切换到 feature-b', { role: 'button', exact: true })) &&
                (await has(draftKeep, '继续使用 feature-a', { role: 'button', exact: true })),
            );
            await snapPage(draftKeep, '07-branch-choice');

            await click(draftKeep, view, '继续使用 feature-a', { role: 'button', exact: true });
            await waitText(draftKeep, '已处理：verify keep branch', { timeout: 30000 });
            const keepSessions = await b.sessions();
            const keepSess = keepSessions.find((s) => s.poolReplicaId === seedExec.replicaId && s.status === 'running');
            keepSessionId = keepSess?.id ?? null;
            const keepGit = keepSessionId ? await b.api('GET', `/sessions/${keepSessionId}/git`).catch(() => null) : null;
            const branchAfterKeep = git(execReplica.path, 'rev-parse', '--abbrev-ref', 'HEAD');
            check(
              '選「继续使用 feature-a」後會話與副本分支均為 feature-a',
              Boolean(keepSessionId) && keepGit?.branch === 'feature-a' && branchAfterKeep === 'feature-a',
              `sess=${keepSessionId} git=${keepGit?.branch} head=${branchAfterKeep}`,
            );
          } finally {
            await draftKeep.context().close().catch(() => {});
            if (keepSessionId) {
              await b.api('POST', `/sessions/${keepSessionId}/terminate`, {}).catch(() => {});
              await b.api('DELETE', `/sessions/${keepSessionId}`).catch(() => {});
            }
          }

          // 5B. 再開新會話 -> 出現原位分支選擇 -> 選「切换到 feature-b」。
          const draftFollow = await openApp(browser, a, view, { hash: '#/' });
          let followSessionId = null;
          try {
            await openAndPickRemote(draftFollow, view, execProjName, 'verify follow branch');
            await waitText(draftFollow, choiceText, { timeout: 20000 });
            await click(draftFollow, view, '切换到 feature-b', { role: 'button', exact: true });
            await waitText(draftFollow, '已处理：verify follow branch', { timeout: 30000 });
            const followSessions = await b.sessions();
            const followSess = followSessions.find((s) => s.poolReplicaId === seedExec.replicaId && s.status === 'running');
            followSessionId = followSess?.id ?? null;
            const followGit = followSessionId ? await b.api('GET', `/sessions/${followSessionId}/git`).catch(() => null) : null;
            const branchAfterFollow = git(execReplica.path, 'rev-parse', '--abbrev-ref', 'HEAD');
            check(
              '選「切换到 feature-b」後會話與副本分支均為 feature-b',
              Boolean(followSessionId) && followGit?.branch === 'feature-b' && branchAfterFollow === 'feature-b',
              `sess=${followSessionId} git=${followGit?.branch} head=${branchAfterFollow}`,
            );
            await snapPage(draftFollow, '08-branch-choice-followed');
          } finally {
            await draftFollow.context().close().catch(() => {});
            if (followSessionId) {
              await b.api('POST', `/sessions/${followSessionId}/terminate`, {}).catch(() => {});
              await b.api('DELETE', `/sessions/${followSessionId}`).catch(() => {});
            }
          }

          // 5C（V5，僅手機淺色）：60 字元長分支名按鈕在 390 寬不溢出、保留完整讀屏名稱。
          if (view.id === 'phone-light') {
            const longReplica = 'release/2026-12-previous-branch-snapshot-before-switch-archive';
            const longSource = 'feature/2026-12-shared-folder-branch-sync-with-long-description';
            const longName = 'long-branch-proj';
            const longDir = path.join(a.root, longName);
            fs.mkdirSync(longDir, { recursive: true });
            git(longDir, 'init', '-q', '-b', longReplica);
            fs.writeFileSync(path.join(longDir, 'a.txt'), 'long replica\n');
            git(longDir, 'add', '.');
            git(longDir, 'commit', '-q', '-m', 'init long replica');
            git(longDir, 'checkout', '-q', '-b', longSource);
            fs.writeFileSync(path.join(longDir, 'b.txt'), 'long source\n');
            git(longDir, 'add', '.');
            git(longDir, 'commit', '-q', '-m', 'add long source');
            git(longDir, 'checkout', '-q', longReplica);

            for (const p of await a.api('GET', '/projects').catch(() => [])) {
              await a.api('DELETE', `/projects/${p.id}`).catch(() => {});
            }
            const longProj = await a.api('POST', '/projects', { name: longName, path: longDir });
            await a.api('POST', '/pool/shares/authorize', {
              path: longDir,
              name: longName,
              excludes: [],
              useGitignore: true,
              grant: [bOnA.id],
            });
            const seedLong = await a.api('POST', '/pool/execute', {
              idempotencyKey: `seed-long-${Date.now()}`,
              projectId: longProj.id,
              serverId: bOnA.id,
              agent: 'claude',
              args: [],
            });
            await b.api('POST', `/sessions/${seedLong.session.id}/terminate`, {}).catch(() => {});
            await b.api('DELETE', `/sessions/${seedLong.session.id}`).catch(() => {});
            git(longDir, 'checkout', '-q', longSource);

            const draftLong = await openApp(browser, a, view, { hash: '#/' });
            try {
              await openAndPickRemote(draftLong, view, longName, 'verify long branch');
              const followBtn = await find(draftLong, `切换到 ${longSource}`, { role: 'button', exact: true, timeout: 20000 });
              const keepBtn = await find(draftLong, `继续使用 ${longReplica}`, { role: 'button', exact: true, timeout: 10000 });
              const fits =
                followBtn.left >= 0 &&
                followBtn.right <= view.width + 1 &&
                keepBtn.left >= 0 &&
                keepBtn.right <= view.width + 1;
              check(
                '手機 390 寬長分支名（60 字元）兩個按鈕不溢出且保留完整讀屏名稱',
                fits,
                `follow=[${Math.round(followBtn.left)},${Math.round(followBtn.right)}] keep=[${Math.round(keepBtn.left)},${Math.round(keepBtn.right)}] w=${view.width}`,
              );
              await snapPage(draftLong, '09-long-branch');
            } finally {
              await draftLong.context().close().catch(() => {});
            }
          }
        } catch (error) {
          check('開新會話分支選擇流程', false, String(error?.message ?? error).slice(0, 2000));
        }
      }
    } finally {
      await a.stop().catch(() => {});
      const left = a.leftovers();
      report.check('', '收尾：A 測試後端已結束', left.length === 0, left.join('；'));
      a.cleanup();
    }
  },
  { env: { TAP_CODE_POOL_FETCH_INTERVAL_SECS: String(INTERVAL) } },
);
