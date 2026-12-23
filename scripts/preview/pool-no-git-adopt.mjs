#!/usr/bin/env node
// 按分支同步的預覽（desktop-light、phone-light、phone-dark），接兩台真的測試後端：
// 1. 建 Git 共享 → 移走 .git → 等 A、B 都顯示「未找到原 Git 仓库，已暂停同步」（01、02）→ 放回 .git 後自動恢復同步（03）。
// 2. 建未使用 Git 的共享 → 在 A 執行 git init -b trunk 並提交 → B 顯示切換到 trunk 的提示（04）→ 點「切换到 trunk」切換完成並在 trunk（05）。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { find, openApp, openSettings, run, startBackend, until, waitText } from './kit.mjs';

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
      console.log(`比對失敗：${error.message}`);
      return false;
    },
  );

await run(
  async ({ backend: b, browser, report, opts }) => {
    const a = await startBackend({
      server: opts.server,
      app: opts.app,
      keep: opts.keep,
      env: { TAP_CODE_POOL: '1', TAP_CODE_POOL_FETCH_INTERVAL_SECS: '2' },
    });
    const wantedViews = opts.views.length
      ? opts.views
      : [
          { id: 'desktop-light', width: 1280, height: 860, dark: false, mobile: false },
          { id: 'phone-light', width: 390, height: 844, dark: false, mobile: true },
          { id: 'phone-dark', width: 390, height: 844, dark: true, mobile: true },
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

        // ---- 情境 1：Git 共享移走 .git → A、B 暫停 → 放回自動恢復 ----
        const gitDir = path.join(a.root, `git-${tag}`);
        const gitBackup = path.join(a.root, `git-${tag}-dotgit-bak`);
        fs.mkdirSync(gitDir, { recursive: true });
        fs.writeFileSync(path.join(gitDir, 'hello.txt'), 'v1\n');
        git(gitDir, 'init', '-q', '-b', 'main');
        git(gitDir, 'add', '.');
        git(gitDir, 'commit', '-qm', 'init');

        const gitShareName = `git-${tag}`;
        const gitShare = await a.api('POST', '/pool/shares', {
          path: gitDir,
          name: gitShareName,
          excludes: [],
          peers: [bId],
          useGitignore: false,
        });
        await b.api('GET', `/pool/servers/${server.id}/available`);
        const gitRep = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: gitShare.id });
        await b.api('POST', `/pool/replicas/${gitRep.id}/clone`, {});

        // 移走 .git，等 A 與 B 都觀測到 paused_no_git。
        fs.renameSync(path.join(gitDir, '.git'), gitBackup);
        const aPaused = await until(
          'A 偵測到 paused_no_git',
          async () => {
            const d = await a.api('GET', `/pool/shares/${gitShare.id}`);
            return d.syncState === 'paused_no_git' ? d : null;
          },
          20000,
        );
        const bPaused = await until(
          'B 偵測到來源 paused_no_git',
          async () => {
            const list = await b.api('GET', '/pool/replicas');
            const found = (list.replicas ?? []).find((r) => r.id === gitRep.id);
            return found?.sourcePaused === true && found?.sourceState === 'paused_no_git' ? found : null;
          },
          25000,
        );
        check('移走 .git 後 A 與 B 都進入 paused_no_git', aPaused.syncState === 'paused_no_git' && bPaused.sourceState === 'paused_no_git');

        let pageA = await openApp(browser, a, view);
        try {
          await openSettings(pageA, view);
          await tap(pageA, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageA, gitShareName, { timeout: 15000 });
          await tap(pageA, view, gitShareName);
          await waitText(pageA, '未找到原 Git 仓库，已暂停同步', { timeout: 15000 });
          check(
            'A 詳情顯示未找到原 Git 倉庫標題、說明、當前分支與重建按鈕',
            (await has(pageA, '未找到原 Git 仓库，已暂停同步', { nth: 0 })) &&
              (await has(pageA, '未找到原 Git 仓库（已暂停同步）', { nth: 0 })) &&
              (await has(pageA, '重建共享历史', { role: 'button', nth: 0 })),
          );
          await snap(pageA, '01-a-no-git');
        } finally {
          await pageA.close();
        }

        let pageB = await openApp(browser, b, view);
        try {
          await openSettings(pageB, view);
          await tap(pageB, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageB, gitShareName, { timeout: 15000 });
          await tap(pageB, view, `查看 ${gitShareName} 的同步状态`, { role: 'button' });
          await waitText(pageB, `「${A_NAME}」未找到原 Git 仓库，已暂停同步`, { timeout: 15000 });
          check(
            'B 副本詳情顯示未找到原 Git 倉庫與來源分支文字',
            (await has(pageB, `「${A_NAME}」未找到原 Git 仓库，已暂停同步`, { nth: 0 })) &&
              (await has(pageB, '未找到原 Git 仓库', { nth: 0 })),
          );
          await snap(pageB, '02-b-no-git');
        } finally {
          await pageB.close();
        }

        // 放回 .git，等 A 與 B 自動恢復同步。
        fs.renameSync(gitBackup, path.join(gitDir, '.git'));
        await until(
          'A 恢復同步',
          async () => {
            const d = await a.api('GET', `/pool/shares/${gitShare.id}`);
            return d.syncState === 'active' ? d : null;
          },
          20000,
        );
        const bResumed = await until(
          'B 自動恢復同步',
          async () => {
            const list = await b.api('GET', '/pool/replicas');
            const found = (list.replicas ?? []).find((r) => r.id === gitRep.id);
            return found && !found.sourcePaused ? found : null;
          },
          25000,
        );
        check('放回 .git 後 B 自動恢復同步', !bResumed.sourcePaused, `sourceState=${bResumed.sourceState ?? 'null'}`);

        pageB = await openApp(browser, b, view);
        try {
          await openSettings(pageB, view);
          await tap(pageB, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageB, gitShareName, { timeout: 15000 });
          await tap(pageB, view, `查看 ${gitShareName} 的同步状态`, { role: 'button' });
          await waitText(pageB, '本地分支与提交', { timeout: 15000 });
          const stillPaused = await find(pageB, '未找到原 Git 仓库', { timeout: 1500, nth: 0 }).then(
            () => true,
            () => false,
          );
          check('恢復後 B 副本詳情不再顯示未找到原 Git 倉庫', !stillPaused);
          await snap(pageB, '03-b-no-git-resumed');
        } finally {
          await pageB.close();
        }

        // ---- 情境 2：未使用 Git 的共享加入 Git（git init -b trunk）→ B 提示 → 切換到 trunk ----
        const plainDir = path.join(a.root, `plain-${tag}`);
        fs.mkdirSync(plainDir, { recursive: true });
        fs.writeFileSync(path.join(plainDir, 'notes.txt'), 'plain-v1\n');

        const plainName = `plain-${tag}`;
        const plainShare = await a.api('POST', '/pool/shares', {
          path: plainDir,
          name: plainName,
          excludes: [],
          peers: [bId],
          useGitignore: false,
        });
        await b.api('GET', `/pool/servers/${server.id}/available`);
        const plainRep = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: plainShare.id });
        const plainCloned = await b.api('POST', `/pool/replicas/${plainRep.id}/clone`, {});
        fs.writeFileSync(path.join(plainCloned.path, 'local-draft.txt'), 'keep-me\n');

        git(plainDir, 'init', '-q', '-b', 'trunk');
        git(plainDir, 'add', '.');
        git(plainDir, 'commit', '-qm', 'adopt trunk');

        const bAdopted = await until(
          'B 觀測到來源加入 Git 並位於 trunk',
          async () => {
            const list = await b.api('GET', '/pool/replicas');
            const found = (list.replicas ?? []).find((r) => r.id === plainRep.id);
            return found?.sourceVersioned === true && found?.sourceBranch === 'trunk' ? found : null;
          },
          25000,
        );
        check('未使用 Git 共享加入 Git 後 B 偵測到 trunk', bAdopted.sourceBranch === 'trunk', `branch=${bAdopted.branch}`);

        pageB = await openApp(browser, b, view);
        try {
          await openSettings(pageB, view);
          await tap(pageB, view, '共享文件夹', { role: 'button', timeout: 20000 });
          await waitText(pageB, plainName, { timeout: 15000 });
          await tap(pageB, view, `查看 ${plainName} 的同步状态`, { role: 'button' });
          await waitText(pageB, '来源已切换到 trunk', { timeout: 15000 });
          check(
            '加入 Git 後 B 顯示切換到 trunk 的提示與按鈕',
            (await has(pageB, '来源已切换到 trunk', { nth: 0 })) &&
              (await has(pageB, '切换到 trunk', { role: 'button' })),
          );
          await snap(pageB, '04-b-adopt-trunk');

          await tap(pageB, view, '切换到 trunk', { role: 'button' });
          const afterSwitch = await until(
            'B 切換完成位於 trunk',
            async () => {
              const list = await b.api('GET', '/pool/replicas');
              const found = (list.replicas ?? []).find((r) => r.id === plainRep.id);
              return found?.branch === 'trunk' ? found : null;
            },
            20000,
          );
          const draftKept = fs.existsSync(path.join(plainCloned.path, 'local-draft.txt'));
          check('切換後副本在 trunk 且未提交檔案保留', afterSwitch.branch === 'trunk' && draftKept, `branch=${afterSwitch.branch}, draftKept=${draftKept}`);
          await snap(pageB, '05-b-adopt-switched');
        } finally {
          await pageB.close();
        }
      }
    } finally {
      await a.stop().catch(() => {});
      a.cleanup();
    }
  },
  {
    env: { TAP_CODE_POOL: '1', TAP_CODE_POOL_FETCH_INTERVAL_SECS: '2' },
  },
);
