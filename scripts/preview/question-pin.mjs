#!/usr/bin/env node
// 對話頁「問的那句停在頁頂」與「右緣縮影」預覽：接真的測試後端與假的 Claude Code，照它的紀錄格式寫一段二十四輪的合成對話
// （週報那類有標題、清單、表格、程式碼的長回覆），截捲動中、被下一句推走、點了回到開頭、拖動縮影、提問清單、手機捲動，
// 並逐格量推走時的位置（`push/` 是同一段的逐格截圖）。
//
// 用法：node scripts/preview/question-pin.mjs --server <執行檔> --app <網頁目錄> --out <資料夾> [--views …]
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, find, nodes, run, sleep, takeInputHere, until } from './kit.mjs';

const ASKS = [
  '把这一周的提交整理成一份周报，按功能分组，最后列出下周要跟进的事项',
  '首页的加载时间为什么比上周慢',
  '先看一下图片是不是没有压缩，再确认字体文件有没有重复下载',
  '好的，就按这个方案改',
  '为什么列表滚动到底部时会闪一下？我在平板上每次都能看到，手机上偶尔出现，帮我找出原因，并说明有哪几种改法、各自的影响范围是什么',
  '测试跑完了吗',
];

/// 一輪的回覆：長短與內容照輪次變化，每一次產生的都一樣。
function answer(turn) {
  const topics = ['图片体积', '接口合并', '字体加载', '列表重排', '缓存命中', '首屏脚本'];
  const topic = topics[turn % topics.length];
  const blocks = [`先说结论：主要是**${topic}**造成的，改动集中在两个文件里，其余部分不受影响。`];
  for (let p = 0; p < 3 + (turn % 4) * 2; p++) {
    blocks.push(
      `## ${['原因', '改动', '验证', '影响', '后续', '备注'][p % 6]}`,
      `第 ${p + 1} 处在 \`src/pages/home.ts\`：${'进入页面时会重复计算一次布局，数据量大的时候比较明显。'.repeat(1 + ((turn + p) % 3))}`,
      ['- 首屏请求从 14 个减少到 6 个', '- 图片改为按需加载，列表外的不再下载', '- 滚动时不再重新计算整个列表的高度'].slice(0, 1 + (p % 3)).join('\n'),
    );
    if ((turn + p) % 5 === 1) blocks.push('| 项目 | 之前 | 之后 |\n|---|---|---|\n| 首屏 | 2.4 秒 | 1.1 秒 |\n| 图片 | 3.2 MB | 0.9 MB |');
    if ((turn + p) % 4 === 2) blocks.push('```ts\nconst rows = visible(items, view);\nfor (const row of rows) {\n  render(row);\n}\n```');
  }
  blocks.push('需要的话我接着处理下一项。');
  return blocks.join('\n\n');
}

export function writeConversation(file, { session, cwd, turns, minutes = 7 }) {
  let parent = null;
  const start = Date.now() - turns * minutes * 60_000;
  const lines = [];
  const usage = { input_tokens: 1200, output_tokens: 300, cache_read_input_tokens: 24000 };
  const entry = (at, fields) => {
    const uuid = randomUUID();
    lines.push(JSON.stringify({ parentUuid: parent, isSidechain: false, cwd, sessionId: session, uuid, timestamp: new Date(at).toISOString(), ...fields }));
    parent = uuid;
  };
  const assistant = (at, content, stop) =>
    entry(at, { type: 'assistant', message: { role: 'assistant', model: 'claude-opus-5-5', id: `msg_${randomUUID().slice(0, 12)}`, stop_reason: stop, content: [content], usage } });
  for (let turn = 0; turn < turns; turn++) {
    const at = start + turn * minutes * 60_000;
    entry(at, { type: 'user', message: { role: 'user', content: ASKS[turn % ASKS.length] } });
    const id = `t${turn}`;
    assistant(at + 5000, { type: 'tool_use', id, name: 'Bash', input: { command: 'npm test', description: '运行测试' } }, 'tool_use');
    entry(at + 40_000, { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: '24 passed' }] } });
    assistant(at + 60_000, { type: 'text', text: answer(turn) }, 'end_turn');
    entry(at + 61_000, { type: 'system', subtype: 'turn_duration', durationMs: 61_000, messageCount: 2 });
  }
  fs.appendFileSync(file, `${lines.join('\n')}\n`);
}

/// 停著的那一句（只有它有這個名稱）；沒有停著時是 null。
const PIN = '回到这一轮的开头';
const pinned = async (page) => (await nodes(page)).find((node) => node.label === PIN) ?? null;

await run(async ({ backend, eachView, report }) => {
  const session = await backend.startSession();
  await backend.api('PATCH', `/sessions/${session.id}`, { title: '周报与首页性能' }).catch(() => {});
  const live = (await backend.api('GET', '/sessions')).find((item) => item.id === session.id);
  const projects = path.join(backend.dirs.claude, 'projects');
  const file = await until('假的 Claude Code 的紀錄', () =>
    fs.existsSync(projects)
      ? fs.readdirSync(projects).flatMap((dir) => fs.readdirSync(path.join(projects, dir)).map((name) => path.join(projects, dir, name)))
          .find((name) => name.endsWith(`${live.agentSessionId ?? ''}.jsonl`)) ?? path.join(projects, fs.readdirSync(projects)[0] ?? '', `${live.agentSessionId}.jsonl`)
      : null);
  writeConversation(file, { session: live.agentSessionId, cwd: backend.dirs.project, turns: 24 });

  await eachView(async ({ page, view, shoot, check }) => {
    await page.goto(`${backend.url}/#/s/${session.id}`);
    await sleep(1500);
    await enableSemantics(page);
    await takeInputHere(page, view).catch(() => {});
    await until('最後一輪停在頁頂', () => pinned(page), 20000);
    const middle = view.mobile ? { x: 180, y: 420 } : { x: 700, y: 420 };
    const wheel = async (dy) => {
      await page.mouse.move(middle.x, middle.y);
      await page.mouse.wheel(0, dy);
    };
    await shoot('01-bottom');

    // 捲動中。
    await wheel(-900);
    await sleep(120);
    await wheel(-300);
    await page.waitForTimeout(60);
    await page.screenshot({ path: path.join(report.dir, `02-scrolling-${view.id}.png`) });
    await sleep(500);

    // 推走：往上捲到停著的那一句開始動，再一點一點捲，逐格記位置。
    const rest = (await pinned(page))?.bottom;
    let box = null;
    for (let i = 0; i < 400; i++) {
      await wheel(-24);
      await sleep(40);
      box = await pinned(page);
      if (!box || box.bottom < rest - 1) break;
    }
    // 這一句回到原位之後還要再捲一段，前一輪的那一句才從頁頂上面露出來：露出來才開始記，否則量到的全是空的。
    for (let i = 0; i < 60 && !(await pinned(page)); i++) {
      await wheel(-6);
      await sleep(60);
    }
    const steps = [];
    const dir = path.join(report.dir, 'push');
    fs.mkdirSync(dir, { recursive: true });
    const clip = view.mobile ? { x: 0, y: 40, width: 390, height: 220 } : { x: 272, y: 40, width: 1008, height: 220 };
    for (let i = 0; i < 18; i++) {
      await wheel(-6);
      await sleep(90);
      steps.push((await pinned(page))?.bottom ?? null);
      await page.screenshot({ path: path.join(dir, `${view.id}-${String(i).padStart(2, '0')}.png`), clip });
      if (i === 6) await shoot('03-push');
    }
    // 往上捲時，前一輪的那一句從頁頂上面跟著下來，到定位就停：每一格最多動捲的那麼多，方向一致。
    const seen = steps.filter((y) => y !== null);
    const moves = seen.slice(1).map((y, i) => y - seen[i]);
    check('推走時逐格連續', seen.length >= 10 && moves.every((move) => move >= -0.6 && move <= 7), JSON.stringify(steps));

    // 往下讀一點，點停著的那一句回到這一輪的開頭。
    await wheel(700);
    await sleep(500);
    const at = await pinned(page);
    check('讀到一輪的中間時那一句停著', Boolean(at));
    if (at) {
      if (view.mobile) await page.touchscreen.tap(at.x, at.y);
      else await page.mouse.click(at.right - 40, at.y);
      await sleep(700);
      await shoot('04-back-to-start');
    }

    // 縮影。
    const size = page.viewportSize();
    if (!view.mobile) {
      await page.mouse.move(size.width - 14, 330);
      await sleep(400);
      await shoot('05-minimap-hover');
      await page.mouse.down();
      for (let y = 330; y >= 240; y -= 6) {
        await page.mouse.move(size.width - 14, y);
        await sleep(30);
      }
      await shoot('06-minimap-drag');
      await page.mouse.up();
      await sleep(300);
      await click(page, view, '提问清单', { exact: true });
      await sleep(500);
      const row = await find(page, '首页的加载时间', { nth: 1, timeout: 3000 }).catch(() => null);
      if (row) await page.mouse.move(row.left + 40, row.y);
      await sleep(400);
      await shoot('07-question-list');
      await page.mouse.move(middle.x, middle.y);
      await sleep(500);
    } else {
      // 手機：用觸控捲（縮影只在捲動時出現），再按住縮影拖動。
      const touch = await page.context().newCDPSession(page);
      const send = (type, x, y) => touch.send('Input.dispatchTouchEvent', { type, touchPoints: type === 'touchEnd' ? [] : [{ x, y }] });
      await send('touchStart', 180, 300);
      for (let y = 300; y <= 520; y += 20) {
        await send('touchMove', 180, y);
        await sleep(16);
      }
      await page.screenshot({ path: path.join(report.dir, `05-phone-scrolling-${view.id}.png`) });
      await send('touchEnd');
      await sleep(300);
      await send('touchStart', 382, 430);
      await sleep(320);
      for (let y = 430; y >= 330; y -= 10) {
        await send('touchMove', 382, y);
        await sleep(24);
      }
      await page.screenshot({ path: path.join(report.dir, `06-phone-drag-${view.id}.png`) });
      await send('touchEnd');
      await sleep(2200);
      await shoot('07-phone-idle');
    }
  });
});
