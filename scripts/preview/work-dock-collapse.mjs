#!/usr/bin/env node
// 工作膠囊步驟與子代理摘要列四視口預覽（電腦 1280×860／手機 390×844 × 淺色／深色）：
// 驗證工作膠囊下方步驟、任務進度與子代理整合收合為單行摘要列：
// 1. 手機端（390×844）預設收合為單行摘要列（高度約 1 列、顯示命令＋任务 1/3＋子代理 2、隱藏下方獨立子代理卡）
// 2. 手機端點擊單行摘要列展開多行明細（命令列＋任务 1/3 進度列＋下方子代理卡），再點擊「收起为单行」收回單行
// 3. 電腦端（1280×860）預設展開多行明細（含第一列右側「收起为单行」按鈕），點擊收回單行並隱藏下方子代理卡，再點擊單行展開
import { appendFileSync, mkdirSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { click, find, nodes, run, sleep, until, waitText } from './kit.mjs';

function findMainTranscript(claudeDir, agentSessionId, projectPath) {
  const projectsDir = join(claudeDir, 'projects');
  const targetFile = agentSessionId ? `${agentSessionId}.jsonl` : null;
  const preferredDir = projectPath ? projectPath.replace(/[^A-Za-z0-9]/g, '-') : null;
  for (const proj of readdirSync(projectsDir)) {
    const pdir = join(projectsDir, proj);
    for (const name of readdirSync(pdir)) {
      if (targetFile && name === targetFile) return join(pdir, name);
    }
  }
  if (preferredDir) {
    const pdir = join(projectsDir, preferredDir);
    for (const name of readdirSync(pdir)) {
      if (name.endsWith('.jsonl')) return join(pdir, name);
    }
  }
  throw new Error(`在 ${projectsDir} 找不到目標會話主對話 ${targetFile ?? '(未提供 agentSessionId)'}`);
}

/// 在假 Claude 主對話寫入 TodoWrite 任務清單與執行中 Bash 命令，並在同目錄 subagents/ 寫入 2 個運行中子代理。
function seedWorkAndSubagents(claudeDir, agentSessionId, projectPath, { seedMain = true } = {}) {
  const mainTranscript = findMainTranscript(claudeDir, agentSessionId, projectPath);
  const now = Date.now();
  const iso = (deltaMs) => new Date(now + deltaMs).toISOString();

  if (seedMain) {
    appendFileSync(
      mainTranscript,
      [
        JSON.stringify({
          parentUuid: null,
          isSidechain: false,
          cwd: projectPath,
          sessionId: agentSessionId,
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'm-todo',
            content: [
              {
                type: 'tool_use',
                id: 'tu-todo',
                name: 'TodoWrite',
                input: {
                  todos: [
                    { content: '梳理单行摘要纯函数', status: 'completed' },
                    { content: '整合收合为单行摘要列', status: 'in_progress' },
                    { content: '完成四视口预览截图验收', status: 'pending' },
                  ],
                },
              },
            ],
          },
          uuid: 'a-todo',
          timestamp: iso(-4_000),
        }),
        JSON.stringify({
          parentUuid: 'a-todo',
          isSidechain: false,
          cwd: projectPath,
          sessionId: agentSessionId,
          type: 'assistant',
          message: {
            role: 'assistant',
            model: 'claude-opus-5-5',
            id: 'm-bash',
            content: [
              {
                type: 'tool_use',
                id: 'tu-bash',
                name: 'Bash',
                input: {
                  command: 'npm run build -- --mode=production',
                  description: '构建前端预览包',
                },
              },
            ],
          },
          uuid: 'a-bash',
          timestamp: iso(-2_000),
        }),
      ].join('\n') + '\n',
    );
  }

  const subDir = join(mainTranscript.replace(/\.jsonl$/, ''), 'subagents');
  mkdirSync(subDir, { recursive: true });
  writeFileSync(
    join(subDir, 'agent-sub1.meta.json'),
    JSON.stringify({ agentType: 'Explore', description: '排查工作区布局' }),
  );
  writeFileSync(
    join(subDir, 'agent-sub1.jsonl'),
    [
      JSON.stringify({
        parentUuid: null,
        isSidechain: true,
        agentId: 'sub1',
        type: 'user',
        message: { role: 'user', content: '排查工作区布局' },
        uuid: 'u-sub1',
        timestamp: iso(-500),
      }),
      JSON.stringify({
        parentUuid: 'u-sub1',
        isSidechain: true,
        agentId: 'sub1',
        type: 'assistant',
        message: {
          role: 'assistant',
          model: 'claude-opus-5-5',
          id: 'm-sub1',
          content: [{ type: 'tool_use', id: 'tu-sub1', name: 'Grep', input: { pattern: 'WorkDock' } }],
        },
        uuid: 'a-sub1',
        timestamp: iso(0),
      }),
    ].join('\n') + '\n',
  );

  writeFileSync(
    join(subDir, 'agent-sub2.meta.json'),
    JSON.stringify({ agentType: 'Plan', description: '核对收合交互状态' }),
  );
  writeFileSync(
    join(subDir, 'agent-sub2.jsonl'),
    [
      JSON.stringify({
        parentUuid: null,
        isSidechain: true,
        agentId: 'sub2',
        type: 'user',
        message: { role: 'user', content: '核对收合交互状态' },
        uuid: 'u-sub2',
        timestamp: iso(-400),
      }),
      JSON.stringify({
        parentUuid: 'u-sub2',
        isSidechain: true,
        agentId: 'sub2',
        type: 'assistant',
        message: {
          role: 'assistant',
          model: 'claude-opus-5-5',
          id: 'm-sub2',
          content: [
            { type: 'tool_use', id: 'tu-sub2', name: 'Read', input: { file_path: 'app/lib/pages/session/work_dock.dart' } },
          ],
        },
        uuid: 'a-sub2',
        timestamp: iso(0),
      }),
    ].join('\n') + '\n',
  );
}

await run(async ({ backend, eachView }) => {
  // 啟動假 Claude 會話並讓其進入「一直工作」狀態。
  const claude = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${claude.id}/queue`, { text: '一直工作' });
  const liveClaude = await until(
    'Claude 進入工作中狀態並寫入對話紀錄',
    async () => {
      const live = await backend.live(claude.id);
      return live?.cli?.state === 'busy' && live?.agentSessionId ? live : null;
    },
    25000,
  );
  await sleep(600);
  seedWorkAndSubagents(backend.dirs.claude, liveClaude.agentSessionId, backend.dirs.project, { seedMain: true });
  await until(
    '後端識別 2 個運行中子代理',
    async () => {
      const res = await backend.api('GET', `/sessions/${claude.id}/subagents`);
      const list = Array.isArray(res) ? res : res?.subagents;
      return Array.isArray(list) && list.filter((a) => a.state === 'running').length === 2 ? list : null;
    },
    6000,
  );

  await eachView(
    async ({ page, view, shoot, check }) => {
      // 每個視口刷新子代理檔案時間戳，確保狀態持續為 running。
      seedWorkAndSubagents(backend.dirs.claude, liveClaude.agentSessionId, backend.dirs.project, { seedMain: false });

      // 電腦版預設落在終端：先切至「对话」視圖。
      await sleep(700);
      const chatTab = await find(page, '对话', { role: 'button', exact: true, timeout: 2500 }).catch(() => null);
      if (chatTab) {
        await click(page, view, '对话', { role: 'button', exact: true });
        await sleep(500);
      }

      if (view.mobile) {
        // 手機端預設收合為單行摘要列。
        await waitText(page, '工作详情已收起：', { timeout: 15000 });
        await sleep(400);
        const collapsedNodes = await nodes(page);
        const summaryNode = collapsedNodes.find((n) => n.label.startsWith('工作详情已收起：'));
        const hasStandaloneSubagents = collapsedNodes.some((n) => n.label.startsWith('子代理 2 个'));
        const hasExpandedTaskSubject = collapsedNodes.some((n) => n.label.includes('整合收合为单行摘要列'));
        const summaryHeight = summaryNode ? summaryNode.bottom - summaryNode.top : 999;
        check(
          '手机端默认收合为单行摘要列（含命令、任务 1/3、子代理 2 且隐藏下方独立子代理卡）',
          Boolean(summaryNode) &&
            summaryNode.label.includes('构建前端预览包') &&
            summaryNode.label.includes('任务 1/3') &&
            summaryNode.label.includes('子代理 2') &&
            !hasStandaloneSubagents &&
            !hasExpandedTaskSubject &&
            summaryHeight <= 48,
          `height=${Math.round(summaryHeight)}, label=${summaryNode?.label ?? 'none'}`,
        );
        await shoot('01-mobile-default-collapsed');

        // 點擊單行摘要列展開為完整多行明細。
        await click(page, view, '工作详情已收起：');
        await waitText(page, '收起为单行', { timeout: 10000 });
        await waitText(page, '整合收合为单行摘要列', { timeout: 10000 });
        await waitText(page, '子代理 2 个', { timeout: 10000 });
        await sleep(350);
        const expandedNodes = await nodes(page);
        check(
          '手机端点击单行后展开命令列、任务进度列与下方子代理分組列',
          expandedNodes.some((n) => n.label === '收起为单行') &&
            expandedNodes.some((n) => n.label.includes('整合收合为单行摘要列')) &&
            expandedNodes.some((n) => n.label.startsWith('子代理 2 个')),
        );
        await shoot('02-mobile-expanded');

        // 點擊「收起为单行」恢復單行摘要列。
        await click(page, view, '收起为单行', { role: 'button', exact: true });
        await waitText(page, '工作详情已收起：', { timeout: 10000 });
        await sleep(300);
        const reCollapsedNodes = await nodes(page);
        check(
          '手机端点击「收起为单行」后恢复单行并隐藏下方独立子代理卡',
          reCollapsedNodes.some((n) => n.label.startsWith('工作详情已收起：')) &&
            !reCollapsedNodes.some((n) => n.label.startsWith('子代理 2 个')),
        );
      } else {
        // 電腦端預設展開多行明細，第一列右側提供「收起为单行」按鈕。
        await waitText(page, '收起为单行', { timeout: 15000 });
        await waitText(page, '整合收合为单行摘要列', { timeout: 10000 });
        await waitText(page, '子代理 2 个', { timeout: 10000 });
        await sleep(400);
        const expandedNodes = await nodes(page);
        check(
          '电脑端默认展开命令列、任务进度列、下方子代理卡并显示「收起为单行」按钮',
          expandedNodes.some((n) => n.label === '收起为单行') &&
            expandedNodes.some((n) => n.label.includes('整合收合为单行摘要列')) &&
            expandedNodes.some((n) => n.label.startsWith('子代理 2 个')) &&
            !expandedNodes.some((n) => n.label.startsWith('工作详情已收起：')),
        );
        await shoot('01-desktop-default-expanded');

        // 點擊「收起为单行」收回單行摘要列。
        await click(page, view, '收起为单行', { role: 'button', exact: true });
        await waitText(page, '工作详情已收起：', { timeout: 10000 });
        await sleep(350);
        const collapsedNodes = await nodes(page);
        const summaryNode = collapsedNodes.find((n) => n.label.startsWith('工作详情已收起：'));
        check(
          '电脑端点击「收起为单行」后收合为单行摘要列并隐藏下方独立子代理卡',
          Boolean(summaryNode) &&
            summaryNode.label.includes('构建前端预览包') &&
            summaryNode.label.includes('任务 1/3') &&
            summaryNode.label.includes('子代理 2') &&
            !collapsedNodes.some((n) => n.label.startsWith('子代理 2 个')),
          `label=${summaryNode?.label ?? 'none'}`,
        );
        await shoot('02-desktop-collapsed');

        // 點擊單行摘要列重新展開。
        await click(page, view, '工作详情已收起：');
        await waitText(page, '收起为单行', { timeout: 10000 });
        await waitText(page, '子代理 2 个', { timeout: 10000 });
        check('电脑端点击单行摘要列后恢复展开状态', true);
      }
    },
    { open: { hash: `#/s/${claude.id}` } },
  );
});
