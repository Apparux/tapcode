#!/usr/bin/env node
// 對話與檔案預覽中表格操作的預覽（示範內容皆為合成），每一項都用真的滑鼠或觸控操作：
// 1. 電腦：平常沒有操作；滑鼠移入時右上外側出現工具列、版面不動；點擊表頭排序；圖表在原位置換掉表格；複製；整頁對話框。
//    右上方有上一段文字、或表格頂端捲出畫面時，工具列改排在右側。
// 2. 手機：不浮按鈕；短按開整頁（排序、圖表、複製）；左右滑動與連結不觸發。
// 3. 四列的小表格與純文字的長表格：前者沒有操作，後者沒有圖表。
// 4. 檔案預覽的表格有同樣的操作。
// --shots-only 只截圖、不檢查（改前的網頁版沒有這些操作，以 --app 指向它可截平常的畫面作對照）。
import { appendFileSync, existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { click, find, nodes, normalize, openFresh, run, sleep, until, waitText } from './kit.mjs';

const LATENCY = `| 接口 | 请求数 | 平均耗时 | 错误率 | 说明 |
| --- | ---: | ---: | ---: | --- |
| \`/api/orders\` | 128,400 | 86 ms | 0.42% | 订单列表与筛选 |
| \`/api/search\` | 96,250 | 214 ms | 1.35% | 全文搜索，结果最多 50 条 |
| \`/api/login\` | 41,870 | 63 ms | 0.18% | 登录与续期 |
| \`/api/upload\` | 8,312 | 1,240 ms | 2.71% | 附件上传，单个不超过 20 MB |
| \`/api/export\` | 1,096 | 3,580 ms | 0.94% | 导出为 CSV |
| \`/api/health\` | 86,400 | 4 ms | 0% | 健康检查 |
| \`/api/notify\` | 27,730 | 118 ms | 0.63% | [发送记录](https://example.com/notify) |`;
const MONTHS = `| 月份 | 访问次数 | 下载次数 | 留存率 |
| --- | ---: | ---: | ---: |
| 一月 | 12,480 | 3,215 | 62.4% |
| 二月 | 15,902 | 4,108 | 64.1% |
| 三月 | 14,377 | 4,966 | 63.2% |
| 四月 | 18,945 | 5,730 | 66.8% |
| 五月 | 21,310 | 6,482 | 67.9% |
| 六月 | 20,118 | 7,015 | 69.3% |
| 合计 | 103,132 | 31,516 | 65.6% |`;
const SMALL = `| 页面 | 次数 |
| --- | ---: |
| 登录页 | 120 |
| 设置页 | 86 |
| 帮助页 | 41 |
| 关于页 | 12 |`;
const WORDS = `| 组件 | 状态 | 备注 |
| --- | --- | --- |
| 编辑器 | 已完成 | 粗体与标题 |
| 搜索框 | 进行中 | 联想词 |
| 通知 | 未开始 | — |
| 日历 | 已完成 | 月视图 |
| 导出 | 进行中 | 先做 CSV |`;
const ABOVE =
  '这一段文字刻意写得较长，用来占满表格上方的位置：工具栏默认出现在表格右上角的外侧，若那里已有上一段的文字，就改放在表格的右侧，不遮住任何一个字，也不推动下面的内容。';

const ITEMS = [
  { id: '1-接口', lead: '最近一小时各接口的表现如下。', text: LATENCY },
  { id: '2-月份', lead: '上半年的数据如下。', text: MONTHS },
  { id: '3-小表格', lead: '四个页面的次数如下。', text: `${SMALL}\n\n各组件的进度：\n\n${WORDS}` },
  { id: '4-上方有字', lead: ABOVE, text: LATENCY },
];
const SHOTS_ONLY = process.argv.includes('--shots-only');
process.argv = process.argv.filter((arg) => arg !== '--shots-only');

/// 在假 Claude 的對話紀錄尾端接上一則回覆；還沒有回覆的紀錄時傳回 false。
function append(claudeDir, agentSessionId, cwd, text) {
  const projects = path.join(claudeDir, 'projects');
  const file = readdirSync(projects)
    .map((name) => path.join(projects, name, `${agentSessionId}.jsonl`))
    .find((name) => existsSync(name));
  if (!file || !readFileSync(file, 'utf8').includes('turn_duration')) return false;
  const line = {
    parentUuid: null,
    isSidechain: false,
    cwd,
    sessionId: agentSessionId,
    uuid: `demo-${agentSessionId}`,
    timestamp: new Date().toISOString(),
    type: 'assistant',
    message: { role: 'assistant', model: 'claude-opus-5-5', id: 'demo', stop_reason: 'end_turn', content: [{ type: 'text', text }] },
  };
  appendFileSync(file, `${JSON.stringify(line)}\n`);
  return true;
}

/// 觸控水平拖動。
async function swipe(page, x0, x1, y) {
  const cdp = await page.context().newCDPSession(page);
  const point = (x) => [{ x: Math.round(x), y: Math.round(y), id: 1 }];
  try {
    await cdp.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: point(x0) });
    for (let i = 1; i <= 16; i++) {
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: point(x0 + ((x1 - x0) * i) / 16) });
      await sleep(16);
    }
    await sleep(120);
    await cdp.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
  } finally {
    await cdp.detach();
  }
  await sleep(600);
}

/// 滑鼠分幾步移過去（一步跳過去時網頁收不到懸停）。
async function hover(page, x, y) {
  await page.mouse.move(x, y, { steps: 6 });
  await page.mouse.move(x + 2, y + 1, { steps: 2 });
  await sleep(450);
}

const count = async (page, label) => (await nodes(page)).filter((n) => n.leaf && normalize(n.label) === normalize(label)).length;
const table = (page, rows, columns) =>
  find(page, (node) => normalize(node.label).startsWith(normalize(`表格，${rows} 行 ${columns} 列`)), { timeout: 5000 });
/// 表頭那一格（按鈕，名稱是欄名）。
const header = (page, name) => find(page, (node) => node.role === 'button' && normalize(node.label).startsWith(normalize(name)));

/// 一欄由上往下的字。行內程式碼的兩端有看不見的字元（U+2060）。
async function column(page, texts) {
  const list = (await nodes(page)).filter((n) => n.leaf);
  return texts
    .map((text) => ({ text, node: list.find((n) => normalize(n.label.replaceAll('\u2060', '')) === normalize(text)) }))
    .filter((each) => each.node)
    .sort((a, b) => a.node.y - b.node.y)
    .map((each) => each.text);
}
const same = (a, b) => a.length === b.length && a.every((each, i) => each === b[i]);

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  writeFileSync(path.join(backend.dirs.project, 'tables.md'), `# 数据\n\n${ITEMS[0].lead}\n\n${LATENCY}\n\n结尾的一段。\n`);
  // 逐一開啟：同一個目錄同時開好幾個時，後端可能把會話對到別人的紀錄。
  for (const item of ITEMS) {
    const session = await backend.startSession({ agent: 'claude' });
    await backend.api('POST', `/sessions/${session.id}/queue`, { text: '列出示例' });
    await until('假 Claude 已回覆並寫出對話紀錄', async () => {
      const row = await backend.live(session.id);
      if (row?.cli?.state !== 'idle' || !row.agentSessionId) return false;
      return append(backend.dirs.claude, row.agentSessionId, backend.dirs.project, `${item.lead}\n\n${item.text}\n\n以上是全部结果。`);
    });
    item.session = session.id;
  }

  await eachView(async ({ page, view, shoot, check }) => {
    await page.context().grantPermissions(['clipboard-read', 'clipboard-write']).catch(() => {});
    const clipboard = () => page.evaluate(() => navigator.clipboard.readText()).catch(() => '');
    const open = async (item) => {
      if (!view.mobile) await page.mouse.move(5, 5);
      await openFresh(page, backend, view, `#/s/${item.session}`);
      if (!view.mobile) {
        const chat = await find(page, '对话', { role: 'button', exact: true, timeout: 3000 }).catch(() => null);
        if (chat) await click(page, view, '对话', { role: 'button', exact: true });
        await page.mouse.move(5, 5);
      }
      await waitText(page, item.lead);
      await waitText(page, '以上是全部结果。');
      await sleep(600);
    };

    const paths = ['/api/orders', '/api/search', '/api/login', '/api/upload', '/api/export', '/api/health', '/api/notify'];
    const slowest = ['/api/export', '/api/upload', '/api/search', '/api/notify', '/api/orders', '/api/login', '/api/health'];

    if (SHOTS_ONLY) {
      for (const item of ITEMS) {
        await open(item);
        await shoot(`${item.id}-平常`);
      }
      return;
    }

    if (!view.mobile) {
      // ---- 電腦：接口 ----
      await open(ITEMS[0]);
      await shoot('1-接口-平常');
      const box = await table(page, 7, 5);
      const tail = (await find(page, '以上是全部结果。')).y;
      check('电脑：平常没有工具栏', (await count(page, '查看图表')) === 0);
      await hover(page, box.x, box.y);
      await shoot('1-接口-移入');
      const chart = await find(page, '查看图表');
      check('电脑：移入后工具栏在表格上方，不盖住表格', chart.bottom <= box.top + 1, `${chart.bottom} <= ${box.top}`);
      check('电脑：工具栏靠表格右侧', (await find(page, '整页查看表格')).right <= box.right + 4);
      check('电脑：移入后下方内容不移动', (await find(page, '以上是全部结果。')).y === tail);
      await hover(page, box.x, box.bottom + 90);
      check('电脑：移出后工具栏收起', (await count(page, '查看图表')) === 0);

      // 排序：升序、降序、还原。
      await hover(page, box.x, box.y);
      const latency = await header(page, '平均耗时');
      const press = async () => {
        await page.mouse.click(latency.x, latency.y);
        await sleep(500);
      };
      await press();
      check('电脑：第一次点击为升序', same(await column(page, paths), [...slowest].reverse()), (await column(page, paths)).join(' '));
      await press();
      check('电脑：第二次点击为降序', same(await column(page, paths), slowest), (await column(page, paths)).join(' '));
      await hover(page, box.x, box.y);
      await shoot('1-接口-排序后');
      check('电脑：排序后表格高度与位置不变', Math.abs((await table(page, 7, 5)).bottom - box.bottom) < 1);

      // 排序後複製 CSV。
      await click(page, view, '复制表格', { role: 'button' });
      await sleep(400);
      await shoot('1-接口-复制菜单');
      const entry = await find(page, '复制为 CSV');
      check('电脑：复制菜单往上展开，不遮住表格', entry.bottom <= box.top + 1, `${entry.bottom} <= ${box.top}`);
      await click(page, view, '复制为 CSV');
      await sleep(500);
      const csv = await clipboard();
      check(
        '电脑：CSV 照目前的顺序，含千分位的格子加引号',
        csv.startsWith('接口,请求数,平均耗时,错误率,说明') && csv.split(/\r?\n/)[1] === '/api/export,"1,096","3,580 ms",0.94%,导出为 CSV',
        csv.slice(0, 120),
      );
      await press();
      check('电脑：第三次点击还原', same(await column(page, paths), paths), (await column(page, paths)).join(' '));
      await hover(page, box.x, box.y);
      await click(page, view, '复制表格', { role: 'button' });
      await click(page, view, '复制为 Markdown');
      await sleep(500);
      check('电脑：未排序时复制的 Markdown 是原文', (await clipboard()).trim() === LATENCY, (await clipboard()).slice(0, 120));

      // 鍵盤：Tab 移到表格時工具列出現。
      await hover(page, box.x, box.bottom + 90);
      let byKey = false;
      for (let i = 0; i < 60 && !byKey; i++) {
        await page.keyboard.press('Tab');
        await sleep(60);
        byKey = (await count(page, '查看图表')) > 0;
      }
      check('电脑：键盘移到表格时工具栏出现', byKey);
      if (byKey) await shoot('1-接口-键盘');

      // 整頁。
      await open(ITEMS[0]);
      const again = await table(page, 7, 5);
      await hover(page, again.x, again.y);
      await click(page, view, '整页查看表格', { role: 'button' });
      await sleep(600);
      await shoot('1-接口-整页');
      await click(page, view, '长条图');
      await sleep(600);
      await shoot('1-接口-整页图表');
      await page.keyboard.press('Escape');
      await sleep(600);
      await shoot('1-接口-整页关闭后');

      // ---- 電腦：月份 ----
      await open(ITEMS[1]);
      const months = await table(page, 7, 4);
      await hover(page, months.x, months.y);
      await click(page, view, '查看图表', { role: 'button' });
      await page.mouse.move(5, 5);
      await sleep(700);
      await shoot('2-月份-折线图');
      await click(page, view, '数据列 下载次数');
      await sleep(500);
      await shoot('2-月份-两列折线图');
      const plot = await find(page, '图表', { exact: true }).catch(() => null);
      if (plot) {
        await hover(page, plot.x, plot.y);
        await shoot('2-月份-折线图移入');
      }
      await page.mouse.move(5, 5);
      await click(page, view, '长条图');
      await sleep(500);
      await shoot('2-月份-两列长条图');
      await click(page, view, '数据列 留存率');
      await click(page, view, '折线图');
      await sleep(500);
      await shoot('2-月份-单位不同的两列');
      await click(page, view, '表格', { exact: true });
      await sleep(500);
      check('电脑：可换回表格', (await count(page, '折线图')) === 0);

      // ---- 電腦：小表格與純文字 ----
      await open(ITEMS[2]);
      await shoot('3-小表格-平常');
      const small = await find(page, '登录页', { exact: true });
      await hover(page, small.x, small.y);
      check('电脑：四行的表格没有操作', (await count(page, '整页查看表格')) === 0 && (await count(page, '复制表格')) === 0);
      const words = await table(page, 5, 3);
      await hover(page, words.x, words.y);
      await shoot('3-纯文字-移入');
      check('电脑：纯文字表格只有复制与整页', (await count(page, '查看图表')) === 0 && (await count(page, '整页查看表格')) === 1);

      // ---- 電腦：上方有字、頂端捲出畫面 ----
      await open(ITEMS[3]);
      const crowded = await table(page, 7, 5);
      await hover(page, crowded.x, crowded.y);
      await shoot('4-上方有字-移入');
      const tools = await find(page, '整页查看表格');
      check('电脑：上方有文字时工具栏改放右侧', tools.top >= crowded.top - 2, `${tools.top} >= ${crowded.top}`);

      // ---- 電腦：檔案預覽 ----
      const label = '展开右侧栏（详情、改动、文件、Git、终端）';
      const collapsed = await find(page, label, { role: 'button', timeout: 2500 }).catch(() => null);
      if (collapsed) await click(page, view, label, { role: 'button' });
      await click(page, view, '文件');
      await waitText(page, '搜索文件');
      await click(page, view, 'tables.md');
      await waitText(page, '结尾的一段。');
      await sleep(800);
      const tables = (await nodes(page)).filter((n) => normalize(n.label).startsWith(normalize('表格，7 行 5 列')));
      const file = tables.sort((a, b) => b.x - a.x)[0];
      await hover(page, Math.min(file.x, view.width - 60), file.top + 60);
      await shoot('5-文件预览-移入');
      check('电脑：文件预览中的表格有相同的操作', (await count(page, '整页查看表格')) === 1);
      return;
    }

    // ---- 手機 ----
    await open(ITEMS[0]);
    await shoot('1-接口-平常');
    const box = await table(page, 7, 5);
    check('手机：不显示浮动按钮', (await count(page, '整页查看表格')) === 0 && (await count(page, '复制表格')) === 0);
    const y = box.top + 70;
    const look = () => page.screenshot({ clip: { x: 0, y: y - 40, width: view.width, height: 90 } });
    const start = await look();
    await swipe(page, 320, 120, y);
    check('手机：左右滑动只卷动表格', !start.equals(await look()) && (await count(page, '显示方式')) === 0);
    await swipe(page, 60, 340, y);
    await page.touchscreen.tap(120, y);
    await sleep(900);
    // 整頁的標題是 <h2>，不在 kit 的節點清單裡；等「长条图」那一段。
    await find(page, '长条图');
    await shoot('1-接口-整页表格');
    const latency = await header(page, '平均耗时').catch(() => null);
    if (latency) {
      await page.touchscreen.tap(Math.min(latency.x, view.width - 20), latency.y);
      await sleep(400);
      await page.touchscreen.tap(Math.min(latency.x, view.width - 20), latency.y);
      await sleep(500);
    }
    check('手机：整页中点击表头排序', same(await column(page, paths), slowest), (await column(page, paths)).join(' '));
    await shoot('1-接口-整页排序后');
    const segment = await find(page, '长条图');
    await page.touchscreen.tap(segment.x, segment.y);
    await sleep(700);
    await shoot('1-接口-整页图表');
    const copy = await find(page, '复制表格');
    await page.touchscreen.tap(copy.x, copy.y);
    await sleep(500);
    await shoot('1-接口-整页复制菜单');
    const entry = await find(page, '复制为 CSV');
    await page.touchscreen.tap(entry.x, entry.y);
    await sleep(500);
    check('手机：复制 CSV', (await clipboard()).startsWith('接口,请求数'), (await clipboard()).slice(0, 80));
    const back = await find(page, '返回', { role: 'button', exact: true });
    await page.touchscreen.tap(back.x, back.y);
    await sleep(900);
    await shoot('1-接口-返回后');
    check('手机：返回后对话中的表格保持原顺序', same(await column(page, paths), paths), (await column(page, paths)).join(' '));

    await open(ITEMS[1]);
    await shoot('2-月份-平常');
    const months = await table(page, 7, 4);
    await page.touchscreen.tap(months.x, months.y);
    await sleep(900);
    const line = await find(page, '折线图');
    await page.touchscreen.tap(line.x, line.y);
    await sleep(500);
    const second = await find(page, '数据列 下载次数');
    await page.touchscreen.tap(second.x, second.y);
    await sleep(600);
    await shoot('2-月份-整页折线图');

    await open(ITEMS[2]);
    await shoot('3-小表格-平常');
    const small = await find(page, '登录页', { exact: true });
    await page.touchscreen.tap(small.x, small.y);
    await sleep(700);
    check('手机：短按四行的表格不打开整页', (await count(page, '复制表格')) === 0 && (await count(page, '返回')) === 0);
    const words = await table(page, 5, 3);
    await page.touchscreen.tap(words.x, words.y);
    await sleep(900);
    await shoot('3-纯文字-整页');
    check('手机：纯文字表格的整页没有图表', (await count(page, '长条图')) === 0);

    // 檔案預覽：短按同樣打開整頁。
    await open(ITEMS[2]);
    await click(page, view, '打开右侧栏（详情、改动、文件、Git、终端）', { role: 'button' });
    await click(page, view, '文件');
    await waitText(page, '搜索文件');
    await click(page, view, 'tables.md');
    await waitText(page, '结尾的一段。');
    await sleep(800);
    const file = await table(page, 7, 5);
    await page.touchscreen.tap(120, file.top + 70);
    await sleep(900);
    await shoot('5-文件预览-整页');
    check('手机：文件预览中短按表格打开整页', (await count(page, '长条图')) === 1);
  });
});
