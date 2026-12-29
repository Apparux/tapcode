#!/usr/bin/env node
// 對話表格的欄寬預覽（示範內容皆為合成）：五種表格各放在一個會話裡截圖，並以觸控確認左右捲動與頁面手勢的分工。
// 1. 兩欄長說明、三欄短內容、五欄數字：手機上放得下，不必左右捲動。
// 2. 三欄長內容、含路徑與行內程式碼：放不下時表格自己左右捲動，頁面不被撐寬；對話內搜尋能捲到畫面外的格子。
// 3. 手機的檔案預覽（推入的一頁）：已向左捲過的表格往右滑先捲表格，在最左邊時往右滑返回。
// 4. 團隊通知的原文與電腦右側欄的檔案預覽用同一套排法。
// 改前與改後的對照：以 --app 指向各自的網頁版跑兩次，--out 給不同的目錄；--shots-only 只截圖、不檢查手勢。
import { appendFileSync, existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, fill, find, run, sleep, until, waitText } from './kit.mjs';

const TABLES = [
  {
    id: '1-两列长说明',
    lead: '三项设置的作用如下。',
    text: `| 名称 | 说明 |
| --- | --- |
| 每日备份 | 每天凌晨两点把资料目录复制到另一块磁盘，保留最近七天，超出的自动删除。 |
| 登录提醒 | 新设备登录时发送通知，列出时间与设备名称，可在设置中关闭。 |
| 离线缓存 | 断网时仍可查看最近打开的二十个会话，恢复联网后自动同步。 |`,
    fits: true,
  },
  {
    id: '2-三列短内容',
    lead: '各页面的进度如下。',
    text: `| 页面 | 状态 | 负责人 |
| --- | --- | --- |
| 登录页 | 已完成 | 小林 |
| 设置页 | 进行中 | 小周 |
| 帮助页 | 未开始 | 小陈 |`,
    fits: true,
  },
  {
    id: '3-三列长内容',
    lead: '两种方案的比较如下。',
    search: '首次同步',
    text: `| 方案 | 优点 | 缺点 |
| --- | --- | --- |
| 数据保存在本机，联网后再同步 | 断网时仍可使用，打开速度快，数据留在自己的设备上 | 多台设备之间需要处理冲突，首次同步耗时较长 |
| 数据保存在服务器，本机只留缓存 | 换设备后立即可用，多人协作时内容始终一致 | 断网时只能查看，服务器维护需要额外的费用 |`,
  },
  {
    id: '4-五列数字',
    lead: '近四个月的数据如下。',
    text: `| 月份 | 访问次数 | 下载次数 | 新增用户 | 留存率 |
| --- | ---: | ---: | ---: | ---: |
| 一月 | 12,480 | 3,215 | 468 | 62.4% |
| 二月 | 15,902 | 4,108 | 531 | 64.1% |
| 三月 | 18,377 | 4,966 | 602 | 65.8% |
| 四月 | 21,045 | 5,730 | 688 | 67.3% |`,
    fits: true,
  },
  {
    id: '5-路径与行内代码',
    lead: '相关文件与命令如下。',
    text: `| 文件 | 用途 | 命令 |
| --- | --- | --- |
| \`docs/guide/getting-started.md\` | 新手指南，说明安装步骤与首次登录 | \`npm run docs\` |
| \`packages/editor/src/format.ts\` | 编辑器的格式命令，包含粗体、标题与表格 | \`npm run build -- --watch\` |
| \`config/default.yaml\` | 默认配置，启动时读取 | \`npm run check\` |`,
  },
];
const SHOTS_ONLY = process.argv.includes('--shots-only');
process.argv = process.argv.filter((arg) => arg !== '--shots-only');

/// 在假 Claude 的對話紀錄尾端接上指定的訊息；還沒有回覆的紀錄時傳回 false。
function append(claudeDir, agentSessionId, cwd, messages) {
  const projects = path.join(claudeDir, 'projects');
  const file = readdirSync(projects)
    .map((name) => path.join(projects, name, `${agentSessionId}.jsonl`))
    .find((name) => existsSync(name));
  if (!file || !readFileSync(file, 'utf8').includes('turn_duration')) return false;
  const lines = messages.map(({ role, text }, i) => {
    const content = role === 'user' ? text : [{ type: 'text', text }];
    const extra = role === 'user' ? {} : { model: 'claude-opus-5-5', id: `demo-${i}`, stop_reason: 'end_turn' };
    return JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd,
      sessionId: agentSessionId,
      uuid: `demo-${agentSessionId}-${i}`,
      timestamp: new Date().toISOString(),
      type: role,
      message: { role, ...extra, content },
    });
  });
  appendFileSync(file, `${lines.join('\n')}\n`);
  return true;
}

/// 以觸控水平拖動：每步 16ms。
async function swipe(page, x0, x1, y) {
  const cdp = await page.context().newCDPSession(page);
  const point = (x) => [{ x: Math.round(x), y: Math.round(y), id: 1 }];
  try {
    await cdp.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: point(x0) });
    for (let i = 1; i <= 16; i++) {
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchMove', touchPoints: point(x0 + ((x1 - x0) * i) / 16) });
      await sleep(16);
    }
    // 停住再放手，免得慣性讓結果不固定。
    await sleep(120);
    await cdp.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
  } finally {
    await cdp.detach();
  }
  await sleep(600);
}

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  // 放不下的那張排在最前面：手機上不必先捲動就能檢查手勢。
  writeFileSync(
    path.join(backend.dirs.project, 'tables.md'),
    `# 表格示例\n\n${[TABLES[4], ...TABLES.slice(0, 4)].map((table) => `${table.lead}\n\n${table.text}`).join('\n\n')}\n`,
  );
  const items = [
    ...TABLES.map((table) => ({ ...table, messages: [{ role: 'assistant', text: `${table.lead}\n\n${table.text}` }] })),
    {
      id: '6-团队通知原文',
      notice: true,
      messages: [
        {
          role: 'user',
          text: `【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「示例成员」完成了任务 T1「示例」的一轮工作。结论：\n### 修改摘要\n\n${TABLES[2].text}\n\n接下来：\n- 检查结果`,
        },
        { role: 'assistant', text: '已收到。' },
      ],
    },
  ];
  // 逐一開啟：同一個目錄同時開好幾個時，後端可能把會話對到別人的紀錄。
  for (const item of items) {
    const session = await backend.startSession({ agent: 'claude' });
    await backend.api('POST', `/sessions/${session.id}/queue`, { text: '列出示例' });
    await until('假 Claude 已回覆並寫出對話紀錄', async () => {
      const row = await backend.live(session.id);
      if (row?.cli?.state !== 'idle' || !row.agentSessionId) return false;
      return append(backend.dirs.claude, row.agentSessionId, backend.dirs.project, item.messages);
    });
    item.session = session.id;
  }

  await eachView(async ({ page, view, shoot, check }) => {
    for (const item of items) {
      await page.goto(`${backend.url}/#/s/${item.session}`);
      await page.reload();
      await page.waitForSelector('flutter-view', { timeout: 30000 });
      await sleep(1000);
      await enableSemantics(page);
      if (!view.mobile) {
        const chat = await find(page, '对话', { role: 'button', exact: true, timeout: 3000 }).catch(() => null);
        if (chat) await click(page, view, '对话', { role: 'button', exact: true });
      }
      if (item.notice) {
        await click(page, view, '展开原文');
        await sleep(500);
        await shoot(item.id);
        continue;
      }
      await waitText(page, item.lead);
      await sleep(500);
      await shoot(item.id);
      if (SHOTS_ONLY || !view.mobile) continue;

      const header = item.text.split('|')[1].trim();
      const cell = await find(page, header, { exact: true }).catch(() => null);
      const lead = await find(page, item.lead);
      const y = (cell?.y ?? lead.bottom + 24) + 40;
      const clip = { x: 0, y: y - 60, width: view.width, height: 120 };
      const look = () => page.screenshot({ clip });
      const start = await look();
      await swipe(page, 320, 120, y);
      const moved = await look();
      if (item.fits) {
        check(`${item.id}：排满画面，不左右滚动`, start.equals(moved));
        continue;
      }
      check(`${item.id}：向左滑动时表格左右滚动`, !start.equals(moved));
      await shoot(`${item.id}-向左卷过`);
      await swipe(page, 60, 340, y);
      const back = await look();
      check(`${item.id}：往右滑卷回最左边，留在原处`, start.equals(back));
      if (item.search) {
        await click(page, view, '搜索对话', { role: 'button' });
        await fill(page, view, '搜索对话', item.search);
        await sleep(1200);
        await shoot(`${item.id}-搜索`);
      }
    }

    if (view.mobile) {
      if (SHOTS_ONLY) return;
      await click(page, view, '打开右侧栏（详情、改动、文件、Git、终端）', { role: 'button' });
    } else {
      const label = '展开右侧栏（详情、改动、文件、Git、终端）';
      const collapsed = await find(page, label, { role: 'button', timeout: 2500 }).catch(() => null);
      if (collapsed) await click(page, view, label, { role: 'button' });
    }
    await click(page, view, '文件');
    await waitText(page, '搜索文件');
    await click(page, view, 'tables.md');
    await waitText(page, '表格示例');
    await sleep(800);
    await shoot('7-文件预览');
    if (!view.mobile) return;
    const wide = await find(page, TABLES[4].lead);
    const y = wide.bottom + 70;
    const look = () => page.screenshot({ clip: { x: 0, y: y - 40, width: view.width, height: 90 } });
    const start = await look();
    await swipe(page, 320, 120, y);
    const moved = await look();
    await shoot('7-文件预览-向左卷过');
    await swipe(page, 60, 340, y);
    const back = await look();
    check('文件预览：已向左卷过时往右滑只卷表格，不返回', !start.equals(moved) && start.equals(back));
    await swipe(page, 60, 340, y);
    await sleep(600);
    const gone = await waitText(page, TABLES[4].lead, { gone: true, timeout: 4000 }).then(() => true, () => false);
    check('文件预览：在最左边时往右滑返回', gone);
    await shoot('7-文件预览-返回后');
  });
});
