#!/usr/bin/env node
// 按分支同步的預覽（phone-light、phone-dark、desktop-light），接兩台真的測試後端：
// 1. A 收到 B 的推送、寫回前來源切到別的分支 → A 端顯示暫停等待（01）→ 切回原分支顯示可繼續（02）→ 點「继续写回」完成寫回並核對本機檔案（03）。
// 2. 原分支刪除 → A 端點「放弃写回」顯示確認框（04）→ 確認後顯示「已放弃写回」與備份資訊（05）。
// 3. A 重建共享歷史，B 副本有未提交檔案與未推送提交 → B 端副本詳情點「重新取得」顯示原位封存確認（06）→ 點「封存并重新取得」完成並提示保留位置（07），核對磁碟上舊目錄與未提交檔案仍在。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { enableSemantics, find, openApp, openSettings, replicaRow, run, sleep, startBackend, until, waitText } from './kit.mjs';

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
  find(page, target, { timeout: 3000, ...match }).then(
    () => true,
    (error) => {
      // 沒比中時印出原因（找不到，或比中幾個同名的），檢查失敗才查得到是畫面還是比對的問題。
      console.log(`比對失敗：${error.message}`);
      return false;
    },
  );

function installSwitchHook(aDataDir, shareId, sourceDir, targetBranch, { deleteBranch } = {}) {
  const hooksDir = path.join(aDataDir, 'pool', 'shares', shareId, 'shadow.git', 'hooks');
  fs.mkdirSync(hooksDir, { recursive: true });
  const hookPath = path.join(hooksDir, 'post-receive');
  const escapedSource = sourceDir.replace(/'/g, "'\\''");
  const delLine = deleteBranch ? `\ngit -C '${escapedSource}' branch -D '${deleteBranch}' || true` : '';
  const script = `#!/bin/sh
unset GIT_DIR GIT_QUARANTINE_PATH
git -C '${escapedSource}' symbolic-ref HEAD 'refs/heads/${targetBranch}'${delLine}
`;
  fs.writeFileSync(hookPath, script, { mode: 0o755 });
  return hookPath;
}

function removeHook(hookPath) {
  try {
    fs.rmSync(hookPath, { force: true });
  } catch {}
}

await run(
  async ({ backend: b, browser, report, opts }) => {
    const a = await startBackend({
      server: opts.server,
      app: opts.app,
      keep: opts.keep,
      env: { TAP_CODE_POOL: '1' },
    });
    const wantedViews = opts.views.length
      ? opts.views
      : [
          { id: 'phone-light', width: 390, height: 844, dark: false, mobile: true },
          { id: 'phone-dark', width: 390, height: 844, dark: true, mobile: true },
          { id: 'desktop-light', width: 1280, height: 860, dark: false, mobile: false },
        ];
    try {
      await a.api('PUT', '/system/identity', { name: A_NAME });
      await b.api('PUT', '/system/identity', { name: B_NAME });
      const bId = (await b.api('GET', '/info')).backendId;

      const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
      report.check('', 'B 已連上 A', server.state === 'online', server.state);
      await until(
        'A 登記 B',
        async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
        30000,
      );

      for (const view of wantedViews) {
        const tag = view.id.replace(/[^a-z0-9]/gi, '');
        const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
        const snap = async (page, name) => {
          await page.waitForTimeout(400);
          const file = path.join(report.dir, `${name}-${view.id}.png`);
          fs.mkdirSync(report.dir, { recursive: true });
          await page.screenshot({ path: file });
          report.shots.push(file);
        };

        // 每個視圖獨立建立共享資料夾與副本，避免互相污染。
        const srcDir = path.join(a.root, `src-${tag}`);
        fs.mkdirSync(srcDir, { recursive: true });
        fs.writeFileSync(path.join(srcDir, 'hello.txt'), 'v1\n');
        git(srcDir, 'init', '-q', '-b', 'main');
        git(srcDir, 'add', '.');
        git(srcDir, 'commit', '-qm', 'init');
        git(srcDir, 'branch', 'other');

        const shareName = `repo-${tag}`;
        const share = await a.api('POST', '/pool/shares', {
          path: srcDir,
          name: shareName,
          excludes: [],
          peers: [bId],
          useGitignore: false,
        });
        await b.api('GET', `/pool/servers/${server.id}/available`);
        const added = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share.id });
        const cloned = await b.api('POST', `/pool/replicas/${added.id}/clone`, {});
        const copyDir = cloned.path;

        // ---- 情境 1：等待切換 → 切回原分支 → 繼續寫回 ----
        const hook1 = installSwitchHook(a.dirs.data, share.id, srcDir, 'other');
        fs.writeFileSync(path.join(copyDir, 'hello.txt'), 'from-b-v2\n');
        await b.api('POST', `/pool/replicas/${added.id}/push`, { message: 'push v2' });
        removeHook(hook1);

        const waitDetail1 = await until(
          'A 進入等待寫回封鎖狀態',
          async () => {
            const d = await a.api('GET', `/pool/shares/${share.id}`);
            return d.state === 'blocked' && d.blockedTx ? d : null;
          },
          20000,
        );
        check('推送後來源切走，A 進入封鎖等待', waitDetail1.state === 'blocked', `tx=${waitDetail1.blockedTx}`);

        let pageA = await openApp(browser, a, view);
        try {
          await openSettings(pageA, view);
          await tap(pageA, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageA, shareName, { timeout: 15000 });
          await tap(pageA, view, `处理 ${shareName} 的写回冲突`, { role: 'button' });
          await waitText(pageA, '写回已暂停', { timeout: 15000 });
          check(
            '等待畫面顯示「写回已暂停」、後端原因與放棄／重試按鈕',
            (await has(pageA, '不再需要这次写回时，可以放弃写回。')) &&
              (await has(pageA, '放弃写回', { role: 'button' })) &&
              (await has(pageA, '重试', { role: 'button' })),
          );
          await snap(pageA, '01-waiting-paused');

          // 手機淺色補截：seen 與 abandonSeen 同時有值（未記錄分支的舊寫回遇到 Git 來源，同時呈現四種處理方式與「放弃写回」）。
          if (view.id === 'phone-light') {
            const txUrlPattern = `**/api/v1/pool/shares/${share.id}/transactions/${waitDetail1.blockedTx}`;
            await pageA.route(txUrlPattern, async (route) => {
              const resp = await route.fetch();
              const json = await resp.json();
              json.branch = null;
              json.source = { branch: 'main', versioned: true, syncState: 'active' };
              json.waiting = false;
              json.seen = 'preview-seen-both';
              json.abandonSeen = json.abandonSeen || 'preview-abandon-both';
              json.items = [
                {
                  path: 'hello.txt',
                  state: 'conflict',
                  reason: '本机文件已被修改',
                  before: { mode: 33188, oid: '1111111', bytes: 3 },
                  after: { mode: 33188, oid: '2222222', bytes: 10 },
                  currentBytes: 12,
                },
              ];
              await route.fulfill({ response: resp, json });
            });
            // 觸發重讀並截圖（08-conflict-or-abandon-phone-light.png）。
            await pageA.reload({ waitUntil: 'domcontentloaded' });
            await sleep(1200);
            await enableSemantics(pageA);
            await openSettings(pageA, view);
            await tap(pageA, view, '共享文件夹', { role: 'button', timeout: 20000 });
            await waitText(pageA, shareName, { timeout: 15000 });
            await tap(pageA, view, `处理 ${shareName} 的写回冲突`, { role: 'button' });
            await waitText(pageA, '写回已停止 · 等待选择处理方式', { timeout: 15000 });
            check(
              'seen 與 abandonSeen 同時有值：顯示四種處理方式與「放弃写回」',
              (await has(pageA, '选择后写入当前分支 main；也可以放弃写回。')) &&
                (await has(pageA, '处理方式（四选一，套用到剩余全部项目）', { nth: 0 })) &&
                (await has(pageA, '放弃写回', { role: 'button' })),
            );
            await snap(pageA, '08-conflict-or-abandon');
            await pageA.unroute(txUrlPattern);
          }

          // 來源切回 main，重開頁面進入可繼續畫面。
          git(srcDir, 'symbolic-ref', 'HEAD', 'refs/heads/main');
        } finally {
          await pageA.close();
        }

        // 重開 A 頁面查看「来源已切换回 main，可以继续写回。」並按「继续写回」。
        pageA = await openApp(browser, a, view);
        try {
          await openSettings(pageA, view);
          await tap(pageA, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageA, shareName, { timeout: 15000 });
          await tap(pageA, view, `处理 ${shareName} 的写回冲突`, { role: 'button' });
          await waitText(pageA, '继续写回', { timeout: 15000 });
          check('來源切回後顯示可繼續寫回與按鈕', await has(pageA, '来源已切换回 main，可以继续写回。'));
          await snap(pageA, '02-waiting-can-continue');

          await tap(pageA, view, '继续写回', { role: 'button', exact: true });
          await waitText(pageA, '已处理完成', { timeout: 20000 });
          const diskText = fs.readFileSync(path.join(srcDir, 'hello.txt'), 'utf8').trim();
          check('點擊「继续写回」後本機檔案已寫入', diskText === 'from-b-v2', `hello.txt=${diskText}`);
          await snap(pageA, '03-continued-done');
        } finally {
          await pageA.close();
        }

        // ---- 情境 2：原分支刪除 → 放棄寫回 ----
        git(srcDir, 'checkout', '-q', '-b', 'temp-work');
        await b.api('POST', `/pool/replicas/${added.id}/fetch`, {});
        await b.api('POST', `/pool/replicas/${added.id}/switch`, { branch: 'temp-work' });
        const hook2 = installSwitchHook(a.dirs.data, share.id, srcDir, 'main', { deleteBranch: 'temp-work' });
        fs.writeFileSync(path.join(copyDir, 'hello.txt'), 'from-b-temp\n');
        await b.api('POST', `/pool/replicas/${added.id}/push`, { message: 'push temp-work' });
        removeHook(hook2);

        const waitDetail2 = await until(
          'A 進入 temp-work 等待寫回封鎖狀態',
          async () => {
            const d = await a.api('GET', `/pool/shares/${share.id}`);
            return d.state === 'blocked' && d.blockedTx ? d : null;
          },
          20000,
        );
        check('原分支刪除後 A 進入封鎖等待', waitDetail2.state === 'blocked', `tx=${waitDetail2.blockedTx}`);

        pageA = await openApp(browser, a, view);
        try {
          await openSettings(pageA, view);
          await tap(pageA, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageA, shareName, { timeout: 15000 });
          await tap(pageA, view, `处理 ${shareName} 的写回冲突`, { role: 'button' });
          await waitText(pageA, '放弃写回', { timeout: 15000 });
          await tap(pageA, view, '放弃写回', { role: 'button', exact: true });
          await waitText(pageA, '提交仍保留在 temp-work 的共享历史中', { timeout: 10000 });
          check('放棄寫回確認框列出原分支與保留說明', await has(pageA, '备份保留 30 天'));
          await snap(pageA, '04-abandon-confirm');

          // ArmedDangerButton 有短暫防誤觸倒數，待可點擊後再送出放棄。
          await sleep(1800);
          await tap(pageA, view, '放弃写回', { role: 'button', exact: true });
          await waitText(pageA, '已放弃写回', { timeout: 20000 });
          check('放棄完成後顯示「已放弃写回」與清除備份按鈕', await has(pageA, '清除备份', { role: 'button' }));
          await snap(pageA, '05-abandoned-done');
        } finally {
          await pageA.close();
        }

        // ---- 情境 3：重建共享歷史 + B 副本未提交與未推送內容 → 封存確認 → 核對舊目錄仍在 ----
        // 切回 main 並製造未推送提交與未提交檔案。
        await b.api('POST', `/pool/replicas/${added.id}/fetch`, {});
        await b.api('POST', `/pool/replicas/${added.id}/switch`, { branch: 'main' });
        fs.writeFileSync(path.join(copyDir, 'local-unpushed.txt'), 'unpushed commit\n');
        git(copyDir, 'add', 'local-unpushed.txt');
        git(copyDir, 'commit', '-qm', 'local unpushed commit');
        fs.writeFileSync(path.join(copyDir, 'dirty-note.txt'), 'uncommitted draft\n');

        // A 重建共享歷史，B 檢查後變成 rebuilt。
        await a.api('POST', `/pool/shares/${share.id}/rebuild`, {});
        await b.api('POST', `/pool/replicas/${added.id}/fetch`, {}).catch(() => {});
        await until(
          'B 偵測到共享歷史已重建',
          async () => {
            const list = await b.api('GET', '/pool/replicas');
            const rep = list.replicas.find((r) => r.id === added.id);
            return rep?.state === 'rebuilt' ? rep : null;
          },
          20000,
        );

        const pageB = await openApp(browser, b, view);
        try {
          await openSettings(pageB, view);
          await tap(pageB, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await tap(pageB, view, replicaRow(shareName), { timeout: 20000 });
          await waitText(pageB, '重新取得', { timeout: 15000 });
          await tap(pageB, view, '重新取得', { role: 'button', exact: true, nth: 0 });
          await waitText(pageB, '封存并重新取得', { timeout: 15000 });
          check(
            '封存確認卡列出未提交檔數、未推送分支與封存位置',
            (await has(pageB, '未提交或未追踪的文件：1 个')) &&
              (await has(pageB, '分支 main：1 个未推送提交')) &&
              (await has(pageB, '封存位置：')),
          );
          await snap(pageB, '06-archive-confirm');

          await tap(pageB, view, '封存并重新取得', { role: 'button', exact: true });
          await waitText(pageB, '旧副本已保留在', { timeout: 30000 });
          await snap(pageB, '07-archive-done');

          // 核對磁碟上舊副本封存目錄與未提交檔案確實保留。
          const replicasDir = path.dirname(copyDir);
          const archivedDirs = fs
            .readdirSync(replicasDir)
            .filter((name) => name.startsWith(`${added.id}.old-`));
          const preserved =
            archivedDirs.length > 0 &&
            fs.existsSync(path.join(replicasDir, archivedDirs[0], 'dirty-note.txt')) &&
            fs.existsSync(path.join(replicasDir, archivedDirs[0], 'local-unpushed.txt'));
          check('封存完成後舊目錄與未提交／未推送檔案仍在磁碟上', preserved, archivedDirs.join(', '));
        } finally {
          await pageB.close();
        }
      }
    } finally {
      await a.stop();
      a.cleanup();
    }
  },
  // B 的背景檢查一連上 A，等待中的寫回就會自己接著做完：拉長間隔，讓「继续写回」那一步由頁面來按。
  { env: { TAP_CODE_POOL: '1', TAP_CODE_POOL_FETCH_INTERVAL_SECS: '3600' } },
);
