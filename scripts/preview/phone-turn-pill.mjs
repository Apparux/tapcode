#!/usr/bin/env node
// 手機對話頁「輪次標示移至波浪縮影左下方」預覽與幾何檢查：
// 接真實測試後端與假 Claude Code，建立多輪合成對話與「一直工作」中的會話，於手機淺色／深色（390×844）驗證並截圖：
// 1. 捲動中（01-scrolling）：縮影與下方輕量輪次標示一同出現，左上角無任何輪次標示；
// 2. 停下後（02-stopped）：超過 1.6 秒停留時間後與縮影一同淡出，不遮擋正文，讀屏仍找得到「轮次大纲」按鈕；
// 3. 按住縮影拖動（03-dragging-minimap）：提示卡浮出，下方輪次標示數字隨拖動即時變化；
// 4. 工作中且往上翻閱（04-working-away）：與「回到最新」、工作膠囊及像素寵物同時在場且互不重疊。
//
// 用法：node scripts/preview/phone-turn-pill.mjs --server <執行檔> --app <網頁目錄> --out <資料夾> [--views phone-light,phone-dark]
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { enableSemantics, nodes, run, sleep, takeInputHere, until } from './kit.mjs';

const ASKS = [
  '整理本周各模块的构建耗时，标出退步超过一成的项目',
  '定位窄屏会话列表在键盘弹出时的底部间距计算',
  '检查长对话分段载入时大纲与锚点的对齐规则',
  '核对暗色主题下代码块的边框对比度与行号宽度',
  '验证后台任务结束后胶囊收起与状态栏计数的同步时机',
  '补充边界用例的回归测试并汇总结果',
];

function buildAnswer(turn) {
  const modules = ['列表锚点', '增量解析', '缩影布局', '主题令牌', '会话恢复', '缓存清理'];
  const mod = modules[turn % modules.length];
  const parts = [
    `已核对**${mod}**相关路径，主要改动集中在两处纯函数与一处视图边距，外层容器无需调整。`,
  ];
  for (let p = 0; p < 3 + (turn % 3); p++) {
    parts.push(
      `## ${['定位', '修改', '验证', '备注'][p % 4]}`,
      `第 ${p + 1} 项检查位于 \`lib/pages/session/view_${turn + 1}.dart\`：${'滚动停止后浮层按统一节奏淡出，阅读区域保持干净完整，不压住正文首尾字符。'.repeat(1 + ((turn + p) % 2))}`,
      [
        '- 顶部预留高度仅在右上搜索圆钮存在时生效',
        '- 缩影下缘靠右延伸轮次标示，拖动时数字实时同步',
        '- 底部自动避开回到最新圆钮、工作胶囊与像素宠物',
      ]
        .slice(0, 2 + (p % 2))
        .join('\n'),
    );
  }
  return parts.join('\n\n');
}

function seedConversation(file, { session, cwd, turns, minutes = 6 }) {
  let parent = null;
  const start = Date.now() - turns * minutes * 60_000;
  const lines = [];
  const usage = { input_tokens: 1400, output_tokens: 360, cache_read_input_tokens: 28000 };
  const entry = (at, fields) => {
    const uuid = randomUUID();
    lines.push(
      JSON.stringify({
        parentUuid: parent,
        isSidechain: false,
        cwd,
        sessionId: session,
        uuid,
        timestamp: new Date(at).toISOString(),
        ...fields,
      }),
    );
    parent = uuid;
  };
  const assistant = (at, content, stop) =>
    entry(at, {
      type: 'assistant',
      message: {
        role: 'assistant',
        model: 'claude-opus-5-5',
        id: `msg_${randomUUID().slice(0, 12)}`,
        stop_reason: stop,
        content: [content],
        usage,
      },
    });
  for (let turn = 0; turn < turns; turn++) {
    const at = start + turn * minutes * 60_000;
    entry(at, { type: 'user', message: { role: 'user', content: `第 ${turn + 1} 轮：${ASKS[turn % ASKS.length]}` } });
    const id = `tool_${turn}`;
    assistant(
      at + 4000,
      { type: 'tool_use', id, name: 'Bash', input: { command: 'flutter test', description: '执行相关单元与组件测试' } },
      'tool_use',
    );
    entry(at + 25_000, {
      type: 'user',
      message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: 'All tests passed' }] },
    });
    assistant(at + 45_000, { type: 'text', text: buildAnswer(turn) }, 'end_turn');
    entry(at + 46_000, { type: 'system', subtype: 'turn_duration', durationMs: 46_000, messageCount: 2 });
  }
  fs.appendFileSync(file, `${lines.join('\n')}\n`);
}

async function waitForTranscriptFile(backend, sessionId) {
  const live = await until('會話紀錄綁定', async () => {
    const list = await backend.api('GET', '/sessions');
    const item = list.find((s) => s.id === sessionId);
    return item?.agentSessionId ? item : null;
  });
  const projects = path.join(backend.dirs.claude, 'projects');
  return until('Claude 紀錄檔建立', () => {
    if (!fs.existsSync(projects)) return null;
    const dirs = fs.readdirSync(projects);
    for (const dir of dirs) {
      const full = path.join(projects, dir, `${live.agentSessionId}.jsonl`);
      if (fs.existsSync(full)) return full;
    }
    return dirs[0] ? path.join(projects, dirs[0], `${live.agentSessionId}.jsonl`) : null;
  });
}

const findOutlineButton = async (page) =>
  (await nodes(page)).find((n) => /^轮次大纲/.test(n.label)) ?? null;

const findJumpButton = async (page) =>
  (await nodes(page)).find((n) => n.label === '回到最新') ?? null;

function rectsOverlap(a, b) {
  return a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top;
}

await run(async ({ backend, eachView, report }) => {
  // 會話 1：12 輪已結束的長對話（用於捲動中、停下後、按住縮影拖動）。
  const idleSession = await backend.startSession();
  await backend.api('PATCH', `/sessions/${idleSession.id}`, { title: '构建耗时与缩影验证' }).catch(() => {});
  const idleFile = await waitForTranscriptFile(backend, idleSession.id);
  seedConversation(idleFile, {
    session: path.basename(idleFile, '.jsonl'),
    cwd: backend.dirs.project,
    turns: 12,
  });

  // 會話 2：15 輪歷史 + 第 16 輪「一直工作」（用於工作中且往上翻閱，與「回到最新」及工作膠囊同時出現）。
  const workSession = await backend.startSession();
  await backend.api('PATCH', `/sessions/${workSession.id}`, { title: '回归测试执行中' }).catch(() => {});
  const workFile = await waitForTranscriptFile(backend, workSession.id);
  seedConversation(workFile, {
    session: path.basename(workFile, '.jsonl'),
    cwd: backend.dirs.project,
    turns: 15,
  });
  await backend.api('POST', `/sessions/${workSession.id}/queue`, {
    text: '一直工作：汇总全部模块的构建与测试耗时',
  });
  await until('工作會話進入 busy 狀態', async () => {
    const item = await backend.live(workSession.id);
    return item?.cli?.state === 'busy' ? item : null;
  });

  await eachView(async ({ page, view, check }) => {
    if (!view.mobile) return;
    const cdp = await page.context().newCDPSession(page);
    const touch = (type, x, y) =>
      cdp.send('Input.dispatchTouchEvent', {
        type,
        touchPoints: type === 'touchEnd' ? [] : [{ x: Math.round(x), y: Math.round(y) }],
      });

    // ---- 場景 1–3：12 輪已結束長對話 ----
    await page.goto(`${backend.url}/#/s/${idleSession.id}`);
    await sleep(1600);
    await enableSemantics(page);
    await takeInputHere(page, view).catch(() => {});
    await until('對話載入完成並找到讀屏轮次大纲按鈕', () => findOutlineButton(page), 20000);

    // 先往上捲兩段到對話中段。
    for (let swipe = 0; swipe < 2; swipe++) {
      await touch('touchStart', 195, 220);
      for (let y = 220; y <= 620; y += 25) {
        await touch('touchMove', 195, y);
        await sleep(14);
      }
      await touch('touchEnd');
      await sleep(180);
    }

    // 1. 捲動中：手指正在拖動清單時截圖，驗證輪次標示在右側波浪縮影左下方、左上角無膠囊。
    await touch('touchStart', 195, 260);
    for (let y = 260; y <= 460; y += 20) {
      await touch('touchMove', 195, y);
      await sleep(16);
    }
    await sleep(180);
    const scrollingBtn = await findOutlineButton(page);
    await page.screenshot({ path: path.join(report.dir, `01-scrolling-${view.id}.png`) });
    await touch('touchEnd');

    check(
      '捲動中輪次標示位於右緣縮影下方且左上角無輪次標示',
      Boolean(scrollingBtn && scrollingBtn.left > 280 && scrollingBtn.right <= 388 && scrollingBtn.top > 240),
      JSON.stringify(scrollingBtn),
    );
    const beforeDragLabel = scrollingBtn?.label ?? '';

    // 2. 停下後：等待超過 1.6s 停留時間與淡出動畫（共 2.3s），畫面完全淡出不遮正文，讀屏仍可定位「轮次大纲」。
    await sleep(2300);
    await page.screenshot({ path: path.join(report.dir, `02-stopped-${view.id}.png`) });
    const restBtn = await findOutlineButton(page);
    check(
      '停下淡出後讀屏仍找得到「轮次大纲」按鈕',
      Boolean(restBtn && /^轮次大纲，当前第 \d+ 轮，共 12 轮$/.test(restBtn.label)),
      JSON.stringify(restBtn),
    );

    // 3. 按住縮影拖動：先輕滑喚出縮影，再在縮影上按住 >220ms 並往上拖動，確認輪次數字跟著即時變化。
    await touch('touchStart', 195, 320);
    for (let y = 320; y >= 240; y -= 20) {
      await touch('touchMove', 195, y);
      await sleep(16);
    }
    await touch('touchEnd');
    await sleep(160);

    const pillAnchor = await findOutlineButton(page);
    const dragX = 382;
    const dragStartY = Math.max(180, Math.min(480, (pillAnchor?.top ?? 470) - 36));
    const dragEndY = Math.max(120, dragStartY - 210);
    await touch('touchStart', dragX, dragStartY);
    await sleep(320);
    for (let y = dragStartY; y >= dragEndY; y -= 12) {
      await touch('touchMove', dragX, y);
      await sleep(22);
    }
    await sleep(140);
    const draggingBtn = await findOutlineButton(page);
    await page.screenshot({ path: path.join(report.dir, `03-dragging-minimap-${view.id}.png`) });
    await touch('touchEnd');
    await sleep(300);

    check(
      '按住縮影往上拖動時輪次標示數字即時跟著變小',
      Boolean(
        draggingBtn &&
          draggingBtn.label !== beforeDragLabel &&
          /^轮次大纲，当前第 \d+ 轮，共 12 轮$/.test(draggingBtn.label),
      ),
      `before=${beforeDragLabel} dragging=${draggingBtn?.label}`,
    );

    // ---- 場景 4：工作中且往上翻閱（與「回到最新」、工作膠囊、像素寵物同時出現且不重疊） ----
    await page.goto(`${backend.url}/#/s/${workSession.id}`);
    await sleep(1700);
    await enableSemantics(page);
    await takeInputHere(page, view).catch(() => {});
    await until('工作會話載入並找到轮次大纲按鈕', () => findOutlineButton(page), 20000);

    // 先往上滑一段使「回到最新」出現，再保持捲動觸控截圖。
    await touch('touchStart', 195, 220);
    for (let y = 220; y <= 620; y += 25) {
      await touch('touchMove', 195, y);
      await sleep(14);
    }
    await touch('touchEnd');
    await sleep(220);

    await touch('touchStart', 195, 260);
    for (let y = 260; y <= 460; y += 20) {
      await touch('touchMove', 195, y);
      await sleep(16);
    }
    await sleep(200);
    const workPill = await findOutlineButton(page);
    const jumpBtn = await findJumpButton(page);
    await page.screenshot({ path: path.join(report.dir, `04-working-away-${view.id}.png`) });
    await touch('touchEnd');
    await sleep(200);

    check(
      '工作中往上翻閱時輪次標示與「回到最新」同時顯示且不重疊',
      Boolean(workPill && jumpBtn && !rectsOverlap(workPill, jumpBtn) && workPill.bottom <= jumpBtn.top),
      `pill=${JSON.stringify(workPill)} jump=${JSON.stringify(jumpBtn)}`,
    );
  });
});
