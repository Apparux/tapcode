#!/usr/bin/env node
// 验收 Antigravity（agy）输入卡上方的任务清单（电脑／手机 × 浅色／深色）：
// 1. 工作中：跳过的步骤是减号、失败的步骤是警示色的叉，标题写「任务 1/4」；
// 2. 模型忘了最后补一次「每一步都完成」、这一轮已经收尾：清单不再挂在输入卡上方；
// 3. 上一轮走完的清单，下一轮工作时不再列出，只写这一轮在跑的命令。
// 对话记录照 agy 1.5.26 的格式直接写进假 CLI 的 transcript_full.jsonl（见 agy-live-pill.mjs）。
import fs from 'node:fs';
import path from 'node:path';
import { nodes, run, screenText, sleep, until, waitText } from './kit.mjs';

const at = (offset) => new Date(Date.now() + offset).toISOString();

/// 一份 agy 对话记录：照顺序给每一行编号。
function transcript() {
  const lines = [];
  const push = (fields) =>
    lines.push(JSON.stringify({ step_index: lines.length, status: 'DONE', ...fields }));
  return {
    lines,
    user: (text, offset) =>
      push({
        created_at: at(offset),
        source: 'USER_EXPLICIT',
        type: 'USER_INPUT',
        content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>`,
      }),
    // 一则带 update_steps 与一条命令的回复（agy 照说明在每一步的第一个工具呼叫旁边一起更新清单）。
    plan: (steps, command, summary, offset) =>
      push({
        created_at: at(offset),
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        model: 'Gemini Carbon',
        tool_calls: [
          ...(steps ? [{ name: 'update_steps', args: { steps: JSON.stringify(steps) } }] : []),
          {
            name: 'run_command',
            args: { CommandLine: JSON.stringify(command), toolSummary: JSON.stringify(summary) },
          },
        ],
      }),
    result: (text) => push({ source: 'MODEL', type: 'GENERIC', content: text }),
    reply: (text, offset) =>
      push({
        created_at: at(offset),
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        model: 'Gemini Carbon',
        content: text,
      }),
  };
}

/// 开一个 agy 会话、送出第一则讯息，等它绑定对话记录（[busy] 时等它进入工作中，否则等它回到空闲）。
async function agySession(backend, text, busy) {
  const session = await backend.startSession({ agent: 'agy' });
  await until(
    'agy 会话初始空闲就绪',
    async () => (await backend.live(session.id))?.cli?.state === 'idle',
    15000,
  );
  await backend.api('POST', `/sessions/${session.id}/queue`, { text });
  const page = await until(
    `agy 会话${busy ? '进入工作中' : '回到空闲'}且绑定对话记录`,
    async () => {
      const live = await backend.live(session.id);
      if (live?.cli?.state !== (busy ? 'busy' : 'idle')) return null;
      const tr = await backend.api('GET', `/sessions/${session.id}/transcript`).catch(() => null);
      return tr?.agentSessionId ? tr : null;
    },
    20000,
  );
  const file = path.join(
    backend.dirs.home,
    '.gemini',
    'antigravity-cli',
    'brain',
    page.agentSessionId,
    '.system_generated',
    'logs',
    'transcript_full.jsonl',
  );
  // 状态列一启动就带着对话 ID：等假 CLI 写出第一则讯息，再整份换成这里的记录（不跟它的写入抢）。
  await until('假 CLI 写出对话记录', () => fs.existsSync(file), 15000);
  return { session, file };
}

/// 输入卡上方工作小卡里写着「任务 N/M」的那一行（对话顶部的自动目标不算；有好几个时取最下面的）。
async function dockHead(page) {
  const list = (await nodes(page)).filter(
    (n) =>
      n.role === 'button' &&
      /任务 \d+\/\d+/.test(`${n.label} ${n.description}`) &&
      !n.label.includes('自动目标'),
  );
  return list.sort((a, b) => b.y - a.y)[0] ?? null;
}

await run(async ({ backend, eachView }) => {
  // 1. 工作中：四种状态各一步。
  const working = await agySession(backend, '一直工作：修复任务清单', true);
  {
    const t = transcript();
    t.user('一直工作：修复任务清单', -60_000);
    t.plan(
      [
        { title: '读代码定位清单规则', status: 'done' },
        { title: '补充旧文档', status: 'skipped' },
        { title: '跑旧的端到端测试', status: 'failed' },
        { title: '改清单的收起规则', status: 'in_progress' },
      ],
      'flutter test test/logic/work_dock_test.dart',
      '运行工作小卡的测试',
      -30_000,
    );
    t.result('OK');
    fs.writeFileSync(working.file, `${t.lines.join('\n')}\n`);
  }

  // 2. 这一轮收尾了，最后一步还停在进行中（模型忘了补最后一次 update_steps）。
  const ended = await agySession(backend, 'FAKE_INIT_SESSION', false);
  {
    const t = transcript();
    t.user('修复任务清单', -120_000);
    t.plan(
      [
        { title: '读代码定位清单规则', status: 'done' },
        { title: '改清单的收起规则', status: 'in_progress' },
      ],
      'flutter test test/logic/work_dock_test.dart',
      '运行工作小卡的测试',
      -90_000,
    );
    t.result('OK');
    t.result('Command exited with code 0.\n\nCommand output:\nAll tests passed!\n');
    t.reply('清单的收起规则已经改好，测试都通过。', -60_000);
    fs.writeFileSync(ended.file, `${t.lines.join('\n')}\n`);
  }

  // 3. 上一轮的清单都走完了，这一轮在跑别的命令、没有重列清单。
  const later = await agySession(backend, '一直工作：再检查一遍', true);
  {
    const t = transcript();
    t.user('修复任务清单', -300_000);
    t.plan(
      [
        { title: '读代码定位清单规则', status: 'done' },
        { title: '改清单的收起规则', status: 'done' },
      ],
      'flutter test test/logic/work_dock_test.dart',
      '运行工作小卡的测试',
      -280_000,
    );
    t.result('OK');
    t.result('Command exited with code 0.\n\nCommand output:\nAll tests passed!\n');
    t.reply('清单的收起规则已经改好，测试都通过。', -260_000);
    t.user('一直工作：再检查一遍', -30_000);
    t.plan(null, 'flutter analyze lib test', '检查代码', -20_000);
    fs.writeFileSync(later.file, `${t.lines.join('\n')}\n`);
  }
  await sleep(600);

  await eachView(
    async ({ page, shoot, check }) => {
      await waitText(page, '一直工作：修复任务清单', { timeout: 15000 });
      await until('工作小卡出现任务进度', () => dockHead(page), 15000);
      // 手机：命令与任务先收成一行，点开后再点「任务 1/4」展开每一步；电脑：直接点「任务 1/4」。
      for (let i = 0; i < 3 && !(await screenText(page)).includes('补充旧文档'); i++) {
        const head = await until('工作小卡的任务进度', () => dockHead(page), 5000);
        await page.mouse.click(head.x, head.y);
        await sleep(500);
      }
      const text = await screenText(page);
      check(
        '工作中列出四步，标题写「任务 1/4」',
        text.includes('任务 1/4') &&
          text.includes('补充旧文档') &&
          text.includes('跑旧的端到端测试'),
        '',
      );
      await shoot('01-working-steps');
    },
    { open: { hash: `#/s/${working.session.id}` } },
  );

  await eachView(
    async ({ page, shoot, check }) => {
      await waitText(page, '清单的收起规则已经改好', { timeout: 15000 });
      await sleep(800);
      const text = await screenText(page);
      check(
        '这一轮收尾后没走完的清单不再挂着',
        !text.includes('任务 1/2') && !text.includes('改清单的收起规则'),
        '',
      );
      await shoot('02-ended-unfinished');
    },
    { open: { hash: `#/s/${ended.session.id}` } },
  );

  await eachView(
    async ({ page, shoot, check }) => {
      await waitText(page, '一直工作：再检查一遍', { timeout: 15000 });
      await waitText(page, '检查代码', { timeout: 15000 });
      await sleep(800);
      const text = await screenText(page);
      check('下一轮工作时只写在跑的命令，不再列出上一轮走完的清单', !text.includes('任务 2/2'), '');
      await shoot('03-next-turn');
    },
    { open: { hash: `#/s/${later.session.id}` } },
  );
});
