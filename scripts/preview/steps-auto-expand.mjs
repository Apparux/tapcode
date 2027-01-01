#!/usr/bin/env node
// 对话页工作中自动展开最新步骤与思考收进步骤的预览与回归验证（电脑／手机 × 浅色／深色）：
// - 01-工作中-少于上限：工作中步骤数未超过上限时直接展开全部步骤。
// - 02-工作中-超过上限：超过电脑 8 列、手机 5 列（含展开命令组内的命令）时顶端收为「前面 N 步」，点击后列出全部。
// - 03-步骤之间插入说明：步骤之后写出过渡说明文字时，最新这一段步骤保持展开不跳动。
// - 04-本轮结束后：当前轮完成后自动收为一行摘要。
// - 05-codex-工作中：Codex 思考与步骤频繁交错时合在同一段步骤内，每段思考单行显示标题、重复纯标题去重，点击展开全文。
// - 06-codex-做完：Codex 一轮完成后整段思考与步骤收为一行摘要。
// - 07-codex-已中断：Codex 中断没有最后回答的一轮，思考与步骤一并收为一行摘要，不再摊在外面。
// --baseline 模式在旧版构建上截取 Codex 工作中、做完、已中断三种情境的改前对照图。
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, find, normalize, run, screenText, sleep, until, waitText } from './kit.mjs';

const BASELINE = process.argv.includes('--baseline');
const FINAL_SHOTS = process.argv.includes('--final-shots');
process.argv = process.argv.filter((arg) => arg !== '--baseline' && arg !== '--final-shots');

const PROMPT = '排查账单导出接口在大客户月份超过 5 秒的原因，补上索引并验证分页查询';
const CODEX_PROMPT = '核对账单导出慢查询并补上复合索引与分页回归测试';

function claudeProjectDir(claudeDir, cwd) {
  return path.join(claudeDir, 'projects', cwd.replace(/[^A-Za-z0-9]/g, '-'));
}

function createCodexRolloutPath(codexHome, threadId) {
  const now = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  const y = String(now.getUTCFullYear());
  const m = pad(now.getUTCMonth() + 1);
  const d = pad(now.getUTCDate());
  const stamp = `${y}-${m}-${d}T${pad(now.getUTCHours())}-${pad(now.getUTCMinutes())}-${pad(now.getUTCSeconds())}`;
  const dir = path.join(codexHome, 'sessions', y, m, d);
  fs.mkdirSync(dir, { recursive: true });
  return path.join(dir, `rollout-${stamp}-${threadId}.jsonl`);
}

function buildCodexRollout(threadId, cwd, phase) {
  const baseMs = Date.now() - 22_000;
  const lines = [];
  const emit = (offsetMs, type, payload) => {
    lines.push(
      JSON.stringify({
        timestamp: new Date(baseMs + offsetMs).toISOString(),
        type,
        payload,
      }),
    );
  };

  emit(0, 'session_meta', {
    id: threadId,
    cwd,
    originator: 'codex_cli_rs',
    cli_version: '0.170.0',
    model_provider: 'openai',
  });
  emit(100, 'turn_context', {
    cwd,
    model: 'gpt-5.4',
    effort: 'high',
    approval_policy: 'on-request',
    sandbox_policy: { type: 'workspace-write' },
  });
  emit(200, 'event_msg', { type: 'task_started', turn_id: 'turn-1' });
  emit(250, 'event_msg', { type: 'user_message', message: CODEX_PROMPT });
  emit(260, 'response_item', {
    type: 'message',
    role: 'user',
    content: [{ type: 'input_text', text: CODEX_PROMPT }],
  });

  // 1. 长思考（含粗体标题与多段分析、连续空行）
  emit(2400, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'Reasoning',
      id: 'r1',
      summary_text: [
        '**排查账单导出慢查询入口**\n\n\n先阅读 `src/export/orders.ts` 与数据库表结构，确认按租户与账期过滤时是否缺少复合索引，导致百万行明细退化为全表扫描。\n\n\n同时检查分页游标在跨月边界的排序稳定性。',
      ],
      raw_content: [],
    },
  });
  emit(2600, 'response_item', {
    type: 'function_call',
    name: 'exec_command',
    call_id: 'call_1',
    arguments: JSON.stringify({ cmd: "sed -n '1,90p' src/export/orders.ts" }),
  });
  emit(3600, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'CommandExecution',
      id: 'call_1',
      command: "sed -n '1,90p' src/export/orders.ts",
      aggregated_output: 'export async function exportOrderLines(tenantId, period, cursor) { ... }',
      exit_code: 0,
      status: 'completed',
      parsed_cmd: [{ type: 'read', cmd: "sed -n '1,90p' src/export/orders.ts", name: 'orders.ts', path: 'src/export/orders.ts' }],
    },
  });
  emit(3620, 'response_item', {
    type: 'function_call_output',
    call_id: 'call_1',
    output: 'Process exited with code 0\nOutput:\nexport async function exportOrderLines(tenantId, period, cursor) { ... }\n',
  });

  // 2. 连续两段思考（合并为一列并显示最新标题）
  emit(5100, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'Reasoning',
      id: 'r2',
      summary_text: [
        '**检查现有表结构**\n\n表上目前只有主键索引，没有覆盖账期过滤列。',
        '**核对复合索引字段顺序**\n\n将 `(tenant_id, period, id)` 组合为复合索引即可同时满足等值过滤与游标排序。',
      ],
      raw_content: [],
    },
  });
  emit(5300, 'response_item', {
    type: 'function_call',
    name: 'exec_command',
    call_id: 'call_2',
    arguments: JSON.stringify({ cmd: "sed -n '1,80p' src/db/schema.sql" }),
  });
  emit(6200, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'CommandExecution',
      id: 'call_2',
      command: "sed -n '1,80p' src/db/schema.sql",
      aggregated_output: 'CREATE TABLE billing_order_lines (...);',
      exit_code: 0,
      status: 'completed',
      parsed_cmd: [{ type: 'read', cmd: "sed -n '1,80p' src/db/schema.sql", name: 'schema.sql', path: 'src/db/schema.sql' }],
    },
  });
  emit(6220, 'response_item', {
    type: 'function_call_output',
    call_id: 'call_2',
    output: 'Process exited with code 0\nOutput:\nCREATE TABLE billing_order_lines (...);\n',
  });

  // 3. 只有粗体标题、没有内文的思考 + 紧接命令使用同一句做说明（去重不重复列）
  emit(7500, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'Reasoning',
      id: 'r3',
      summary_text: ['**验证索引迁移与慢查询执行计划**'],
      raw_content: [],
    },
  });
  emit(7700, 'response_item', {
    type: 'function_call',
    name: 'exec_command',
    call_id: 'call_3',
    arguments: JSON.stringify({ cmd: 'npm run db:explain' }),
  });
  emit(9100, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'CommandExecution',
      id: 'call_3',
      command: 'npm run db:explain',
      aggregated_output: 'Index Scan using idx_order_lines_tenant_period (0.42..12.80)',
      exit_code: 0,
      status: 'completed',
      parsed_cmd: [{ type: 'unknown', cmd: 'npm run db:explain' }],
    },
  });
  emit(9120, 'response_item', {
    type: 'function_call_output',
    call_id: 'call_3',
    output: 'Process exited with code 0\nOutput:\nIndex Scan using idx_order_lines_tenant_period (0.42..12.80)\n',
  });

  // 4. 下一段带内文的思考 + 最后一个测试命令
  emit(10600, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'Reasoning',
      id: 'r4',
      summary_text: [
        '**运行分页导出回归测试**\n\n执行计划已切换为复合索引扫描，最后跑完分页边界单测确认五万条导出耗时。',
      ],
      raw_content: [],
    },
  });
  emit(10900, 'response_item', {
    type: 'function_call',
    name: 'exec_command',
    call_id: 'call_4',
    arguments: JSON.stringify({ cmd: 'npm test -- src/export/orders.test.ts' }),
  });

  if (phase === 'working') {
    return `${lines.join('\n')}\n`;
  }

  emit(12400, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'CommandExecution',
      id: 'call_4',
      command: 'npm test -- src/export/orders.test.ts',
      aggregated_output: 'PASS src/export/orders.test.ts (8 tests)',
      exit_code: 0,
      status: 'completed',
      parsed_cmd: [{ type: 'unknown', cmd: 'npm test -- src/export/orders.test.ts' }],
    },
  });
  emit(12420, 'response_item', {
    type: 'function_call_output',
    call_id: 'call_4',
    output: 'Process exited with code 0\nOutput:\nPASS src/export/orders.test.ts (8 tests)\n',
  });

  if (phase === 'interrupted') {
    emit(13200, 'event_msg', {
      type: 'item_completed',
      item: {
        type: 'Reasoning',
        id: 'r5',
        summary_text: ['**准备整理五万行基准对比报告**\n\n汇总优化前后的查询计划与耗时数据。'],
        raw_content: [],
      },
    });
    emit(13800, 'event_msg', { type: 'turn_aborted', reason: 'interrupted' });
    return `${lines.join('\n')}\n`;
  }

  // phase === 'finished'
  const answer =
    '已完成账单导出慢查询治理：\n\n' +
    '- 为 `billing_order_lines` 新增 `(tenant_id, period, id)` 复合索引，消除全表扫描\n' +
    '- 游标分页在跨月与同秒边界下顺序稳定，8 项回归测试全部通过';
  emit(13500, 'event_msg', {
    type: 'item_completed',
    item: {
      type: 'AgentMessage',
      id: 'm_final',
      content: [{ type: 'Text', text: answer }],
      phase: 'final_answer',
    },
  });
  emit(13800, 'event_msg', { type: 'task_complete', turn_id: 'turn-1' });
  return `${lines.join('\n')}\n`;
}

function buildJsonl(sessionId, cwd, phase) {
  const baseMs = Date.now() - 18_000;
  let seq = 0;
  let parentUuid = null;
  const lines = [];

  const push = (offsetMs, fields) => {
    const uuid = `00000000-0000-4000-8000-${String(++seq).padStart(12, '0')}`;
    lines.push(
      JSON.stringify({
        parentUuid,
        isSidechain: false,
        cwd,
        sessionId,
        uuid,
        timestamp: new Date(baseMs + offsetMs).toISOString(),
        ...fields,
      }),
    );
    parentUuid = uuid;
  };

  const usage = { input_tokens: 1840, output_tokens: 420, cache_read_input_tokens: 32600 };
  const userText = (offsetMs, content) => push(offsetMs, { type: 'user', message: { role: 'user', content } });
  const toolUse = (offsetMs, id, name, input, msgId = `msg_${id}`) =>
    push(offsetMs, {
      type: 'assistant',
      message: {
        role: 'assistant',
        model: 'claude-opus-5-5',
        id: msgId,
        stop_reason: 'tool_use',
        content: [{ type: 'tool_use', id, name, input }],
        usage,
      },
    });
  const toolResult = (offsetMs, id, content, extra = {}) =>
    push(offsetMs, {
      type: 'user',
      message: {
        role: 'user',
        content: [{ type: 'tool_result', tool_use_id: id, content }],
      },
      ...extra,
    });
  const assistantText = (offsetMs, text, stopReason = 'end_turn') =>
    push(offsetMs, {
      type: 'assistant',
      message: {
        role: 'assistant',
        model: 'claude-opus-5-5',
        id: `msg_txt_${seq + 1}`,
        stop_reason: stopReason,
        content: [{ type: 'text', text }],
        usage,
      },
    });

  userText(0, PROMPT);

  if (phase === 'short') {
    toolUse(800, 't1', 'Read', { file_path: 'src/export/orders.ts' });
    toolResult(1900, 't1', 'export async function queryOrderLines(tenantId, period) { ... }');
    toolUse(2400, 't2', 'Grep', { pattern: 'queryOrderLines', path: 'src/' });
    toolResult(3200, 't2', 'src/export/orders.ts:42\nsrc/routes/export.ts:19');
    toolUse(3600, 't3', 'Read', { file_path: 'src/db/schema.sql' });
    toolResult(4800, 't3', 'CREATE TABLE billing_order_lines (...);');
    toolUse(5400, 't4', 'Bash', {
      command: 'psql -f scripts/explain-orders.sql',
      description: '分析账单明细慢查询执行计划',
    });
    return `${lines.join('\n')}\n`;
  }

  // 超过上限（共 11 步：前 7 个读写搜索步骤 + 末尾 4 条连续命令组）
  const earlyFiles = [
    ['t1', 'Read', { file_path: 'src/config/database.ts' }, 'poolMax: 20'],
    ['t2', 'Read', { file_path: 'src/routes/export.ts' }, 'router.get("/billing/export", ...)'],
    ['t3', 'Grep', { pattern: 'billing_order_lines', path: 'src/' }, '3 matches'],
    ['t4', 'Read', { file_path: 'src/export/orders.ts' }, 'SELECT * FROM billing_order_lines ...'],
    ['t5', 'Read', { file_path: 'src/db/schema.sql' }, 'CREATE TABLE billing_order_lines ...'],
    ['t6', 'Read', { file_path: 'src/export/cursor.ts' }, 'export function encodeCursor(...)'],
  ];
  let t = 600;
  for (const [id, name, input, out] of earlyFiles) {
    toolUse(t, id, name, input);
    toolResult(t + 700, id, out);
    t += 1000;
  }
  toolUse(t, 't7', 'Edit', {
    file_path: 'migrations/042_billing_period_idx.sql',
    old_string: '-- indexes',
    new_string: 'CREATE INDEX CONCURRENTLY idx_order_lines_tenant_period\n  ON billing_order_lines (tenant_id, period, id);',
  });
  toolResult(t + 1200, 't7', 'Updated migrations/042_billing_period_idx.sql');
  t += 1500;

  if (phase === 'capped') {
    const cmds = [
      ['c1', 'npm run db:migrate', '应用账单复合索引迁移', true],
      ['c2', 'npm run db:explain', '核对索引扫描执行计划', true],
      ['c3', 'npm test -- src/export/orders.test.ts', '运行账单分页导出单测', true],
      ['c4', 'npm run bench:export -- --rows=50000', '验证五万条明细导出耗时', false],
    ];
    for (const [id, command, description, done] of cmds) {
      toolUse(t, id, 'Bash', { command, description });
      if (done) toolResult(t + 1300, id, 'ok');
      t += 1500;
    }
    return `${lines.join('\n')}\n`;
  }

  if (phase === 'prose') {
    // 4 个已完成步骤后插入一段过渡说明文字，会话仍在工作中（准备写下一段工具）
    lines.length = 0;
    seq = 0;
    parentUuid = null;
    userText(0, PROMPT);
    toolUse(800, 'p1', 'Read', { file_path: 'src/export/orders.ts' });
    toolResult(1900, 'p1', 'SELECT ...');
    toolUse(2300, 'p2', 'Read', { file_path: 'src/db/schema.sql' });
    toolResult(3200, 'p2', 'CREATE TABLE ...');
    toolUse(3600, 'p3', 'Bash', {
      command: 'npm run db:explain',
      description: '分析账单明细慢查询执行计划',
    });
    toolResult(5100, 'p3', 'Seq Scan on billing_order_lines (cost=0.00..48210.00)');
    toolUse(5500, 'p4', 'Edit', {
      file_path: 'migrations/042_billing_period_idx.sql',
      old_string: '-- indexes',
      new_string: 'CREATE INDEX idx_order_lines_tenant_period ON billing_order_lines (tenant_id, period, id);',
    });
    toolResult(6800, 'p4', 'Updated migrations/042_billing_period_idx.sql');
    assistantText(
      7600,
      '已定位慢查询来自 `billing_order_lines` 按租户与账期过滤时触发全表扫描，索引迁移已写入，接下来执行分页回归测试并核对耗时。',
      'tool_use',
    );
    return `${lines.join('\n')}\n`;
  }

  if (phase === 'mixed') {
    // 同时含命令前读档（留在第一层）、命令后紧接读档搜索（收进同组并补写统计）、编辑（断开）、最新命令运行中
    lines.length = 0;
    seq = 0;
    parentUuid = null;
    userText(0, PROMPT);
    toolUse(400, 'm0', 'Read', { file_path: 'src/db/schema.sql' });
    toolResult(1450, 'm0', 'CREATE TABLE billing_order_lines (...);');
    toolUse(1800, 'm1', 'Bash', {
      command: 'npm run db:explain',
      description: '分析账单明细慢查询执行计划',
    });
    toolResult(3200, 'm1', 'Seq Scan on billing_order_lines (cost=0.00..48210.00)');
    toolUse(3500, 'm2', 'Read', { file_path: 'src/export/orders.ts' });
    toolResult(4550, 'm2', 'export async function queryOrderLines(tenantId, period) { ... }');
    toolUse(4850, 'm3', 'Grep', { pattern: 'queryOrderLines', path: 'src/' });
    toolResult(5550, 'm3', 'src/export/orders.ts:42\nsrc/routes/export.ts:19');
    toolUse(5900, 'm4', 'Edit', {
      file_path: 'migrations/042_billing_period_idx.sql',
      old_string: '-- indexes',
      new_string: 'CREATE INDEX CONCURRENTLY idx_order_lines_tenant_period\n  ON billing_order_lines (tenant_id, period, id);',
    });
    toolResult(7100, 'm4', 'Updated migrations/042_billing_period_idx.sql');
    toolUse(7600, 'm5', 'Bash', {
      command: 'psql -f scripts/explain-orders.sql',
      description: '验证复合索引分页执行计划',
    });
    return `${lines.join('\n')}\n`;
  }

  if (phase === 'subagent') {
    lines.length = 0;
    seq = 0;
    parentUuid = null;
    userText(0, PROMPT);
    toolUse(600, 'tu-agent-1', 'Agent', {
      subagent_type: 'Explore',
      description: '核对跨月分页索引与游标稳定性',
      prompt: '检查账单导出慢查询与跨月分页游标在复合索引下的执行计划',
    });
    return `${lines.join('\n')}\n`;
  }

  // phase === 'finished'
  const cmds = [
    ['c1', 'npm run db:migrate', '应用账单复合索引迁移'],
    ['c2', 'npm test -- src/export/orders.test.ts', '运行账单分页导出单测'],
    ['c3', 'npm run bench:export -- --rows=50000', '验证五万条明细导出耗时'],
  ];
  for (const [id, command, description] of cmds) {
    toolUse(t, id, 'Bash', { command, description });
    toolResult(t + 1300, id, 'PASS');
    t += 1500;
  }
  assistantText(
    t + 600,
    '已完成账单导出接口的查询优化：\n\n' +
      '- 新增 `(tenant_id, period, id)` 复合索引，消除大客户月份的全表扫描\n' +
      '- 导出查询改为基于游标稳定分页，避免深分页偏移开销\n' +
      '- 5 万条明细基准耗时由 5.4s 降至 180ms，回归测试全部通过',
  );
  push(t + 1000, { type: 'system', subtype: 'turn_duration', durationMs: 14200, messageCount: 11 });
  return `${lines.join('\n')}\n`;
}

function setRegistryStatus(claudeDir, status) {
  const sessionsDir = path.join(claudeDir, 'sessions');
  if (!fs.existsSync(sessionsDir)) return;
  for (const name of fs.readdirSync(sessionsDir)) {
    if (!name.endsWith('.json')) continue;
    const p = path.join(sessionsDir, name);
    const data = JSON.parse(fs.readFileSync(p, 'utf8'));
    data.status = status;
    data.statusUpdatedAt = Date.now();
    fs.writeFileSync(p, JSON.stringify(data));
  }
}

await run(async ({ backend, eachView }) => {
  const project = await backend.api('POST', '/projects', {
    name: 'billing-service',
    path: backend.dirs.project,
  });

  // 1) Claude 会话（原有自动展开与上限场景）
  const session = await backend.api('POST', '/sessions', {
    projectId: project.id,
    agent: 'claude',
    title: '优化账单导出接口查询延迟',
  });
  await until('会话启动空闲', async () => (await backend.live(session.id))?.cli?.state === 'idle', 60000);
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '一直工作' });
  const liveSession = await until(
    '会话进入工作中并绑定对话记录',
    async () => {
      const cur = await backend.live(session.id);
      return cur?.cli?.state === 'busy' && cur?.agentSessionId ? cur : null;
    },
    25000,
  );
  const agentSessionId = liveSession.agentSessionId;
  await backend.api('PATCH', `/sessions/${session.id}`, { title: '优化账单导出接口查询延迟' });
  await sleep(400);

  const file = path.join(claudeProjectDir(backend.dirs.claude, backend.dirs.project), `${agentSessionId}.jsonl`);
  await until('Claude 记录文件存在', () => fs.existsSync(file));

  // 2) Codex 工作中会话（先写完整轮次以空闲启动，再经「一直工作」进入 busy 并换上进行中 rollout）
  const codexWorkingThread = randomUUID();
  const codexWorkingFile = createCodexRolloutPath(backend.dirs.codex, codexWorkingThread);
  fs.writeFileSync(codexWorkingFile, buildCodexRollout(codexWorkingThread, backend.dirs.project, 'finished'));
  const codexWorking = await backend.api('POST', '/sessions', {
    projectId: project.id,
    agent: 'codex',
    args: ['resume', codexWorkingThread],
    title: '导出慢查询治理',
  });
  await until('Codex 工作中会话启动空闲', async () => (await backend.live(codexWorking.id))?.cli?.state === 'idle', 60000);
  await backend.api('POST', `/sessions/${codexWorking.id}/queue`, { text: '一直工作' });
  await until('Codex 会话进入工作中', async () => (await backend.live(codexWorking.id))?.cli?.state === 'busy', 25000);
  await sleep(300);
  fs.writeFileSync(codexWorkingFile, buildCodexRollout(codexWorkingThread, backend.dirs.project, 'working'));
  await backend.api('PATCH', `/sessions/${codexWorking.id}`, { title: '导出慢查询治理' });

  // 3) Codex 已停止会话（保持 idle，用于测试「做完」与「中断」两种状态）
  const codexIdleThread = randomUUID();
  const codexIdleFile = createCodexRolloutPath(backend.dirs.codex, codexIdleThread);
  fs.writeFileSync(codexIdleFile, buildCodexRollout(codexIdleThread, backend.dirs.project, 'finished'));
  const codexIdle = await backend.api('POST', '/sessions', {
    projectId: project.id,
    agent: 'codex',
    args: ['resume', codexIdleThread],
    title: '导出慢查询治理',
  });
  await until('Codex 静态会话启动空闲', async () => (await backend.live(codexIdle.id))?.cli?.state === 'idle', 60000);
  await backend.api('PATCH', `/sessions/${codexIdle.id}`, { title: '导出慢查询治理' });

  const applyPhase = async (phase, busy = true) => {
    setRegistryStatus(backend.dirs.claude, busy ? 'busy' : 'idle');
    fs.writeFileSync(file, buildJsonl(agentSessionId, backend.dirs.project, phase));
    await until(
      `后端同步状态 ${phase}`,
      async () => {
        const cur = await backend.live(session.id);
        const state = cur?.cli?.state;
        return busy ? state === 'busy' : state === 'idle';
      },
      15000,
    );
  };

  const gotoSessionChat = async (page, view, targetSessionId) => {
    const base = page.url().split('#')[0];
    await page.goto(`${base}#/s/${targetSessionId}`);
    await page.reload();
    await page.waitForSelector('flutter-view', { timeout: 30000 });
    await sleep(950);
    await enableSemantics(page);
    const chatTab = await find(page, '对话', { role: 'button', exact: true, timeout: 2500 }).catch(() => null);
    if (chatTab) {
      await click(page, view, '对话', { role: 'button', exact: true });
      await sleep(500);
    }
  };

  const sanitizeHost = async (page) => {
    await page.context().route('**/api/v1/info', async (route) => {
      const response = await route.fetch();
      const json = await response.json();
      json.host = 'dev-mac';
      await route.fulfill({ response, json });
    });
  };

  if (FINAL_SHOTS) {
    const writeRunningSubagent = () => {
      const subDir = path.join(file.replace(/\.jsonl$/, ''), 'subagents');
      fs.mkdirSync(subDir, { recursive: true });
      const baseMs = Date.now() - 16_000;
      const iso = (offset) => new Date(baseMs + offset).toISOString();
      fs.writeFileSync(
        path.join(subDir, 'agent-sub1.meta.json'),
        JSON.stringify({
          agentType: 'Explore',
          description: '核对跨月分页索引与游标稳定性',
          toolUseId: 'tu-agent-1',
        }),
      );
      const subLines = [
        {
          parentUuid: null,
          isSidechain: true,
          agentId: 'sub1',
          type: 'user',
          message: { role: 'user', content: '检查账单导出慢查询与跨月分页游标在复合索引下的执行计划' },
          uuid: 'sub-u1',
          timestamp: iso(0),
        },
        {
          parentUuid: 'sub-u1',
          isSidechain: true,
          agentId: 'sub1',
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'sub-m1',
            content: [{ type: 'thinking', thinking: '**核对跨月游标过滤条件**\n\n先读导出模块与表结构，再执行查询计划对比。' }],
          },
          uuid: 'sub-a1',
          timestamp: iso(1200),
        },
        {
          parentUuid: 'sub-a1',
          isSidechain: true,
          agentId: 'sub1',
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'sub-m2',
            content: [{ type: 'tool_use', id: 'sub-t1', name: 'Bash', input: { command: 'npm run db:explain', description: '对比旧索引执行计划' } }],
          },
          uuid: 'sub-a2',
          timestamp: iso(2000),
        },
        {
          parentUuid: 'sub-a2',
          isSidechain: true,
          agentId: 'sub1',
          type: 'user',
          message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'sub-t1', content: 'Index Scan (0.42..12.80)' }] },
          uuid: 'sub-r1',
          timestamp: iso(3400),
        },
        {
          parentUuid: 'sub-r1',
          isSidechain: true,
          agentId: 'sub1',
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'sub-m3',
            content: [{ type: 'tool_use', id: 'sub-t2', name: 'Read', input: { file_path: 'src/export/cursor.ts' } }],
          },
          uuid: 'sub-a3',
          timestamp: iso(3800),
        },
        {
          parentUuid: 'sub-a3',
          isSidechain: true,
          agentId: 'sub1',
          type: 'user',
          message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'sub-t2', content: 'export function encodeCursor() {}' }] },
          uuid: 'sub-r2',
          timestamp: iso(4700),
        },
        {
          parentUuid: 'sub-r2',
          isSidechain: true,
          agentId: 'sub1',
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'sub-m4',
            content: [{ type: 'tool_use', id: 'sub-t3', name: 'Edit', input: { file_path: 'src/export/orders.ts', old_string: 'a', new_string: 'b' } }],
          },
          uuid: 'sub-a4',
          timestamp: iso(5100),
        },
        {
          parentUuid: 'sub-a4',
          isSidechain: true,
          agentId: 'sub1',
          type: 'user',
          message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'sub-t3', content: 'updated' }] },
          uuid: 'sub-r3',
          timestamp: iso(6200),
        },
        {
          parentUuid: 'sub-r3',
          isSidechain: true,
          agentId: 'sub1',
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'sub-m5',
            content: [{ type: 'tool_use', id: 'sub-t4', name: 'Bash', input: { command: 'npm test -- src/export/cursor.test.ts', description: '验证跨月游标分页单测' } }],
          },
          uuid: 'sub-a5',
          timestamp: iso(6800),
        },
      ];
      fs.writeFileSync(path.join(subDir, 'agent-sub1.jsonl'), `${subLines.map((l) => JSON.stringify(l)).join('\n')}\n`);
    };

    await eachView(
      async ({ page, view, shoot, check }) => {
        await sanitizeHost(page);
        const has = (text, want) => text.includes(normalize(want));

        // 1. Codex 工作中（电脑／手机 × 浅色／深色）
        await gotoSessionChat(page, view, codexWorking.id);
        await waitText(page, '正在执行 1 条命令');
        await sleep(600);
        const codexText = await screenText(page);
        check(
          '定案 Codex 工作中：命令成组且读屏保留思考标签',
          has(codexText, '正在执行 1 条命令') && has(codexText, '思考：运行分页导出回归测试'),
        );
        await shoot('定案-codex-工作中');

        // 2. Claude Code 读档、编辑、命令混合工作中（电脑／手机 × 浅色／深色）
        fs.rmSync(path.join(file.replace(/\.jsonl$/, ''), 'subagents'), { recursive: true, force: true });
        await applyPhase('mixed', true);
        await gotoSessionChat(page, view, session.id);
        await waitText(page, '正在执行 1 条命令');
        await sleep(600);
        const claudeText = await screenText(page);
        check(
          '定案 Claude 工作中：命令前读档留第一层、命令后读搜并入同组附统计、编辑断开、最新组展开',
          has(claudeText, 'src/db/schema.sql') &&
            has(claudeText, '运行了 1 条命令') &&
            has(claudeText, '读 1') &&
            has(claudeText, '搜 1') &&
            has(claudeText, '042_billing_period_idx.sql') &&
            has(claudeText, '正在执行 1 条命令'),
        );
        await shoot('定案-claude-工作中');

        // 3. 子代理过程页（电脑浅色）
        if (view.id === 'desktop-light') {
          await applyPhase('subagent', true);
          writeRunningSubagent();
          await until(
            '后端发现运行中子代理',
            async () => {
              const res = await backend.api('GET', `/sessions/${session.id}/subagents`).catch(() => null);
              const list = Array.isArray(res) ? res : res?.subagents;
              return Array.isArray(list) && list.length >= 1;
            },
            15000,
          );
          await gotoSessionChat(page, view, session.id);
          await waitText(page, '核对跨月分页索引与游标稳定性');
          await sleep(600);
          const directCard = await find(page, '查看子代理的过程', { role: 'button', exact: false, timeout: 3000 }).catch(() => null);
          if (directCard) {
            await click(page, view, '查看子代理的过程', { role: 'button', exact: false });
          } else {
            const dockBtn = await find(page, '子代理 1 个', { role: 'button', exact: false, timeout: 3000 }).catch(() => null);
            if (dockBtn) {
              await click(page, view, '子代理 1 个', { role: 'button', exact: false });
              await sleep(450);
            }
            await click(page, view, '核对跨月分页索引与游标稳定性，', { role: 'button', exact: false });
          }
          await waitText(page, '验证跨月游标分页单测');
          await sleep(600);
          const subText = await screenText(page);
          check(
            '定案子代理过程页：沿用同一套步骤层级缩进与命令分组',
            has(subText, '运行了 1 条命令') &&
              has(subText, '读 1') &&
              has(subText, '正在执行 1 条命令') &&
              has(subText, '验证跨月游标分页单测'),
          );
          await shoot('定案-子代理过程');
          await page.keyboard.press('Escape');
          await sleep(250);
          fs.rmSync(path.join(file.replace(/\.jsonl$/, ''), 'subagents'), { recursive: true, force: true });
        }
      },
      { open: { hash: `#/s/${codexWorking.id}` } },
    );
    return;
  }

  if (BASELINE) {
    await eachView(
      async ({ page, view, shoot }) => {
        await sanitizeHost(page);

        // 1. 改前 Codex 工作中
        await gotoSessionChat(page, view, codexWorking.id);
        await waitText(page, '核对账单导出慢查询');
        await sleep(700);
        await shoot('00-改前-codex-工作中');

        // 2. 改前 Codex 做完
        fs.writeFileSync(codexIdleFile, buildCodexRollout(codexIdleThread, backend.dirs.project, 'finished'));
        await gotoSessionChat(page, view, codexIdle.id);
        await waitText(page, '已完成账单导出慢查询治理');
        await sleep(700);
        await shoot('00-改前-codex-做完');

        // 3. 改前 Codex 中断（无最终回答，思考全部摊在外面）
        fs.writeFileSync(codexIdleFile, buildCodexRollout(codexIdleThread, backend.dirs.project, 'interrupted'));
        await gotoSessionChat(page, view, codexIdle.id);
        await waitText(page, '已中断本轮对话');
        await sleep(700);
        await shoot('00-改前-codex-已中断');
      },
      { open: { hash: `#/s/${codexWorking.id}` } },
    );
    return;
  }

  await eachView(
    async ({ page, view, shoot, check }) => {
      await sanitizeHost(page);
      const has = (text, want) => text.includes(normalize(want));

      // 1. Claude 工作中（少于上限：3 个前置读搜 + 1 条单命令组展开）
      await applyPhase('short', true);
      await gotoSessionChat(page, view, session.id);
      await waitText(page, '正在执行 1 条命令');
      await sleep(500);
      const shortText = await screenText(page);
      check(
        '工作中少于上限时最新步骤与最新单条命令组自动展开',
        has(shortText, 'src/export/orders.ts') &&
          has(shortText, '正在执行 1 条命令') &&
          has(shortText, '分析账单明细慢查询执行计划'),
      );
      check('少于上限时不出现前面 N 步', !has(shortText, '前面'));
      await shoot('01-工作中-少于上限');

      // 2. Claude 工作中（超过上限：电脑显示「前面 3 步」+ 8 列，手机显示「前面 6 步」+ 5 列）
      await applyPhase('capped', true);
      await gotoSessionChat(page, view, session.id);
      const capLabel = view.mobile ? '前面 6 步' : '前面 3 步';
      await waitText(page, capLabel);
      await sleep(500);
      const cappedText = await screenText(page);
      check(`超过上限时显示「${capLabel}」且不摊开最早步骤`, has(cappedText, capLabel) && !has(cappedText, 'src/config/database.ts'));
      check('展开命令组内的命令计入列数且标题写正在执行 4 条命令', has(cappedText, '正在执行 4 条命令') && has(cappedText, '验证五万条明细导出耗时'));
      await shoot('02-工作中-超过上限');

      await click(page, view, capLabel, { role: 'button', exact: true });
      await waitText(page, 'src/config/database.ts');
      check('点击前面 N 步后列出全部步骤', !has(await screenText(page), capLabel));

      // 3. 步骤之间插入说明文字时保持展开
      await applyPhase('prose', true);
      await gotoSessionChat(page, view, session.id);
      await waitText(page, '已定位慢查询来自');
      await sleep(500);
      const proseText = await screenText(page);
      check('插入过渡说明文字时前一段最新步骤仍保持展开', has(proseText, 'src/export/orders.ts') && has(proseText, '已定位慢查询来自'));
      await shoot('03-步骤之间插入说明');

      // 4. 这一轮结束后自动收成一行
      await applyPhase('finished', false);
      await gotoSessionChat(page, view, session.id);
      await waitText(page, '已完成账单导出接口的查询优化');
      await sleep(500);
      const doneText = await screenText(page);
      check('本轮结束后自动收为一行', !has(doneText, '应用账单复合索引迁移') && has(doneText, '已完成账单导出接口的查询优化'));
      await shoot('04-本轮结束后');

      // 5. Codex 工作中：思考收进步骤清单单行显示、连续思考取最新标题、纯标题去重、手机列数优先留给步骤、点击展开全文
      await gotoSessionChat(page, view, codexWorking.id);
      if (view.mobile) {
        await waitText(page, '运行分页导出回归测试');
        await sleep(500);
        const codexMobileCapText = await screenText(page);
        check(
          'Codex 工作中手机 5 列上限优先保留步骤并收起较早思考至「前面 1 步」',
          has(codexMobileCapText, '前面 1 步') &&
            has(codexMobileCapText, '运行分页导出回归测试') &&
            !has(codexMobileCapText, '排查账单导出慢查询入口') &&
            !has(codexMobileCapText, '最后跑完分页边界单测'),
        );
        await shoot('05-codex-工作中');

        await click(page, view, '前面 1 步', { role: 'button', exact: true });
        await waitText(page, '排查账单导出慢查询入口');
        const unfoldedText = await screenText(page);
        check(
          '点击「前面 1 步」后展开较早思考且单行显示最新标题',
          has(unfoldedText, '排查账单导出慢查询入口') &&
            has(unfoldedText, '核对复合索引字段顺序') &&
            !has(unfoldedText, '检查现有表结构') &&
            !has(unfoldedText, '百万行明细退化为全表扫描'),
        );
      } else {
        await waitText(page, '排查账单导出慢查询入口');
        await sleep(500);
        const codexWorkText = await screenText(page);
        check(
          'Codex 工作中思考收进步骤单行显示且不露出折叠内文',
          has(codexWorkText, '排查账单导出慢查询入口') &&
            has(codexWorkText, '核对复合索引字段顺序') &&
            !has(codexWorkText, '检查现有表结构') &&
            !has(codexWorkText, '百万行明细退化为全表扫描'),
        );
        await shoot('05-codex-工作中');
      }

      // 点击第一列长思考展开全文
      await click(page, view, '排查账单导出慢查询入口', { exact: false });
      await waitText(page, '百万行明细退化为全表扫描');
      await sleep(350);
      check('点击思考列后展开完整正文', has(await screenText(page), '跨月边界的排序稳定性'));
      await shoot('05b-codex-工作中-展开思考');

      // 6. Codex 做完：整段思考与步骤收为一行
      fs.writeFileSync(codexIdleFile, buildCodexRollout(codexIdleThread, backend.dirs.project, 'finished'));
      await gotoSessionChat(page, view, codexIdle.id);
      await waitText(page, '已完成账单导出慢查询治理');
      await sleep(500);
      const codexDoneText = await screenText(page);
      check(
        'Codex 做完后思考与步骤一起收起',
        has(codexDoneText, '已完成账单导出慢查询治理') && !has(codexDoneText, '排查账单导出慢查询入口'),
      );
      await shoot('06-codex-做完');

      // 7. Codex 中断：没有最终回答的一轮，思考也跟着步骤一起收成一行，不再摊在外面
      fs.writeFileSync(codexIdleFile, buildCodexRollout(codexIdleThread, backend.dirs.project, 'interrupted'));
      await gotoSessionChat(page, view, codexIdle.id);
      await waitText(page, '已中断本轮对话');
      await sleep(500);
      const codexAbortText = await screenText(page);
      check(
        'Codex 中断后思考跟着步骤一起收起不外露',
        has(codexAbortText, '已中断本轮对话') &&
          !has(codexAbortText, '排查账单导出慢查询入口') &&
          !has(codexAbortText, '准备整理五万行基准对比报告'),
      );
      await shoot('07-codex-已中断');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
