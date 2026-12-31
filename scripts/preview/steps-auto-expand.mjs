#!/usr/bin/env node
// 对话页工作中自动展开最新步骤的预览与回归验证（电脑／手机 × 浅色／深色）：
// - 01-工作中-少于上限：工作中步骤数未超过上限时直接展开全部步骤。
// - 02-工作中-超过上限：超过电脑 8 列、手机 5 列（含展开命令组内的命令）时顶端收为「前面 N 步」，点击后列出全部。
// - 03-步骤之间插入说明：步骤之后写出过渡说明文字时，最新这一段步骤保持展开不跳动。
// - 04-本轮结束后：当前轮完成后自动收为一行摘要。
// --baseline 模式仅在目前旧版构建上截取同一工作情境的对照图（00-改前对照-工作中）。
import fs from 'node:fs';
import path from 'node:path';
import { click, enableSemantics, find, normalize, run, screenText, sleep, until, waitText } from './kit.mjs';

const BASELINE = process.argv.includes('--baseline');
process.argv = process.argv.filter((arg) => arg !== '--baseline');

const PROMPT = '排查账单导出接口在大客户月份超过 5 秒的原因，补上索引并验证分页查询';

function claudeProjectDir(claudeDir, cwd) {
  return path.join(claudeDir, 'projects', cwd.replace(/[^A-Za-z0-9]/g, '-'));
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
  const session = await backend.api('POST', '/sessions', {
    projectId: project.id,
    agent: 'claude',
    title: '优化账单导出接口查询延迟',
  });
  await until('会话启动空闲', async () => (await backend.live(session.id))?.cli?.state === 'idle', 60000);

  // 通过假 CLI 的「一直工作」进入真实运行中状态并绑定记录文件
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
  await sleep(500);

  const file = path.join(claudeProjectDir(backend.dirs.claude, backend.dirs.project), `${agentSessionId}.jsonl`);
  await until('记录文件存在', () => fs.existsSync(file));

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

  const ensureChatView = async (page, view, reload = false) => {
    if (reload) {
      await page.reload();
      await page.waitForSelector('flutter-view', { timeout: 30000 });
      await sleep(900);
      await enableSemantics(page);
    } else {
      await sleep(600);
    }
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

  if (BASELINE) {
    await applyPhase('short', true);
    await eachView(
      async ({ page, view, shoot }) => {
        await sanitizeHost(page);
        await ensureChatView(page, view, true);
        await waitText(page, '排查账单导出接口');
        await sleep(900);
        await shoot('00-改前对照-工作中');
      },
      { open: { hash: `#/s/${session.id}` } },
    );
    return;
  }

  await eachView(
    async ({ page, view, shoot, check }) => {
      await sanitizeHost(page);
      const has = (text, want) => text.includes(normalize(want));

      // 1. 工作中（少于上限：4 步直接展开）
      await applyPhase('short', true);
      await ensureChatView(page, view, true);
      await waitText(page, '分析账单明细慢查询执行计划');
      await sleep(500);
      const shortText = await screenText(page);
      check('工作中少于上限时最新步骤自动展开', has(shortText, 'src/export/orders.ts') && has(shortText, '分析账单明细慢查询执行计划'));
      check('少于上限时不出现前面 N 步', !has(shortText, '前面'));
      await shoot('01-工作中-少于上限');

      // 2. 工作中（超过上限：电脑显示「前面 3 步」+ 8 列，手机显示「前面 6 步」+ 5 列）
      await applyPhase('capped', true);
      await ensureChatView(page, view, true);
      const capLabel = view.mobile ? '前面 6 步' : '前面 3 步';
      await waitText(page, capLabel);
      await sleep(500);
      const cappedText = await screenText(page);
      check(`超过上限时显示「${capLabel}」且不摊开最早步骤`, has(cappedText, capLabel) && !has(cappedText, 'src/config/database.ts'));
      check('展开命令组内的命令计入列数', has(cappedText, '验证五万条明细导出耗时'));
      await shoot('02-工作中-超过上限');

      // 点击「前面 N 步」展开全部
      await click(page, view, capLabel, { role: 'button', exact: true });
      await waitText(page, 'src/config/database.ts');
      check('点击前面 N 步后列出全部步骤', !has(await screenText(page), capLabel));

      // 3. 步骤之间插入说明文字时保持展开
      await applyPhase('prose', true);
      await ensureChatView(page, view, true);
      await waitText(page, '已定位慢查询来自');
      await sleep(500);
      const proseText = await screenText(page);
      check('插入过渡说明文字时前一段最新步骤仍保持展开', has(proseText, 'src/export/orders.ts') && has(proseText, '已定位慢查询来自'));
      await shoot('03-步骤之间插入说明');

      // 4. 这一轮结束后自动收成一行
      await applyPhase('finished', false);
      await ensureChatView(page, view, true);
      await waitText(page, '已完成账单导出接口的查询优化');
      await sleep(500);
      const doneText = await screenText(page);
      check('本轮结束后自动收为一行', !has(doneText, '应用账单复合索引迁移') && has(doneText, '已完成账单导出接口的查询优化'));
      await shoot('04-本轮结束后');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
