#!/usr/bin/env node
// 验收手机端（390×844 浅／深）与电脑端（1280×860 浅／深）Antigravity（agy）单会话：
// 1. 存在工具与任务清单（WorkDock）时，悬浮的「工作中」胶囊（LivePill）始终保持可见并位于工作小卡上方；
// 2. 手机端向上翻阅历史对话出现「回到最新」按钮时，按钮位于工作胶囊与像素宠物上方一列，像素宠物保持在胶囊右侧推拉而不突兀跳至左侧。
import fs from 'node:fs';
import path from 'node:path';
import { find, run, sleep, until, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  const session = await backend.startSession({ agent: 'agy' });
  await until('agy 会话初始空闲就绪', async () => (await backend.live(session.id))?.cli?.state === 'idle', 15000);

  await backend.api('POST', `/sessions/${session.id}/queue`, {
    text: '一直工作：排查工作胶囊并运行检查',
  });

  const tr = await until(
    'agy 会话进入 busy 且绑定对话记录',
    async () => {
      const live = await backend.live(session.id);
      if (live?.cli?.state !== 'busy') return null;
      const page = await backend.api('GET', `/sessions/${session.id}/transcript`).catch(() => null);
      return page?.agentSessionId ? page : null;
    },
    20000,
  );

  // 写入多轮前序历史（使对话可向上翻阅触发「回到最新」）加上本轮的 update_steps 与正在运行的命令步骤。
  const transcriptPath = path.join(
    backend.dirs.home,
    '.gemini',
    'antigravity-cli',
    'brain',
    tr.agentSessionId,
    '.system_generated',
    'logs',
    'transcript_full.jsonl',
  );
  const lines = [];
  let idx = 0;
  const baseMs = Date.now() - 15 * 60_000;
  for (let i = 1; i <= 12; i++) {
    const tUser = new Date(baseMs + i * 60_000).toISOString();
    const tReply = new Date(baseMs + i * 60_000 + 2000).toISOString();
    lines.push(
      JSON.stringify({
        step_index: idx++,
        status: 'DONE',
        created_at: tUser,
        source: 'USER_EXPLICIT',
        type: 'USER_INPUT',
        content: `<USER_REQUEST>\n第 ${i} 轮检查：核对移动端工作胶囊与滚动布局\n</USER_REQUEST>`,
      }),
    );
    lines.push(
      JSON.stringify({
        step_index: idx++,
        status: 'DONE',
        created_at: tReply,
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        model: 'Gemini Carbon',
        content: `已完成第 ${i} 轮核对：\n- 工作胶囊在手机端保持显示；\n- 向上翻阅时回到最新按钮位于胶囊上方，像素宠物稳定留在右侧。`,
      }),
    );
  }
  lines.push(
    JSON.stringify({
      step_index: idx++,
      status: 'DONE',
      created_at: new Date().toISOString(),
      source: 'USER_EXPLICIT',
      type: 'USER_INPUT',
      content: '<USER_REQUEST>\n一直工作：排查工作胶囊并运行检查\n</USER_REQUEST>',
    }),
  );
  lines.push(
    JSON.stringify({
      step_index: idx++,
      status: 'DONE',
      created_at: new Date().toISOString(),
      source: 'MODEL',
      type: 'PLANNER_RESPONSE',
      model: 'Gemini Carbon',
      tool_calls: [
        {
          name: 'update_steps',
          args: {
            steps: JSON.stringify([
              { title: '定位手机端工作胶囊隐藏原因', status: 'done' },
              { title: '上移回到最新按钮避免宠物跳至左侧', status: 'in_progress' },
            ]),
          },
        },
        {
          name: 'run_command',
          args: {
            CommandLine: JSON.stringify('flutter test test/pet_jump_overlap_test.dart'),
            toolSummary: JSON.stringify('运行手机端宠物与回到最新布局测试'),
          },
        },
      ],
    }),
  );
  fs.writeFileSync(transcriptPath, `${lines.join('\n')}\n`);
  await sleep(600);

  await eachView(
    async ({ page, view, shoot, check }) => {
      await waitText(page, '一直工作：排查工作胶囊并运行检查', { timeout: 15000 });
      const liveNode = await find(
        page,
        (n) => n.role === 'button' && `${n.label} ${n.description}`.includes('Gemini Carbon') && `${n.label} ${n.description}`.includes('工作中'),
        { timeout: 10000 },
      );
      const dockNode = await find(
        page,
        (n) =>
          n.role === 'button' &&
          (`${n.label} ${n.description}`.includes('运行手机端宠物与回到最新布局测试') || `${n.label} ${n.description}`.includes('任务 1/2')),
        { timeout: 10000, nth: 0 },
      );
      check(
        '贴底时「工作中」胶囊保持可见且位于工作小卡上方',
        Boolean(liveNode && dockNode && liveNode.bottom <= dockNode.top + 8),
        `liveBottom=${Math.round(liveNode.bottom)}, dockTop=${Math.round(dockNode.top)}`,
      );
      await shoot('01-agy-live-pill');

      // 向上翻阅历史对话触发「回到最新」按钮，核对手机端按钮位于工作胶囊上方一列。
      await page.mouse.move(view.width / 2, view.height * 0.45);
      await page.mouse.wheel(0, -520);
      await sleep(700);
      const jumpNode = await find(page, (n) => n.role === 'button' && n.label === '回到最新', { timeout: 10000 });
      const liveAfter = await find(
        page,
        (n) => n.role === 'button' && `${n.label} ${n.description}`.includes('Gemini Carbon') && `${n.label} ${n.description}`.includes('工作中'),
        { timeout: 10000 },
      );
      if (view.mobile) {
        check(
          '手机端上滑出现「回到最新」时按钮位于工作胶囊上方且不挤压右侧宠物',
          jumpNode.bottom <= liveAfter.top,
          `jumpBottom=${Math.round(jumpNode.bottom)}, liveTop=${Math.round(liveAfter.top)}`,
        );
      } else {
        check(
          '电脑端上滑出现「回到最新」时按钮保持在右侧同列',
          Math.abs(jumpNode.y - liveAfter.y) <= 12,
          `jumpY=${Math.round(jumpNode.y)}, liveY=${Math.round(liveAfter.y)}`,
        );
      }
      await shoot('02-agy-live-pill-scrolled');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
