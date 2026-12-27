#!/usr/bin/env node
// 電腦版外框的預覽：一條線圍出會話欄裡正在看的那一列、目前的標籤與正文頁（app/lib/ui/notch_frame.dart）。
// 資料是 weave-seed.mjs 的虛構團隊與會話，全部經真的測試後端；只看電腦版。
//
// 用法：node scripts/preview/notch-frame.mjs --server <執行檔> --app <網頁目錄> --out <資料夾> [--views desktop-light,…]
import {
  click, enableSemantics, loadPlaywright, nodes, normalize, openApp, options, Report, shoot, sleep, takeInputHere,
} from './kit.mjs';
import path from 'node:path';
import { inTimezone, startWeaveBackend } from './weave-seed.mjs';

const opts = options();
const report = new Report(opts.out);
const { chromium } = loadPlaywright();
const browser = await chromium.launch();
const OPEN = ['核对出版社名称', '更新隐私说明', '发布读书周刊', '移动端开发', '首页改版'];

const named = (view, timezoneId) => ({
  newContext: async (settings) => {
    const context = await inTimezone(browser, timezoneId).newContext(settings);
    // 側欄標題旁是這台機器的主機名稱：圖片會公開，換成虛構的名字
    await context.route('**/api/v1/info', async (route) => {
      const response = await route.fetch();
      await route.fulfill({ response, json: { ...(await response.json()), host: 'studio' } });
    });
    return context;
  },
});

async function visit(view, { backend, sessions, leaderId, timezoneId }) {
  const check = (name, ok, detail) => report.check(view, name, ok, detail);
  const snap = (name) => shoot(page, report, view, name);
  let page = null;
  try {
    const known = OPEN.filter((name) => sessions[name]);
    page = await openApp(named(view, timezoneId), backend, view, { hash: `#/s/${sessions[known[0]]}` });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    await enableSemantics(page);
    for (const name of known) {
      await page.goto(`${backend.url}/#/s/${sessions[name]}`);
      await sleep(700);
    }
    await takeInputHere(page, view);
    await sleep(900);
    await snap('1-session');
    if (view.scale) return;

    // 換會話：兩處突出沿著線滑過去（240ms），中途一張、停住一張。
    const places = (name) => nodes(page).then((list) => list.filter((node) => node.role === 'button' && normalize(node.label).includes(name)));
    const row = (await places(known[1])).find((node) => node.x < 272);
    await page.mouse.click(row.x, row.y);
    // 滑動中途：shoot 會先等畫面停住，這一張直接截。
    await page.waitForTimeout(90);
    await page.screenshot({ path: path.join(report.dir, `2-sliding-${view.id}.png`) });
    await sleep(900);
    await snap('3-switched');

    // 按住記號往下滑：正文頁換成指標那一列的會話，網址不變；按 Esc 回到原來的，放開才打開。
    // 從團隊成員那一列（往內縮排）與一般會話那一列各試一次。
    const lines = (await places('')).filter((node) => node.x < 272 && known.some((name) => normalize(node.label).includes(name)));
    lines.sort((a, b) => a.y - b.y);
    const [from, second, to] = [lines[0], lines[1], lines.at(-1)];
    const before = page.url();
    const slide = async (start = from) => {
      await page.mouse.move(20, start.y);
      await page.mouse.down();
      await page.mouse.move(24, to.y, { steps: 12 });
      await sleep(400);
    };
    const covered = async () => (await nodes(page)).some((node) => normalize(node.label).includes('松开打开'));
    await slide();
    await snap('10-browse');
    check('翻看時正文頁換成那一列的會話、網址不變', (await covered()) && page.url() === before, page.url());
    await page.keyboard.press('Escape');
    await sleep(200);
    await page.mouse.up();
    await sleep(300);
    check('按 Esc 回到原來的會話', !(await covered()) && page.url() === before, page.url());
    await slide(second);
    await page.mouse.up();
    await sleep(900);
    check('放開就打開那一列', !(await covered()) && page.url() !== before, page.url());
    await page.goto(before);
    await sleep(700);

    // 拖動標籤：目前的標籤帶著突出一起移動。
    const top = (await places(known[1])).find((node) => node.y < 50);
    check('標籤列有這個會話', Boolean(top));
    if (top) {
      await page.mouse.move(top.x, top.y);
      await page.mouse.down();
      await page.mouse.move(top.x + 60, top.y, { steps: 6 });
      await snap('4-dragging');
      await page.mouse.up();
      await sleep(500);
    }

    // 打開總覽：線先收起、頁面再縮成卡片；收起時頁面回到原位，線才出現。中途各截兩張，直接截、不等停住。
    const midway = async (name, wait) => {
      await page.waitForTimeout(wait);
      await page.screenshot({ path: path.join(report.dir, `${name}-${view.id}.png`) });
    };
    const overview = async () => (await nodes(page)).some((node) => normalize(node.label + node.placeholder).includes('筛选标签页'));
    await page.keyboard.press('Control+e');
    await midway('11-opening-a', 60);
    await midway('11-opening-b', 60);
    await sleep(900);
    await snap('12-overview');
    check('按 Ctrl+E 打開總覽', await overview());
    await page.keyboard.press('Escape');
    await midway('13-closing-a', 80);
    await midway('13-closing-b', 80);
    await sleep(700);
    await snap('14-closed');
    check('按 Esc 收起總覽、會話不變', !(await overview()) && page.url() === before, page.url());

    await page.keyboard.press('Control+b');
    await sleep(700);
    await snap('5-rail');
    await page.keyboard.press('Control+b');
    await sleep(500);

    await page.goto(`${backend.url}/#/s/${leaderId}`);
    await sleep(1500);
    await snap('6-team');

    await click(page, view, '新会话', { role: 'button', exact: true });
    await sleep(1200);
    await snap('7-draft');

    // 窄視窗：標籤一起縮小；會話欄捲動時突出跟著列走。
    await page.setViewportSize({ width: 900, height: 560 });
    await page.goto(`${backend.url}/#/s/${sessions[known.at(-1)]}`);
    await sleep(1200);
    await snap('8-narrow');
    await page.mouse.move(130, 360);
    await page.mouse.wheel(0, 90);
    await sleep(500);
    await snap('9-scrolled');
    check('頁面沒有出錯', errors.length === 0, errors.slice(0, 3).join('；'));
  } catch (error) {
    check('流程', false, String(error?.message ?? error).slice(0, 2000));
    if (page) await snap('error').catch(() => {});
  } finally {
    await page?.context().close().catch(() => {});
  }
}

try {
  const seeded = await startWeaveBackend({ server: opts.server, app: opts.app, bridge: opts.bridge, keep: opts.keep });
  try {
    const desks = opts.views.filter((item) => !item.mobile);
    for (const view of desks) await visit(view, seeded);
    // 1.25、1.5 倍的螢幕：線要對齊實體像素、不發虛。
    for (const scale of [1.25, 1.5]) await visit({ ...desks[0], id: `${desks[0].id}-${scale * 100}`, scale }, seeded);
  } finally {
    await seeded.backend.stop();
    report.check('', '收尾：測試後端與假的 CLI 都已結束', seeded.backend.leftovers().length === 0);
    seeded.backend.cleanup();
  }
} catch (error) {
  report.check('', '執行', false, String(error?.stack ?? error).slice(0, 2000));
} finally {
  await browser.close().catch(() => {});
  report.write();
}
process.exitCode = report.failed ? 1 : 0;
