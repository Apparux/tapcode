#!/usr/bin/env node
// 額度數字不來回跳：兩個 Claude 會話輪流重畫狀態列（一個一直帶著重置前的數字），連續取樣約 30 秒。
// 狀態列經真的 `tap-code-server statusline <會話>` 寫入，跟 CLI 重畫時一樣。電腦與手機同時開著帶舊數字的那個會話。
// 1. 額度手動重置：5 小時的重設時間不變，本週的連重設時間一起換。
// 2. 取樣期間狀態列的百分比、打開的「整体状况」小框與 GET /quota 都不得回到重置前。
// 3. 重新啟動測試後端之後，帶舊數字的會話再重畫，也不得回到重置前。
import { execFileSync } from 'node:child_process';
import { click, nodes, openApp, run, shoot, sleep, startBackend, until } from './kit.mjs';

const SAMPLE_MS = 30000;
const FIVE = '5 小时窗口 已用 ';

await run(async ({ backend, browser, report, opts }) => {
  const [fresh, stale] = [
    await backend.startSession({ agent: 'claude' }),
    await backend.startSession({ agent: 'claude' }),
  ];
  const start = Math.floor(Date.now() / 1000);
  const windows = { five: start + 3 * 3600, week: start + 3 * 86400, nextWeek: start + 7 * 86400 };
  const paint = (session, five, week, weekResets = windows.week) =>
    execFileSync(opts.server, ['--data-dir', backend.dirs.data, 'statusline', session.id], {
      input: JSON.stringify({
        model: { id: 'claude-opus-4-6', display_name: 'Opus 4.6' },
        rate_limits: {
          five_hour: { used_percentage: five, resets_at: windows.five },
          seven_day: { used_percentage: week, resets_at: weekResets },
        },
      }),
      env: { PATH: '/usr/bin:/bin', HOME: backend.dirs.home, CLAUDE_CONFIG_DIR: backend.dirs.claude },
      cwd: backend.dirs.project,
      stdio: ['pipe', 'ignore', 'ignore'],
    });
  const paintFresh = () => paint(fresh, 3, 1, windows.nextWeek);
  const paintStale = () => paint(stale, 97, 88);
  const read = async (source) =>
    Object.fromEntries((await source.api('GET', '/quota')).windows.map((item) => [item.kind, item.usedPercent]));

  paint(fresh, 100, 90);
  paintStale();
  await until('重置前的數字', async () => (await read(backend)).five_hour === 100);

  const pages = await Promise.all(
    opts.views.map(async (view) => ({
      view,
      page: await openApp(browser, backend, view, { hash: `#/s/${stale.id}`, takeInput: false }),
      seen: new Set(),
      panel: new Set(),
    })),
  );
  const ring = async (page) => {
    const label = (await nodes(page)).find((node) => node.label.startsWith('整体状况') && /已用|%/.test(node.label))?.label;
    return label ?? '';
  };
  for (const { view, page } of pages) {
    const label = await until('狀態列顯示重置前的 100%', async () => ((await ring(page)).includes('100%') ? ring(page) : null));
    report.check(view, '重置前：狀態列', true, label);
  }

  paintFresh();
  for (const { view, page } of pages) {
    const label = await until('狀態列顯示重置後的 3%', async () => (/\b3%/.test(await ring(page)) ? ring(page) : null));
    report.check(view, '重置後：狀態列', !/100%|97%|88%|90%/.test(label), label);
    await click(page, view, /^整体状况/, { role: 'button' });
  }

  const server = new Set();
  const until30 = Date.now() + SAMPLE_MS;
  let count = 0;
  for (let i = 0; Date.now() < until30; i++) {
    // 每秒重畫一次，兩個會話輪流；帶舊數字的那一個多畫一次。
    if (i % 4 === 0) (i % 12 === 0 ? paintFresh : paintStale)();
    const quota = await read(backend);
    server.add(`${quota.five_hour}/${quota.seven_day}`);
    for (const item of pages) {
      const list = await nodes(item.page);
      item.seen.add((await ring(item.page)).match(/\d+%/g)?.join('/') ?? '');
      item.panel.add(list.find((node) => node.label.startsWith(FIVE))?.label ?? '');
    }
    count++;
    await sleep(250);
  }
  report.check('', `執行內核：取樣 ${count} 次`, server.size === 1 && server.has('3/1'), [...server].join('、'));
  for (const { view, page, seen, panel } of pages) {
    const old = /(100|97|90|88)%/;
    report.check(view, `狀態列：取樣 ${count} 次不回到重置前`, ![...seen].some((text) => old.test(text)) && [...seen].some(Boolean), [...seen].join('、'));
    report.check(view, `小框：取樣 ${count} 次不回到重置前`, panel.size === 1 && panel.has(`${FIVE}3%`), [...panel].join('、'));
    await shoot(page, report, view, 'quota-steady');
    await page.context().close();
  }

  await backend.stop();
  const again = await startBackend({ server: opts.server, app: opts.app, root: backend.root });
  const after = new Set();
  await until('重新啟動後讀到額度', async () => (await read(again)).five_hour !== undefined);
  for (let i = 0; i < 12; i++) {
    if (i % 3 === 0) paintStale();
    const quota = await read(again);
    after.add(`${quota.five_hour}/${quota.seven_day}`);
    await sleep(500);
  }
  report.check('', '重新啟動後帶舊數字的會話重畫', after.size === 1 && after.has('3/1'), [...after].join('、'));
  await again.stop();
});
