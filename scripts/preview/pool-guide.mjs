#!/usr/bin/env node
// 共享資料夾圖文使用說明與空白頁的預覽（電腦與手機 × 淺色與深色），可另跑內建經典主題（default）確認配色：
// - 01-guide-overview：總覽圖（含 1–4 序號）與首次設定小圖
// - 02-guide-daily：日常步驟流程圖，以座標檢查整塊都在畫面內
// - 03-guide-branches：分支對照圖，以座標檢查整塊都在畫面內
// - 04-guide-tips：常見提示（側欄記號與展開的「更多」）
import fs from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, find, openApp, openSettings, run, waitText } from './kit.mjs';

async function scrollGuide(page, view, deltaY) {
  const x = view.mobile ? view.width * 0.5 : view.width * 0.58;
  const y = view.height * 0.5;
  await page.mouse.move(x, y);
  await page.mouse.wheel(0, deltaY);
  await page.waitForTimeout(420);
}

async function rectAndClip(page, target, match = {}) {
  const node = await find(page, target, { timeout: 8000, nth: 0, ...match });
  const box = await page.evaluate(({ needle, x, y }) => {
    const all = [...document.querySelectorAll('flt-semantics')];
    const byLabel = all.filter((el) => (el.getAttribute('aria-label') || '').includes(needle));
    byLabel.sort((a, b) => (a.getAttribute('aria-label')?.length ?? 0) - (b.getAttribute('aria-label')?.length ?? 0));
    const byPoint = all.filter((el) => {
      const r = el.getBoundingClientRect();
      return Math.abs(r.left + r.width / 2 - x) < 0.5 && Math.abs(r.top + r.height / 2 - y) < 0.5;
    });
    const el = byLabel[0] || byPoint.at(-1);
    const r = el ? el.getBoundingClientRect() : null;
    const clip = { top: 0, bottom: innerHeight };
    for (let cur = el?.parentElement; cur; cur = cur.parentElement) {
      const style = getComputedStyle(cur);
      if (style.overflowY === 'visible' && style.overflowX === 'visible') continue;
      const cr = cur.getBoundingClientRect();
      clip.top = Math.max(clip.top, cr.top);
      clip.bottom = Math.min(clip.bottom, cr.bottom);
    }
    return { rect: r ? { top: r.top, bottom: r.bottom, height: r.height } : null, clip };
  }, { needle: target, x: node.x, y: node.y });
  return { node, ...box };
}

/// 把指定整塊圖解捲到設定面板可見區中央，並確認其頂底皆在可見範圍內。
async function scrollBlockFullyVisible(page, view, target, match = {}) {
  let last = null;
  for (let i = 0; i < 20; i++) {
    last = await rectAndClip(page, target, match);
    const { rect, clip } = last;
    if (rect && rect.top >= clip.top + 4 && rect.bottom <= clip.bottom - 4) {
      return { ok: true, rect, clip };
    }
    if (!rect) break;
    const clipMid = (clip.top + clip.bottom) / 2;
    const rectMid = (rect.top + rect.bottom) / 2;
    const delta = Math.max(-460, Math.min(460, rectMid - clipMid));
    if (Math.abs(delta) < 2) break;
    await scrollGuide(page, view, delta);
  }
  return {
    ok: !!(last?.rect && last.rect.top >= last.clip.top - 2 && last.rect.bottom <= last.clip.bottom + 2),
    rect: last?.rect,
    clip: last?.clip,
  };
}

async function scrollIntoAndClick(page, view, target, match = {}) {
  for (let i = 0; i < 20; i++) {
    const { node, clip } = await rectAndClip(page, target, match);
    if (node.y >= clip.top + 16 && node.y <= clip.bottom - 16) {
      await page.mouse.click(node.x, node.y);
      await page.waitForTimeout(450);
      return node;
    }
    const want = clip.top + (clip.bottom - clip.top) * 0.5;
    await scrollGuide(page, view, Math.max(-460, Math.min(460, node.y - want)));
  }
  throw new Error(`無法捲動「${target}」進可見區`);
}

const has = (page, target, match = {}) =>
  find(page, target, { timeout: 4000, nth: 0, ...match }).then(
    () => true,
    (error) => {
      console.log(`比對失敗：${error.message}`);
      return false;
    },
  );

await run(
  async ({ backend, browser, report, opts }) => {
    const classicView = {
      id: 'desktop-classic-light',
      width: 1280,
      height: 860,
      dark: false,
      mobile: false,
      theme: 'default',
    };
    const wantedViews =
      process.env.TAP_PREVIEW_THEME_ONLY === '1'
        ? [classicView]
        : opts.views;

    for (const view of wantedViews) {
      const check = (name, ok, detail = '') => report.check(view, name, ok, detail);
      const snap = async (page, name) => {
        await page.waitForTimeout(450);
        const file = path.join(report.dir, `${name}-${view.id}.png`);
        fs.mkdirSync(report.dir, { recursive: true });
        await page.screenshot({ path: file });
        report.shots.push(file);
      };

      const page = await openApp(browser, backend, view, { takeInput: false });
      try {
        if (view.theme) {
          await page.evaluate(
            ({ theme, dark }) => {
              localStorage.setItem(
                'tap-code.app.prefs.json',
                JSON.stringify({ theme, themeVariant: dark ? 'dark' : 'light' }),
              );
            },
            { theme: view.theme, dark: view.dark },
          );
          await page.reload();
          await page.waitForSelector('flutter-view', { timeout: 30000 });
          await page.waitForTimeout(1000);
          await enableSemantics(page);
          await waitText(page, '设置', { timeout: 15000 });
        }

        // 打開「设置 → 执行内核 → 共享文件夹」並進入「使用说明」。
        await openSettings(page, view);
        await click(page, view, '共享文件夹', { role: 'button', timeout: 20000 });
        await waitText(page, '使用说明', { timeout: 15000 });
        await click(page, view, '使用说明', { role: 'button' });
        await waitText(page, '工作原理总览图', { timeout: 15000 });

        // 1. 總覽圖（含 1–4 序號）與首次設定。
        const ov = await scrollBlockFullyVisible(page, view, '工作原理总览图');
        check(
          '總覽圖完整在可見區並含 1–4 順序讀屏',
          ov.ok && (await has(page, '顺序为：1 同步文件到远程')),
          ov.rect ? `rect=${Math.round(ov.rect.top)}..${Math.round(ov.rect.bottom)} clip=${Math.round(ov.clip.top)}..${Math.round(ov.clip.bottom)}` : '',
        );
        await snap(page, '01-guide-overview');

        // 2. 日常步骤流程圖（捲動到整塊都在可見區內並以座標檢查）。
        const daily = await scrollBlockFullyVisible(page, view, '日常四步流程图');
        check(
          '日常步骤流程圖完整在可見區內',
          daily.ok,
          daily.rect ? `rect=${Math.round(daily.rect.top)}..${Math.round(daily.rect.bottom)} clip=${Math.round(daily.clip.top)}..${Math.round(daily.clip.bottom)}` : '',
        );
        await snap(page, '02-guide-daily');

        // 3. 分支對照圖（捲動到整塊都在可見區內並以座標檢查）。
        const br = await scrollBlockFullyVisible(page, view, '分支对照图');
        check(
          '分支對照圖完整在可見區並寫明「切换到 <分支名>」',
          br.ok && (await has(page, '切换到 <分支名>')),
          br.rect ? `rect=${Math.round(br.rect.top)}..${Math.round(br.rect.bottom)} clip=${Math.round(br.clip.top)}..${Math.round(br.clip.bottom)}` : '',
        );
        await snap(page, '03-guide-branches');

        // 4. 常見提示＋展開「更多」（確認已暂停修正與「未找到原 Git 仓库」）。
        await scrollIntoAndClick(page, view, '展开更多提示与同步限制', { role: 'button' });
        await scrollGuide(page, view, 420);
        await waitText(page, '未找到原 Git 仓库', { timeout: 10000 });
        check(
          '常見提示展開「更多」顯示「未找到原 Git 仓库」與大小限制',
          (await has(page, '本机正在变基或不在任何分支上，切换回分支后自动继续')) &&
            (await has(page, '未找到原 Git 仓库')) &&
            (await has(page, '100 MiB')),
        );
        await snap(page, '04-guide-tips');
      } finally {
        await page.close().catch(() => {});
      }
    }
  },
  {
    env: { TAP_CODE_POOL: '1', TAP_CODE_THEMES_DIR: path.resolve('themes') },
  },
);
