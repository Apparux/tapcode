#!/usr/bin/env node
// 共享資料夾與遠端會話的預覽（電腦與手機 × 淺色與深色），接兩台真的測試後端（A 是本機、B 是遠端）：
// - 同步狀態浮層：A 看遠端會話時的「本机文件夹」與「远程副本」；B 看自己的會話時唯讀顯示「来源文件夹」。
// - 側欄：共享資料夾、副本與相關會話的圖示，以及「未写回」「冲突」「分支不同」等記號。
// - 副本詳情：「关联会话」清單與副行的會話數。
// - 切換本機分支：分支選單、合併確認卡、本機有未提交改動時的攔截、切換成功後的提示。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, fill, find, nodes, openApp, openSettings, replicaRow, run, startBackend, until, waitText } from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';

const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(GIT_|TAP_CODE)/.test(key)));
Object.assign(gitEnv, { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' });
const git = (dir, ...args) =>
  execFileSync('git', ['-C', dir, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args], {
    encoding: 'utf8',
    env: gitEnv,
  }).trim();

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
  await page.waitForTimeout(400);
  return node;
}

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 4000, ...match }).then(
    () => true,
    (error) => {
      console.log(`比對失敗：${error.message}`);
      return false;
    },
  );

async function openSidebarIfMobile(page, view) {
  if (!view.mobile) return;
  for (let i = 0; i < 4; i++) {
    const all = await nodes(page);
    if (all.some((n) => n.role === 'button' && n.label === '设置')) return;
    const corner = all
      .filter((node) => node.role === 'button' && node.x < 70 && node.y < 80)
      .sort((a, b) => a.x + a.y - (b.x + b.y))[0];
    if (corner) {
      await page.mouse.click(corner.x, corner.y);
      await page.waitForTimeout(700);
    } else {
      await page.waitForTimeout(400);
    }
  }
}

await run(
  async ({ backend: a, browser, report, opts }) => {
    const b = await startBackend({
      server: opts.server,
      app: opts.app,
      keep: opts.keep,
      env: { TAP_CODE_POOL: '1', TAP_CODE_POOL_FETCH_INTERVAL_SECS: '2' },
    });
    const wantedViews = opts.views.length
      ? opts.views
      : [
          { id: 'desktop-light', width: 1280, height: 860, dark: false, mobile: false },
          { id: 'desktop-dark', width: 1280, height: 860, dark: true, mobile: false },
          { id: 'phone-light', width: 390, height: 844, dark: false, mobile: true },
          { id: 'phone-dark', width: 390, height: 844, dark: true, mobile: true },
        ];
    const startedSessions = [];
    try {
      await a.api('PUT', '/system/identity', { name: A_NAME });
      await b.api('PUT', '/system/identity', { name: B_NAME });
      const bId = (await b.api('GET', '/info')).backendId;

      // A 連接 B（出向反向通道）以便 A 派發遠端會話並在統一側欄看到 B。
      const bOnA = await a.api('POST', '/servers', { url: b.url, token: b.token });
      report.check('', 'A 已連上 B', bOnA.state === 'online', bOnA.state);
      // B 也連上 A 以便 B 端獨立建立並查詢來源共享。
      const aOnB = await b.api('POST', '/servers', { url: a.url, token: a.token });
      report.check('', 'B 已連上 A', aOnB.state === 'online', aOnB.state);
      await until(
        'A 登記 B 設備憑據',
        async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
        30000,
      );

      // 建立 A 的主測試專案 vis-app（Git main 分支）並授權給 B。
      const dirA = path.join(a.root, 'vis-app');
      fs.mkdirSync(dirA, { recursive: true });
      fs.writeFileSync(path.join(dirA, 'hello.txt'), 'v1\n');
      git(dirA, 'init', '-q', '-b', 'main');
      git(dirA, 'add', '.');
      git(dirA, 'commit', '-qm', 'init');

      const projA = await a.api('POST', '/projects', { path: dirA, name: 'vis-app' });
      const auth = await a.api('POST', '/pool/shares/authorize', {
        path: dirA,
        name: 'vis-app',
        excludes: [],
        useGitignore: false,
        grant: [bOnA.id],
      });
      const shareId = auth.id;

      // A 本機開 1 個本機會話（用來驗證本機會話不加共享圖示，以及浮層出現「在本机打开会话」）。
      const localSessA = await a.api('POST', '/sessions', {
        projectId: projA.id,
        agent: 'shell',
        title: '本机终端',
      });
      await a.api('PATCH', `/sessions/${localSessA.id}`, { name: '本机终端' }).catch(() => {});
      startedSessions.push({ api: a.api, id: localSessA.id });

      // A 透過 pool/execute 派 1 個遠端 Claude 會話到 B（標題 13 字，驗證桌機有記號時省去右側時間不擠壓標題）。
      const REMOTE_TITLE = '重构共享文件夹状态同步逻辑';
      const B_SESS1_TITLE = '排查副本分支差异与推送流程';
      const execRes = await a.api('POST', '/pool/execute', {
        idempotencyKey: 'vis-exec-1',
        projectId: projA.id,
        serverId: bOnA.id,
        agent: 'claude',
        args: [],
        title: REMOTE_TITLE,
      });
      const remoteSessId = execRes.session?.id ?? execRes.id;
      const remoteReplicaId = execRes.replicaId ?? execRes.session?.poolReplicaId;
      await b.api('PATCH', `/sessions/${remoteSessId}`, { name: REMOTE_TITLE }).catch(() => {});
      startedSessions.push({ api: b.api, id: remoteSessId });

      // 取得 B 上該副本的路徑。
      const bRepA = await until(
        'B 上找到 vis-app 副本',
        async () => {
          const list = await b.api('GET', '/pool/replicas');
          return (list.replicas ?? []).find((r) => (remoteReplicaId ? r.id === remoteReplicaId : r.folderId === shareId));
        },
        20000,
      );

      // 在 A 工作區製造 1 個未提交檔案，驗證 A 浮層讀取 GET /projects/{ownerProjectId}/git 顯示「1 个未提交的改动」。
      fs.writeFileSync(path.join(dirA, 'local-note.txt'), 'uncommitted on A\n');

      // 建立第 2 個共享 vis-b 供 B 端側欄（正常、未推送、分支不同）、B2 關聯會話與 B 浮層預覽。
      const dirB = path.join(a.root, 'vis-b');
      fs.mkdirSync(dirB, { recursive: true });
      fs.writeFileSync(path.join(dirB, 'readme.txt'), 'b-v1\n');
      git(dirB, 'init', '-q', '-b', 'main');
      git(dirB, 'add', '.');
      git(dirB, 'commit', '-qm', 'init');

      const shareB = await a.api('POST', '/pool/shares', {
        path: dirB,
        name: 'vis-b',
        excludes: [],
        peers: [bId],
        useGitignore: false,
      });
      await b.api('GET', `/pool/servers/${aOnB.id}/available`);
      const repBAdded = await b.api('POST', '/pool/replicas', { serverId: aOnB.id, folderId: shareB.id });
      const repBCloned = await b.api('POST', `/pool/replicas/${repBAdded.id}/clone`, {});
      // 在 B 的 vis-b 副本開 2 個會話（1 個運行中 Claude、1 個已結束）以驗證 B1「2 个会话」、B2「关联会话（2）」與任務完成自動重讀。
      const bSess1 = await b.api('POST', '/sessions', { replicaId: repBAdded.id, agent: 'claude', title: B_SESS1_TITLE });
      const bSess2 = await b.api('POST', '/sessions', { replicaId: repBAdded.id, agent: 'shell', title: '副本会话二' });
      await b.api('PATCH', `/sessions/${bSess1.id}`, { name: B_SESS1_TITLE }).catch(() => {});
      await b.api('PATCH', `/sessions/${bSess2.id}`, { name: '副本会话二' }).catch(() => {});
      startedSessions.push({ api: b.api, id: bSess1.id }, { api: b.api, id: bSess2.id });
      await b.api('POST', `/sessions/${bSess2.id}/terminate`, {}).catch(() => {});

      // 等待兩個假 Claude 會話就緒（idle）。
      for (const sid of [remoteSessId, bSess1.id]) {
        await until(
          `假 Claude 會話 ${sid} 就緒`,
          async () => {
            const live = await b.live(sid);
            return live?.cli?.state === 'idle' ? live : null;
          },
          20000,
        );
      }

      // 在 B 最後開一個普通本地專案的執行中終端，使其成為最新活躍會話，開 B 頁時預設停在該會話、
      // 不會自動打開並佔用副本會話 bSess1 的輸入權，同時於 B 側欄對照普通專案不顯示共享圖示。
      const dirBPlain = path.join(b.root, 'local-notes');
      fs.mkdirSync(dirBPlain, { recursive: true });
      const projBPlain = await b.api('POST', '/projects', { path: dirBPlain, name: 'local-notes' });
      const bPlainSess = await b.api('POST', '/sessions', { projectId: projBPlain.id, agent: 'shell', title: '本地笔记终端' });
      await b.api('PATCH', `/sessions/${bPlainSess.id}`, { name: '本地笔记终端' }).catch(() => {});
      startedSessions.push({ api: b.api, id: bPlainSess.id });

      const unpushedOnly = process.env.TAP_PREVIEW_UNPUSHED_ONLY === '1';
      const checkoutOnly = process.env.TAP_PREVIEW_CHECKOUT === '1';

      if (checkoutOnly) {
        // 本機建立可切換分支 feature-ui 與另一工作樹簽出分支 hotfix-wt，測真實雙後端四個場景（4 視圖 × 4 場景）。
        git(dirA, 'branch', 'feature-ui');
        const wtDir = path.join(a.root, 'vis-app-wt-hotfix');
        git(dirA, 'worktree', 'add', '-q', '-b', 'hotfix-wt', wtDir);
        fs.rmSync(path.join(dirA, 'local-note.txt'), { force: true });

        for (const view of wantedViews) {
          const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
          const snap = async (page, name) => {
            await page.waitForTimeout(450);
            const file = path.join(report.dir, `${name}-${view.id}.png`);
            fs.mkdirSync(report.dir, { recursive: true });
            await page.screenshot({ path: file });
            report.shots.push(file);
          };

          // 每視圖開頭復位：A 回 main 且乾淨，B 副本放入未推送改動檔以便觸發合併確認卡。
          fs.rmSync(path.join(dirA, 'dirty-on-a.txt'), { force: true });
          if (git(dirA, 'branch', '--show-current') !== 'main') {
            git(dirA, 'checkout', '-q', 'main');
          }
          fs.writeFileSync(path.join(bRepA.path, 'b-unpushed.txt'), `unpushed ${view.id}\n`);

          const pageA = await openApp(browser, a, view, { takeInput: false });
          try {
            await openSidebarIfMobile(pageA, view);
            await waitText(pageA, REMOTE_TITLE, { timeout: 15000 });
            if (view.id === 'desktop-light') {
              await waitText(pageA, '改动尚未写回本机', { timeout: 15000 });
              check(
                'A 電腦側欄有「未写回」時遠端會話只留共享圖示以讓出標題寬度',
                await has(pageA, `${REMOTE_TITLE}，共享文件夹远程会话 · 运行于 ${B_NAME}`),
              );
              await snap(pageA, '00-a-sidebar-unpushed');
            }
            await tap(pageA, view, `${REMOTE_TITLE}，共享文件夹远程会话`);
            await pageA.waitForTimeout(800);

            const chip = await find(pageA, '共享同步状态：', { role: 'button', timeout: 15000 });
            await pageA.mouse.click(chip.x, chip.y);
            await waitText(pageA, '切换本机分支', { timeout: 15000 });

            // 1. 分支選單（當前勾選 main、可切換 feature-ui、停用 hotfix-wt 寫「已在另一个工作树中签出」）。
            await tap(pageA, view, '切换本机分支', { role: 'button' });
            await waitText(pageA, 'feature-ui', { timeout: 15000 });
            check(
              '分支選單：列出本地分支並停用其他工作樹分支',
              (await has(pageA, 'main · 当前分支')) &&
                (await has(pageA, 'feature-ui')) &&
                (await has(pageA, 'hotfix-wt · 已在另一个工作树中签出，不可切换')),
            );
            await snap(pageA, '01-branch-menu');

            // 2. 合併確認卡（遠端副本未推送 + A 有本機執行中會話「本机终端」）。
            await tap(pageA, view, 'feature-ui', { role: 'button' });
            await waitText(pageA, '确认切换到 feature-ui', { timeout: 15000 });
            check(
              '確認卡：合併遠端未推送與本機執行中會話，附三個操作按鈕',
              (await has(pageA, '远程副本（笔记本）有未推送的改动')) &&
                (await has(pageA, '· 本机终端')) &&
                (await has(pageA, '先推送并写回本机', { role: 'button' })) &&
                (await has(pageA, '仍切换', { role: 'button' })) &&
                (await has(pageA, '取消', { role: 'button' })),
            );
            await snap(pageA, '02-confirm-card');

            // 3. dirty 409 攔截：在 A 寫入未提交檔案後按「仍切换」，顯示後端訊息與「在本机打开会话」。
            fs.writeFileSync(path.join(dirA, 'dirty-on-a.txt'), 'dirty on A\n');
            await tap(pageA, view, '仍切换', { role: 'button' });
            await waitText(pageA, '未提交的改动', { timeout: 15000 });
            check(
              'dirty 攔截：顯示後端訊息與「在本机打开会话」',
              (await has(pageA, '本机文件夹有 1 个未提交的改动')) &&
                (await has(pageA, '在本机打开会话', { role: 'button' })),
            );
            await snap(pageA, '03-dirty-conflict');

            // 4. 清掉未提交檔後重新切換成功：回到浮層總覽，本機顯示 feature-ui 且出現「切换到 feature-ui」。
            fs.rmSync(path.join(dirA, 'dirty-on-a.txt'), { force: true });
            await tap(pageA, view, '返回', { role: 'button', nth: 1 });
            await waitText(pageA, '切换本机分支', { timeout: 15000 });
            await tap(pageA, view, '切换本机分支', { role: 'button' });
            await waitText(pageA, 'feature-ui', { timeout: 15000 });
            await tap(pageA, view, 'feature-ui', { role: 'button' });
            await waitText(pageA, '仍切换', { timeout: 15000 });
            await tap(pageA, view, '仍切换', { role: 'button' });
            await waitText(pageA, '切换到 feature-ui', { timeout: 20000 });
            check(
              '切換成功：本機改為 feature-ui 且提示遠端「切换到 feature-ui」，並明示分支不同推送會被拒絕',
              git(dirA, 'branch', '--show-current') === 'feature-ui' &&
                (await has(pageA, '分支 feature-ui', { nth: 0 })) &&
                (await has(pageA, '本机当前在 feature-ui，与远程副本的 main 不同，推送会被拒绝')) &&
                (await nodes(pageA)).every((n) => !n.label.includes('推送将写回本机当前分支')) &&
                (await has(pageA, '切换到 feature-ui', { role: 'button' })),
            );
            await snap(pageA, '04-checkout-success');
          } finally {
            await pageA.close().catch(() => {});
          }
        }
        return;
      }

      if (unpushedOnly) {
        // 同時打開所有指定視圖的 A 頁，由假 Claude 完成一輪寫檔觸發側欄即時更新為「未写回」（零手動 /fetch、不重載）。
        const aPages = [];
        try {
          for (const view of wantedViews) {
            const page = await openApp(browser, a, view, { takeInput: false });
            await openSidebarIfMobile(page, view);
            await waitText(page, 'vis-app', { timeout: 15000 });
            await waitText(page, REMOTE_TITLE, { timeout: 15000 });
            aPages.push({ view, page });
          }
          await b.api('POST', `/sessions/${remoteSessId}/queue`, { text: 'FAKE_WRITE_FILE:b-change.txt' });
          for (const { view, page } of aPages) {
            await waitText(page, '改动尚未写回本机', { timeout: 25000 });
            report.check(
              view,
              'A 側欄遠端會話完成一輪後自動顯示「未写回」（未呼叫 /fetch）',
              await has(page, '改动尚未写回本机', { nth: 0 }),
            );
            await page.waitForTimeout(450);
            const file = path.join(report.dir, `03-a-sidebar-unpushed-${view.id}.png`);
            fs.mkdirSync(report.dir, { recursive: true });
            await page.screenshot({ path: file });
            report.shots.push(file);
          }
        } finally {
          for (const { page } of aPages) await page.close().catch(() => {});
        }

        // 在 B 新開一筆本地終端確保預設開啟非副本會話，再同時打開各視圖的 B 頁，由假 Claude 完成一輪寫檔觸發即時「未推送」。
        const bGuard = await b.api('POST', '/sessions', { projectId: projBPlain.id, agent: 'shell', title: '本地笔记终端' });
        await b.api('PATCH', `/sessions/${bGuard.id}`, { name: '本地笔记终端' }).catch(() => {});
        startedSessions.push({ api: b.api, id: bGuard.id });
        const bPages = [];
        try {
          for (const view of wantedViews) {
            const page = await openApp(browser, b, view, { takeInput: false });
            await openSidebarIfMobile(page, view);
            await waitText(page, 'vis-b', { timeout: 15000 });
            await waitText(page, B_SESS1_TITLE, { timeout: 15000 });
            bPages.push({ view, page });
          }
          await b.api('POST', `/sessions/${bSess1.id}/queue`, { text: 'FAKE_WRITE_FILE:b-local-edit.txt' });
          for (const { view, page } of bPages) {
            await waitText(page, 'vis-b，来自「dev-linux」的共享文件夹 · 分支 main · 改动尚未推送', { timeout: 25000 });
            report.check(
              view,
              'B 側欄副本會話完成一輪後自動顯示「未推送」（未呼叫 /fetch）',
              await has(page, 'vis-b，来自「dev-linux」的共享文件夹 · 分支 main · 改动尚未推送', { nth: 0 }),
            );
            await page.waitForTimeout(450);
            const file = path.join(report.dir, `05b-b-sidebar-unpushed-${view.id}.png`);
            fs.mkdirSync(report.dir, { recursive: true });
            await page.screenshot({ path: file });
            report.shots.push(file);
          }
        } finally {
          for (const { page } of bPages) await page.close().catch(() => {});
        }
        return;
      }

      for (const view of wantedViews) {
        const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
        const snap = async (page, name) => {
          await page.waitForTimeout(450);
          const file = path.join(report.dir, `${name}-${view.id}.png`);
          fs.mkdirSync(report.dir, { recursive: true });
          await page.screenshot({ path: file });
          report.shots.push(file);
        };

        /// 送一句話給 B 上的會話。上一種畫面打開過會話之後，輸入權保留給那一頁，介面送字會被拒：改由 B 的頁面切換過來再送。
        const sendOnB = async (view, id, text) => {
          if (view === wantedViews[0]) {
            await b.api('POST', `/sessions/${id}/queue`, { text });
            return;
          }
          const page = await openApp(browser, b, view, { hash: `#/s/${id}` });
          try {
            // 按「切换到这台」之後輸入框會自動取得焦點；讀屏模式下這時打的字只進瀏覽器的欄位、App 收不到，重新整理一次再填。
            await page.reload();
            await page.waitForSelector('flutter-view', { timeout: 30000 });
            await page.waitForTimeout(1200);
            await enableSemantics(page);
            await fill(page, view, view.mobile ? '下一步要做什么' : '会话输入', text);
            await click(page, view, '发送', { role: 'button', exact: true });
            await page.waitForTimeout(1500);
          } finally {
            await page.close();
          }
        };

        // 每個視圖開始前清空前一次測試改動檔，確保開頁時是乾淨狀態，再由假 CLI 做完一輪觸發自動更新。
        fs.rmSync(path.join(bRepA.path, 'b-change.txt'), { force: true });
        fs.rmSync(path.join(repBCloned.path, 'b-local-edit.txt'), { force: true });

        // 1. A 側欄正常 -> 保持頁面開啟，由假 CLI 在遠端副本寫檔並結束一輪 -> 不呼叫 /fetch、不重載，驗證自動出現「未写回」。
        let pageA = await openApp(browser, a, view, { takeInput: false });
        try {
          await openSidebarIfMobile(pageA, view);
          await waitText(pageA, 'vis-app', { timeout: 15000 });
          await waitText(pageA, REMOTE_TITLE, { timeout: 15000 });
          if (!unpushedOnly) {
            check(
              'A 側欄正常：顯示共享資料夾與遠端會話標記',
              (await has(pageA, 'vis-app，已共享给 1 台远程内核')) &&
                (await has(pageA, '共享文件夹远程会话 · 运行于 笔记本')),
            );
            await snap(pageA, '02-a-sidebar-normal');
          }

          // 由假 Claude 做完一輪改檔（busy -> idle），側欄不靠 /fetch 自動查 GET /pool/replicas?id=… 更新為「未写回」。
          await sendOnB(view, remoteSessId, 'FAKE_WRITE_FILE:b-change.txt');
          await waitText(pageA, '改动尚未写回本机', { timeout: 25000 });
          check(
            'A 側欄遠端會話完成一輪後自動顯示「未写回」（未呼叫 /fetch）',
            await has(pageA, '改动尚未写回本机', { nth: 0 }),
          );
          await snap(pageA, '03-a-sidebar-unpushed');

          if (!unpushedOnly) {
            // 打開遠端會話並點開狀態列同步浮層。
            await tap(pageA, view, `${REMOTE_TITLE}，共享文件夹远程会话`);
            await pageA.waitForTimeout(800);
            const chip = await find(pageA, '共享同步状态：', { role: 'button', timeout: 15000 });
            await pageA.mouse.click(chip.x, chip.y);
            await waitText(pageA, '本机文件夹', { timeout: 15000 });
            check(
              'A 浮層：兩段結構、本機路徑與 1 個未提交改動、在本机打开会话、远程副本與共享详情',
              (await has(pageA, '本机文件夹', { nth: 0 })) &&
                (await has(pageA, '分支 main · 1 个未提交的改动', { nth: 0 })) &&
                (await has(pageA, '在本机打开会话', { role: 'button' })) &&
                (await has(pageA, `远程副本（${B_NAME}）`, { nth: 0 })) &&
                (await has(pageA, '共享详情', { role: 'button' })),
            );
            await snap(pageA, '01-a-popover');
          }
        } finally {
          await pageA.close();
        }

        // 2. B 側欄正常 -> 保持頁面開啟，由假 CLI 在本地副本寫檔並結束一輪 -> 自動出現「未推送」（無手動 /fetch）。
        let pageB = await openApp(browser, b, view, { takeInput: false });
        try {
          await openSidebarIfMobile(pageB, view);
          await waitText(pageB, 'vis-b', { timeout: 15000 });
          await waitText(pageB, B_SESS1_TITLE, { timeout: 15000 });
          if (!unpushedOnly) {
            check(
              'B 側欄正常：副本資料夾與子會話皆標共享圖示',
              (await has(pageB, 'vis-b，来自「dev-linux」的共享文件夹')) &&
                (await has(pageB, '由共享文件夹管理 · 来自「dev-linux」', { nth: 0 })),
            );
            await snap(pageB, '05-b-sidebar-normal');
          }

          await sendOnB(view, bSess1.id, 'FAKE_WRITE_FILE:b-local-edit.txt');
          await waitText(pageB, 'vis-b，来自「dev-linux」的共享文件夹 · 分支 main · 改动尚未推送', { timeout: 25000 });
          check(
            'B 側欄副本會話完成一輪後自動顯示「未推送」（未呼叫 /fetch）',
            await has(pageB, 'vis-b，来自「dev-linux」的共享文件夹 · 分支 main · 改动尚未推送', { nth: 0 }),
          );
          await snap(pageB, '05b-b-sidebar-unpushed');

          if (!unpushedOnly) {
            await openSettings(pageB, view);
            await tap(pageB, view, '共享文件夹', { role: 'button', timeout: 20000 });
            await find(pageB, replicaRow('vis-b'), { timeout: 15000 });
            await snap(pageB, '06a-b1-overview');
            await tap(pageB, view, replicaRow('vis-b'));
            await waitText(pageB, '关联会话（2）', { timeout: 15000 });
            check(
              'B2 詳情顯示「关联会话（2）」與會話項目',
              (await has(pageB, '关联会话（2）', { nth: 0 })) &&
                (await has(pageB, `打开会话 ${B_SESS1_TITLE}`)),
            );
            await snap(pageB, '06-b2-sessions');
          }
        } finally {
          await pageB.close();
        }
      }

      if (unpushedOnly) return;

      // ---- 進入「分支不同」階段 ----
      git(dirB, 'checkout', '-q', '-b', 'trunk');
      await until(
        'B 偵測到 vis-b 分支不同（trunk）',
        async () => {
          const list = await b.api('GET', '/pool/replicas');
          const found = (list.replicas ?? []).find((r) => r.id === repBAdded.id);
          return found?.sourceBranch === 'trunk' ? found : null;
        },
        25000,
      );

      for (const view of wantedViews) {
        const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
        const snap = async (page, name) => {
          await page.waitForTimeout(450);
          const file = path.join(report.dir, `${name}-${view.id}.png`);
          fs.mkdirSync(report.dir, { recursive: true });
          await page.screenshot({ path: file });
          report.shots.push(file);
        };

        // 4. B 側欄分支不同 + B 兩段式浮層（來源唯讀）。
        let pageB = await openApp(browser, b, view);
        try {
          await openSidebarIfMobile(pageB, view);
          await waitText(pageB, 'vis-b', { timeout: 15000 });
          await waitText(pageB, '来源已切换到 trunk', { timeout: 15000 });
          check('B 側欄顯示「分支不同」', await has(pageB, '来源已切换到 trunk', { nth: 0 }));
          await snap(pageB, '07-b-sidebar-switched');

          await tap(pageB, view, `${B_SESS1_TITLE}，由共享文件夹管理`);
          await pageB.waitForTimeout(800);
          const chip = await find(pageB, '共享同步状态：', { role: 'button', timeout: 15000 });
          await pageB.mouse.click(chip.x, chip.y);
          await waitText(pageB, `来源文件夹（${A_NAME} · 只读）`, { timeout: 15000 });
          check(
            'B 浮層：兩段結構、來源唯讀與明示回 A 操作',
            (await has(pageB, `来源文件夹（${A_NAME} · 只读）`, { nth: 0 })) &&
              (await has(pageB, `切换来源分支或处理冲突请在「${A_NAME}」上操作。`, { nth: 0 })) &&
              (await has(pageB, '本地副本', { nth: 0 })),
          );
          await snap(pageB, '08-b-popover');
        } finally {
          await pageB.close();
        }
      }

      // ---- 進入「冲突」階段（A 端真寫回衝突）----
      // 先讓 B 與 A 快照對齊，再於 shadow.git 的 post-receive 鉤子修改 A 的 hello.txt，
      // 讓 B 推送抵達後、A 寫回檢查前偵測到本機檔案已被外部修改，穩定觸發真實寫回衝突封鎖。
      await b.api('POST', `/pool/replicas/${bRepA.id}/update`, {}).catch(() => {});
      const hooksDir = path.join(a.dirs.data, 'pool', 'shares', shareId, 'shadow.git', 'hooks');
      fs.mkdirSync(hooksDir, { recursive: true });
      const hookPath = path.join(hooksDir, 'post-receive');
      const escapedHello = path.join(dirA, 'hello.txt').replace(/'/g, "'\\''");
      fs.writeFileSync(hookPath, `#!/bin/sh\nprintf 'from-a-conflict\\n' > '${escapedHello}'\n`, { mode: 0o755 });
      fs.writeFileSync(path.join(bRepA.path, 'hello.txt'), 'from-b-conflict\n');
      await b.api('POST', `/pool/replicas/${bRepA.id}/push`, { message: 'trigger conflict' }).catch(() => {});
      try {
        fs.rmSync(hookPath, { force: true });
      } catch {}
      const blockedShare = await until(
        'A 進入寫回衝突封鎖',
        async () => {
          const d = await a.api('GET', `/pool/shares/${shareId}`);
          return d.state === 'blocked' ? d : null;
        },
        20000,
      );
      report.check('', 'A 端 vis-app 進入衝突封鎖', blockedShare.state === 'blocked', `tx=${blockedShare.blockedTx}`);

      for (const view of wantedViews) {
        const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
        const snap = async (page, name) => {
          await page.waitForTimeout(450);
          const file = path.join(report.dir, `${name}-${view.id}.png`);
          fs.mkdirSync(report.dir, { recursive: true });
          await page.screenshot({ path: file });
          report.shots.push(file);
        };
        let pageA = await openApp(browser, a, view);
        try {
          await openSidebarIfMobile(pageA, view);
          await waitText(pageA, 'vis-app', { timeout: 15000 });
          await waitText(pageA, '存在写回冲突', { timeout: 15000 });
          check('A 側欄衝突優先於未写回，顯示「冲突」', await has(pageA, '存在写回冲突', { nth: 0 }));
          await snap(pageA, '04-a-sidebar-conflict');
        } finally {
          await pageA.close();
        }
      }
    } finally {
      for (const s of startedSessions) {
        await s.api('POST', `/sessions/${s.id}/terminate`, {}).catch(() => {});
      }
      await b.stop().catch(() => {});
      b.cleanup();
    }
  },
  {
    env: { TAP_CODE_POOL: '1', TAP_CODE_POOL_FETCH_INTERVAL_SECS: '2' },
  },
);
