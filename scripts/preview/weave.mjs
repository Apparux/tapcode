#!/usr/bin/env node
// 织线（设置「外观 → 织线」）預覽：團隊「流程 → 按时间」的布，與對話裡每輪工作織成的帶子。
// 資料是 weave-seed.mjs 的虛構團隊，全部經真的測試後端。電腦與手機各用一個後端同時擷取：同一個會話的輸入權只在一台裝置上，
// 共用時會互相搶走；後端起來後五分鐘內要截完。
//
// 用法：node scripts/preview/weave.mjs --server <執行檔> --app <網頁目錄> --out <資料夾> [--views …] [--only team|chat]
import {
  click, enableSemantics, find, loadPlaywright, openApp, options, Report, shoot, sleep, takeInputHere, waitText,
} from './kit.mjs';
import { inTimezone, startWeaveBackend } from './weave-seed.mjs';

const opts = options();
const only = process.argv.includes('--only') ? process.argv[process.argv.indexOf('--only') + 1] : null;
opts.settle = Number(process.env.WEAVE_SETTLE ?? 9000);
const report = new Report(opts.out);
const { chromium } = loadPlaywright();

const browser = await chromium.launch();

/// 新分頁：晚上八點多，深淺照這個畫面（织线預設開啟，不必另外設定）。
const woven = (view, timezoneId) => ({
  newContext: async (settings) => {
    const context = await inTimezone(browser, timezoneId).newContext(settings);
    await context.addInitScript((variant) => {
      const key = 'tap-code.app.prefs.json';
      if (!localStorage.getItem(key)) localStorage.setItem(key, JSON.stringify({ themeVariant: variant }));
    }, view.dark ? 'dark' : 'light');
    // 側欄標題旁是這台機器的主機名稱：圖片會公開，換成虛構的名字
    await context.route('**/api/v1/info', async (route) => {
      const response = await route.fetch();
      await route.fulfill({ response, json: { ...(await response.json()), host: 'studio' } });
    });
    return context;
  },
});

const go = async (page, view, backend, id) => {
  await page.goto(`${backend.url}/#/s/${id}`);
  await sleep(900);
  if (view.dark) await takeInputHere(page, view);
  await sleep(900);
};

async function team(page, view, snap, check) {
  await click(page, view, '流程', { exact: true });
  await click(page, view, '按时间', { exact: true });
  await waitText(page, '正在进行', { timeout: 15000 });
  // 沒有顯示卡的機器第一次織要好幾秒
  await sleep(opts.settle);
  await snap('team-1-cloth');

  const row = await find(page, '用时', { nth: 1, timeout: 5000 }).catch(() => null);
  check('右側的完成項目可以點開', Boolean(row));
  if (row) {
    await click(page, view, '用时', { nth: 1 });
    await sleep(1400);
    await snap('team-2-open');
    await click(page, view, '用时', { nth: 1 });
    await sleep(700);
  }

  await click(page, view, '重播', { exact: true });
  await sleep(6000);
  await snap('team-3-replay');
  check('重播中可以停止', Boolean(await find(page, '停止重播', { timeout: 2000 }).catch(() => null)));
  await click(page, view, '停止重播', { exact: true });
  await sleep(600);

  if (!view.mobile) {
    await click(page, view, '展开布面', { exact: true });
    await sleep(1600);
    await snap('team-4-zoom');
  }
}

async function chat(page, view, snap, check, { backend, sessions }) {
  await go(page, view, backend, sessions['首页改版']);
  await waitText(page, '工作了', { timeout: 15000 });
  await sleep(1500);
  await snap('chat-1-working');
  await go(page, view, backend, sessions['更新隐私说明']);
  await snap('chat-2-idle');
  await go(page, view, backend, sessions['发布读书周刊']);
  await snap('chat-3-waiting');
  await go(page, view, backend, sessions['移动端开发']);
  await snap('chat-4-member');
  if (view.mobile) {
    await click(page, view, '查看会话');
    await sleep(1500);
    const drawer = await find(page, '新会话', { timeout: 3000 }).catch(() => null);
    check('左上角可以打開會話清單', Boolean(drawer && drawer.x > 0 && drawer.x < 390));
    await snap('chat-5-drawer');
  }
}

async function visit(view, seeded) {
  const { backend, leaderId, timezoneId } = seeded;
  const check = (name, ok, detail) => report.check(view, name, ok, detail);
  const snap = (name) => shoot(page, report, view, name);
  let page = null;
  try {
    page = await openApp(woven(view, timezoneId), backend, view, { hash: `#/s/${leaderId}` });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    await enableSemantics(page);
    if (only !== 'chat') await team(page, view, snap, check);
    if (only !== 'team') await chat(page, view, snap, check, seeded);
    check('頁面沒有出錯', errors.length === 0, errors.slice(0, 3).join('；'));
  } catch (error) {
    check('流程', false, String(error?.message ?? error).slice(0, 2000));
    if (page) await snap('error').catch(() => {});
  } finally {
    await page?.context().close().catch(() => {});
  }
}

/// 一種裝置：自己的後端，深淺兩種依序擷取。
async function device(views) {
  if (views.length === 0) return;
  const seeded = await startWeaveBackend({ server: opts.server, app: opts.app, bridge: opts.bridge, keep: opts.keep });
  try {
    for (const view of views) await visit(view, seeded);
  } finally {
    await seeded.backend.stop();
    report.check(views[0].id, '收尾：測試後端與假的 CLI 都已結束', seeded.backend.leftovers().length === 0);
    seeded.backend.cleanup();
  }
}

try {
  const done = await Promise.allSettled([device(opts.views.filter((v) => !v.mobile)), device(opts.views.filter((v) => v.mobile))]);
  for (const { reason } of done) if (reason) report.check('', '執行', false, String(reason?.stack ?? reason).slice(0, 2000));
} finally {
  await browser.close().catch(() => {});
  report.write();
}
process.exitCode = report.failed ? 1 : 0;
