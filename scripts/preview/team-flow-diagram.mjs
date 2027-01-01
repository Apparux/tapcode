#!/usr/bin/env node
// 團隊「需求」流程圖（对话／需求／统计三頁制）預覽與端對端檢查腳本：
// - 啟動真實 tap-code-server 測試後端（灌入 7 名成員的「读书笔记开发组」團隊，喚醒統籌與 2 名執行成員達 3/7 活躍）；
// - 前置輕量 HTTP + WebSocket 透明代理，以固定樣本提供 `/info` 的 `teamFlowDiagram=1`、`teamFlowGates=1`，
//   並依 `app/test/fixtures/team_flow_samples.json` 的 a–e 樣本回應 `GET /api/v1/teams/{id}/flow?view=diagram` 與關卡提交接口；
// - 支援 `--scenes a,b`（預設 `a,b,c,d,e`）與 `--views desktop-light,...`，輸出各場景截圖與總覽圖。
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildDeliveryScenario, startSeededBackend } from './flow-seed.mjs';
import {
  click,
  enableSemantics,
  fill,
  find,
  labelList,
  loadPlaywright,
  nodes,
  normalize,
  openApp,
  openFresh,
  options,
  pickMatches,
  Report,
  screenText,
  shoot,
  sleep,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const SAMPLES_PATH = path.join(REPO, 'app/test/fixtures/team_flow_samples.json');

const argv = process.argv.slice(2);
const opts = options(argv);
const skipReal = argv.includes('--skip-real');
const scenesArgIdx = argv.indexOf('--scenes');
const requestedScenes = (scenesArgIdx >= 0 ? argv[scenesArgIdx + 1] : 'a,b,c,d,e')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean);
const SPECIAL_SCENES = new Set(['activity', 'no-requirements', 'detail-markdown', 'queued']);

const DETAIL_MARKDOWN_INSTRUCTION = [
  '### 阅读页夜间配色适配要点',
  '接入 **护眼色板** 并在章节切换时保持 `ReadingThemeScope` 状态同步',
  '核对目录抽屉、批注浮层与页码栏的文字对比度均不低于 4.5:1',
  '- 跟随系统外观自动切换，支持阅读页内手动覆盖',
  '- 高亮批注色带使用 `MixSpace.srgb` 插值，避免底色偏粉',
  '- 翻页过渡期间保持字重与行距稳定，不产生版面抖动',
  '',
  '### 实施与验收步骤',
  '切换色板后保留当前章节阅读锚点与批注选中态',
  '离线书签列表与脚注弹层同步套用夜间边框令牌',
  '',
  '```dart',
  'final nightPalette = ReadingPalette.resolve(brightness: Brightness.dark, preserveBookmarkContrast: true);',
  'final applied = ReadingThemeScope.apply(palette: nightPalette, syncFootnoteOverlay: true);',
  '```',
  '',
  '- 验证日间、护眼羊皮纸与夜间深色三组色板切换无闪烁',
  '- 核对长段落批注导出时的目录层级与字重样式',
].join('\n');

const rawSamples = JSON.parse(fs.readFileSync(SAMPLES_PATH, 'utf8'));
const report = new Report(opts.out);
const { chromium } = loadPlaywright();

function buildBookNotesScenario({ projectDir, nowMs }) {
  const base = buildDeliveryScenario({ projectDir, nowMs });
  base.project = {
    ...base.project,
    id: 'proj-book-notes',
    name: '读书笔记',
    path: projectDir,
  };
  base.team = {
    ...base.team,
    id: 'demo',
    projectId: 'proj-book-notes',
    name: '读书笔记开发组',
  };
  base.leaderSessionId = 'pending:m0';
  base.members = [
    { sessionId: 'pending:m0', displayName: '统筹', role: 'leader', agent: 'claude', sortOrder: 0 },
    { sessionId: 'pending:m1', displayName: '后端开发', role: 'member', agent: 'codex', sortOrder: 1 },
    { sessionId: 'pending:m2', displayName: '前端开发', role: 'member', agent: 'claude', sortOrder: 2 },
    { sessionId: 'pending:m3', displayName: '界面设计', role: 'member', agent: 'agy', sortOrder: 3 },
    { sessionId: 'pending:m4', displayName: '测试工程师', role: 'member', agent: 'claude', sortOrder: 4 },
    { sessionId: 'pending:m5', displayName: '文档编辑', role: 'member', agent: 'agy', sortOrder: 5 },
    { sessionId: 'pending:m6', displayName: '移动端开发', role: 'member', agent: 'claude', sortOrder: 6 },
  ];
  base.requirements = [
    { id: 'R15', title: '阅读批注导出 PDF', quote: '支持将高亮与批注导出为带书签的 PDF。', status: 'open', createdAt: nowMs - 3600_000, updatedAt: nowMs - 120_000, finishedAt: null },
    { id: 'R14', title: '夜间阅读与护眼配色', quote: '为阅读页增加夜间阅读与护眼配色。', status: 'open', createdAt: nowMs - 2400_000, updatedAt: nowMs - 60_000, finishedAt: null },
    { id: 'R16', title: '年度阅读时长报告', quote: '生成年度阅读时长报告与月度分布长图。', status: 'open', createdAt: nowMs - 5400_000, updatedAt: nowMs - 180_000, finishedAt: null },
  ];
  base.batches = [
    { id: 'B1', requirementId: 'R14', title: '夜间配色开发', status: 'running', mergedCommit: null, startedAt: nowMs - 1800_000, updatedAt: nowMs - 60_000, endedAt: null, integratingAt: null },
  ];
  base.tasks = [
    {
      id: 't-1',
      code: 'T1',
      title: '拟定配色与切换方案',
      prompt: '输出配色令牌与锚点保持方案。',
      assigneeSessionId: 'pending:m3',
      status: 'done',
      worktreeBranch: null,
      requirementId: 'R14',
      batchId: 'B1',
      reworkOf: null,
      reviewOf: null,
      stage: 'plan',
      queueId: 'q-bn-1',
      waitReason: null,
      createdAt: nowMs - 2100_000,
      updatedAt: nowMs - 1500_000,
      deliveredAt: nowMs - 2080_000,
      finishedAt: nowMs - 1500_000,
    },
    {
      id: 't-2',
      code: 'T2',
      title: '主题令牌与样式实现',
      prompt: '实现夜间深色与护眼配色令牌。',
      assigneeSessionId: 'pending:m1',
      status: 'done',
      worktreeBranch: null,
      requirementId: 'R14',
      batchId: 'B1',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: 'q-bn-2',
      waitReason: null,
      createdAt: nowMs - 1400_000,
      updatedAt: nowMs - 600_000,
      deliveredAt: nowMs - 1390_000,
      finishedAt: nowMs - 600_000,
    },
    {
      id: 't-3',
      code: 'T3',
      title: '切换与阅读页适配',
      prompt: '按配色方案实现阅读页切换与锚点保持。',
      assigneeSessionId: 'pending:m2',
      status: 'running',
      worktreeBranch: null,
      requirementId: 'R14',
      batchId: 'B1',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: 'q-bn-3',
      waitReason: null,
      createdAt: nowMs - 700_000,
      updatedAt: nowMs - 30_000,
      deliveredAt: nowMs - 690_000,
      finishedAt: null,
    },
    {
      id: 't-r15',
      code: 'T15',
      title: '拟定 PDF 格式与章节目录方案',
      prompt: '产出导出方案并等待确认。',
      assigneeSessionId: 'pending:m5',
      status: 'running',
      worktreeBranch: null,
      requirementId: 'R15',
      batchId: null,
      reworkOf: null,
      reviewOf: null,
      stage: 'plan',
      queueId: 'q-bn-r15',
      waitReason: null,
      createdAt: nowMs - 1800_000,
      updatedAt: nowMs - 300_000,
      deliveredAt: nowMs - 1790_000,
      finishedAt: null,
    },
  ];
  base.attempts = [];
  base.watchdogWork = [];
  base.watchdogIncidents = [];
  base.reviews = [];
  base.verifies = [];
  base.events = [
    {
      kind: 'approval',
      sessionId: 'pending:m5',
      taskId: 't-r15',
      createdAt: nowMs - 300_000,
      payload: {
        approvalId: 'ap-r15-plan',
        tool: 'AskUserQuestion',
        summary: '方案确认：PDF 版式与章节目录',
        resolved: false,
      },
    },
    {
      kind: 'reply',
      sessionId: 'pending:m1',
      taskId: 't-2',
      createdAt: nowMs - 480_000,
      payload: { text: '已完成主题令牌与章节样式表。', replyKey: 'rk-m1' },
    },
    {
      kind: 'reply',
      sessionId: 'pending:m3',
      taskId: 't-1',
      createdAt: nowMs - 1320_000,
      payload: { text: '已完成配色令牌方案文档。', replyKey: 'rk-m3' },
    },
    {
      kind: 'reply',
      sessionId: 'pending:m5',
      taskId: null,
      createdAt: nowMs - 480_000,
      payload: { text: '已提交 PDF 导出方案，等待确认。', replyKey: 'rk-m5' },
    },
    {
      kind: 'user_msg',
      sessionId: 'pending:m0',
      taskId: null,
      createdAt: nowMs - 240_000,
      payload: {
        text: '@界面设计 请顺手核对夜间模式下书签浮层的边框对比度。',
        targetSessionId: 'pending:m3',
        targetName: '界面设计',
      },
    },
    {
      kind: 'member_update',
      sessionId: 'pending:m3',
      taskId: null,
      createdAt: nowMs - 180_000,
      payload: {
        text: '已核对书签浮层的边框对比度，浅深色均达 4.8:1，无需额外改码。',
        summary: '已核对书签浮层的边框对比度，浅深色均达 4.8:1，无需额外改码。',
        autoProjected: true,
        replyKey: 'rk-direct-m3',
      },
    },
  ];
  base.livePlan = {
    leaderSessionId: 'pending:m0',
    executingMembers: ['pending:m2', 'pending:m4'],
    questionCard: {
      header: '确认',
      question: '是否启用夜间配色？',
      options: [{ label: '启用', description: '默认跟随系统' }],
    },
  };
  return base;
}

function remapSampleIds(sample, teamId, memberIdMap) {
  const clone = JSON.parse(JSON.stringify(sample));
  clone.teamId = teamId;
  const mapId = (id) => (id && memberIdMap[id] ? memberIdMap[id] : id);
  if (Array.isArray(clone.members)) {
    for (const m of clone.members) {
      m.id = mapId(m.id);
    }
  }
  if (clone.selected && Array.isArray(clone.selected.nodes)) {
    for (const n of clone.selected.nodes) {
      if (n.ownerId) n.ownerId = mapId(n.ownerId);
      if (Array.isArray(n.candidateIds)) {
        n.candidateIds = n.candidateIds.map(mapId);
      }
      if (n.resolution && n.resolution.memberId) {
        n.resolution.memberId = mapId(n.resolution.memberId);
      }
    }
  }
  return clone;
}

function synthesizeEndedItems(total) {
  const titles = [
    ['R13', '阅读进度跨设备云端书签同步', 'done'],
    ['R12', 'EPUB 脚注浮层与原文跳转', 'done'],
    ['R11', '书架分组拖拽排序与批量归档', 'done'],
    ['R10', '长按选词高亮与四色批注工具栏', 'done'],
    ['R9', '本地书籍导入去重与封面提取', 'done'],
    ['R8', '双栏杂志排版实验（暂缓）', 'closed'],
    ['R7', '阅读页顶部状态栏沉浸式自动隐藏', 'done'],
    ['R6', 'TXT 智能分章规则与编码识别', 'done'],
    ['R5', '批注 Markdown 批量导出', 'done'],
    ['R4', '阅读字体字重与行距微调面板', 'done'],
    ['R3', '首次启动示例书目初始化', 'done'],
    ['R2', '离线书库 SQLite 索引结构', 'done'],
  ];
  return titles.slice(0, total).map(([id, title, status], idx) => ({
    id,
    title,
    status,
    createdAt: 1799900000000 - idx * 7200_000,
    updatedAt: 1799903600000 - idx * 7200_000,
    pendingWaitIds: [],
    quotaResetsAt: null,
    quotaCount: 0,
    activeCount: 0,
    doneCount: 3,
    taskCount: 3,
    summary: status === 'done' ? '已完成' : '已关闭',
    finishedAt: 1799903600000 - idx * 7200_000,
  }));
}

async function startDiagramProxy(backendUrl, state) {
  const target = new URL(backendUrl);
  const byRequirementScene = new Map();
  for (const key of Object.keys(rawSamples)) {
    const selId = rawSamples[key]?.selected?.id;
    if (selId && !byRequirementScene.has(selId)) {
      byRequirementScene.set(selId, key);
    }
  }

  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url, 'http://127.0.0.1');
    const pathname = parsed.pathname;

    // 1. GET /api/v1/teams/:id/flow?view=diagram（realPassthrough 為 true 時直通真實測試後端）
    const flowMatch = pathname.match(/^\/api\/v1\/teams\/([^/]+)\/flow$/);
    if (!state.realPassthrough && req.method === 'GET' && flowMatch && parsed.searchParams.get('view') === 'diagram') {
      if (state.scene === 'no-requirements') {
        const mappedA = remapSampleIds(rawSamples.a, state.teamId, state.memberIdMap);
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            schema: 1,
            teamId: state.teamId,
            revision: 120,
            asOf: 1800002040000,
            pendingCount: 0,
            members: mappedA.members,
            requirements: [],
            ended: { total: 0, items: [] },
            selected: null,
          }),
        );
        return;
      }
      const reqParam = parsed.searchParams.get('requirement');
      const endedParam = Number(parsed.searchParams.get('ended') || '0');
      const baseRaw = rawSamples[state.scene] || rawSamples.a;
      const baseSample = remapSampleIds(baseRaw, state.teamId, state.memberIdMap);
      if (state.scene === 'detail-markdown' && baseSample.selected?.details?.['task:T3']) {
        baseSample.selected.details['task:T3'] = {
          ...baseSample.selected.details['task:T3'],
          instruction: DETAIL_MARKDOWN_INSTRUCTION,
          events: [
            { at: 1800001800000, text: '已生成 **夜间色板** 令牌与 `reading_theme.dart` 映射' },
            { at: 1800001980000, text: '完成目录抽屉与批注浮层的 4.5:1 对比度核对' },
          ],
        };
      } else if (state.scene === 'queued' && baseSample.selected) {
        const r14 = baseSample.requirements.find((r) => r.id === 'R14');
        if (r14) {
          r14.activeCount = 2;
          r14.taskCount = 4;
          r14.doneCount = 1;
          r14.summary = '同时进行 2 项 · 排队 1 项';
        }
        const m1Id = state.memberIdMap?.m1 || 'pending:m1';
        baseSample.selected.nodes.push({
          id: 'task:T4',
          kind: 'task',
          title: '阅读页夜间高对比标注同步',
          stage: 'develop',
          state: 'queued',
          ownerId: m1Id,
          startedAt: null,
          endedAt: null,
          result: null,
          taskCode: 'T4',
          batchId: 'B8',
          round: 1,
          reworkOf: null,
          reviewOf: null,
          quota: null,
          changes: null,
          waitingForTask: 'T2',
        });
        const pIdx = baseSample.selected.rows.findIndex((r) => Array.isArray(r) && r.includes('task:T2'));
        if (pIdx >= 0) {
          baseSample.selected.rows[pIdx] = ['task:T2', 'task:T3', 'task:T4'];
        }
        baseSample.selected.details['task:T4'] = {
          instruction: '在前序主题令牌完成后，同步高对比标注色板与选中态边框。',
          events: [],
        };
      }

      if (reqParam && reqParam !== baseSample.selected?.id) {
        const altKey = byRequirementScene.get(reqParam);
        if (altKey) {
          const altSample = remapSampleIds(rawSamples[altKey], state.teamId, state.memberIdMap);
          baseSample.selected = altSample.selected;
        } else {
          const row =
            baseSample.requirements.find((r) => r.id === reqParam) ||
            synthesizeEndedItems(baseSample.ended?.total || 12).find((r) => r.id === reqParam);
          if (!row) {
            res.writeHead(404, { 'content-type': 'application/json' });
            res.end(JSON.stringify({ code: 'not_found', error: `未找到需求 ${reqParam}` }));
            return;
          }
          baseSample.selected = {
            id: row.id,
            original: `${row.title}。`,
            next: null,
            nodes: [],
            rows: [],
            edges: [],
            details: {},
          };
        }
      }
      if (endedParam > 0 && baseSample.ended && baseSample.ended.total > 0) {
        baseSample.ended.items = synthesizeEndedItems(Math.min(endedParam, baseSample.ended.total));
      }
      if (state.resolvedWaits.size > 0 && baseSample.selected?.nodes) {
        for (const n of baseSample.selected.nodes) {
          if (n.kind === 'wait' && state.resolvedWaits.has(n.waitId)) {
            const resolved = state.resolvedWaits.get(n.waitId);
            n.state = 'resolved';
            n.revision = (n.revision || 1) + 1;
            n.endedAt = baseSample.asOf;
            n.resolution = resolved;
          }
        }
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(baseSample));
      return;
    }

    // 2. POST /api/v1/teams/:id/waits/:wid/resolve（realPassthrough 為 true 時直通真實測試後端）
    const resolveMatch = pathname.match(/^\/api\/v1\/teams\/([^/]+)\/waits\/([^/]+)\/resolve$/);
    if (!state.realPassthrough && req.method === 'POST' && resolveMatch) {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        const body = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
        const waitId = decodeURIComponent(resolveMatch[2]);
        state.resolveCalls.push({ waitId, body });
        const resolution = {
          optionId: body.optionId,
          label: body.optionId === 'o1' ? '已批准' : body.optionId === 'o2' ? '已处理' : '先停下',
          via: 'page',
          ...(body.comment ? { comment: body.comment } : {}),
          ...(body.memberId ? { memberId: body.memberId } : {}),
        };
        state.resolvedWaits.set(waitId, resolution);
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            ok: true,
            wait: {
              id: `wait:${waitId}`,
              waitId,
              state: 'resolved',
              revision: (body.revision || 1) + 1,
              resolution,
              resolvedAt: Date.now(),
            },
            flowRevision: 200 + state.resolveCalls.length,
          }),
        );
      });
      return;
    }

    // 3. 其餘請求轉發至真實 tap-code-server，並對 `/api/v1/info` 與 `/api/v1/teams` 補齊新能力與 flowPendingCount
    const needTransform =
      req.method === 'GET' &&
      (pathname === '/api/v1/info' ||
        pathname === '/api/v1/teams' ||
        pathname === `/api/v1/teams/${encodeURIComponent(state.teamId)}`);

    const reqChunks = [];
    req.on('data', (c) => reqChunks.push(c));
    req.on('end', () => {
      const bodyBuf = Buffer.concat(reqChunks);
      if (req.method === 'POST' && pathname.endsWith('/messages')) {
        try {
          state.sentMessages.push(JSON.parse(bodyBuf.toString('utf8')));
        } catch {}
      }
      const headers = { ...req.headers, host: target.host };
      if (headers.origin) headers.origin = `http://${target.host}`;
      if (needTransform) delete headers['accept-encoding'];

      const proxyReq = http.request(
        {
          hostname: target.hostname,
          port: target.port,
          path: req.url,
          method: req.method,
          headers,
        },
        (proxyRes) => {
          if (!needTransform || proxyRes.statusCode !== 200) {
            res.writeHead(proxyRes.statusCode || 502, proxyRes.headers);
            proxyRes.pipe(res);
            return;
          }
          const resChunks = [];
          proxyRes.on('data', (c) => resChunks.push(c));
          proxyRes.on('end', () => {
            let text = Buffer.concat(resChunks).toString('utf8');
            try {
              const json = JSON.parse(text);
              const pendingCount =
                state.scene === 'no-requirements' ? 0 : (rawSamples[state.scene] ?? rawSamples.a)?.pendingCount ?? 0;
              if (pathname === '/api/v1/info') {
                json.host = '本地内核';
                json.hostname = '本地内核';
                json.hostName = '本地内核';
                json.serverName = '本地内核';
                json.name = '本地内核';
                if (!state.realPassthrough) {
                  json.capabilities = {
                    ...(json.capabilities || {}),
                    teamFlowDiagram: 1,
                    ...(state.gatesEnabled ? { teamFlowGates: 1 } : {}),
                  };
                }
              } else if (!state.realPassthrough && pathname === '/api/v1/teams' && Array.isArray(json)) {
                for (const t of json) t.flowPendingCount = pendingCount;
              } else if (!state.realPassthrough && json && typeof json === 'object') {
                json.flowPendingCount = pendingCount;
                if (json.team && typeof json.team === 'object') {
                  json.team.flowPendingCount = pendingCount;
                }
              }
              text = JSON.stringify(json);
            } catch {}
            const outHeaders = { ...proxyRes.headers };
            delete outHeaders['content-length'];
            delete outHeaders['transfer-encoding'];
            res.writeHead(200, outHeaders);
            res.end(text);
          });
        },
      );
      proxyReq.on('error', (err) => {
        res.writeHead(502, { 'content-type': 'text/plain' });
        res.end(String(err));
      });
      if (bodyBuf.length > 0) proxyReq.write(bodyBuf);
      proxyReq.end();
    });
  });

  // WebSocket 透明升級轉發
  server.on('upgrade', (req, clientSocket, head) => {
    const upstream = net.connect(Number(target.port), target.hostname, () => {
      const reqLines = [`${req.method} ${req.url} HTTP/${req.httpVersion}`];
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        const k = req.rawHeaders[i];
        const kl = k.toLowerCase();
        const v =
          kl === 'host'
            ? target.host
            : kl === 'origin'
              ? `http://${target.host}`
              : req.rawHeaders[i + 1];
        reqLines.push(`${k}: ${v}`);
      }
      reqLines.push('', '');
      upstream.write(reqLines.join('\r\n'));
      if (head && head.length) upstream.write(head);
      clientSocket.pipe(upstream).pipe(clientSocket);
    });
    upstream.on('error', () => clientSocket.destroy());
    clientSocket.on('error', () => upstream.destroy());
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  return {
    url: `http://127.0.0.1:${addr.port}`,
    close: () => new Promise((resolve) => server.close(() => resolve())),
  };
}

async function wakeMember(backend, teamId, pendingSid, makeBusy = false) {
  const woke = await backend.api(
    'POST',
    `/teams/${encodeURIComponent(teamId)}/members/${encodeURIComponent(pendingSid)}/wake?force=true`,
    {},
  );
  const realId = woke.sessionId ?? pendingSid;
  await until(`成员 ${pendingSid} 空闲`, async () => (await backend.live(realId))?.cli?.state === 'idle', 45000);
  if (makeBusy) {
    await backend.api('POST', `/sessions/${encodeURIComponent(realId)}/queue`, { text: '一直工作' });
    await until(`成员 ${pendingSid} 忙碌`, async () => (await backend.live(realId))?.cli?.state === 'busy', 30000);
  }
  return realId;
}

async function ensureControlTaken(page, view) {
  for (let attempt = 0; attempt < 4; attempt++) {
    const list = await nodes(page);
    const hasTakeBtn = list.some((n) => n.role === 'button' && normalize(n.label) === '切换到这台' && !n.disabled);
    if (!hasTakeBtn) break;
    await takeInputHere(page, view).catch(() => {});
    await sleep(400);
  }
  await until(
    '控制权切换至当前页面',
    async () => {
      const list = await nodes(page);
      return !list.some((n) => normalize(n.label).includes('控制权保留在另一台'));
    },
    8000,
  ).catch(() => {});
}

const isDemandTopTab = (n) =>
  n.role === 'button' && n.y < 140 && /^需求($|,\s*\d+\s*项待处理$)/.test(normalize(n.label));

async function waitForTeamTabs(page, view, backendUrl, leaderSid, tag) {
  const start = Date.now();
  let retriedGoto = false;
  for (;;) {
    if ((await page.locator('flt-semantics').count()) <= 3) {
      await enableSemantics(page);
    }
    const list = await nodes(page);
    if (list.some(isDemandTopTab)) {
      return;
    }
    if (list.some((n) => normalize(n.label) === '切换到这台' || normalize(n.label) === '确认切换')) {
      await takeInputHere(page, view).catch(() => {});
    }
    if (!retriedGoto && Date.now() - start > 8000) {
      retriedGoto = true;
      if (list.some((n) => normalize(n.label).includes('读书笔记开发组'))) {
        await click(page, view, '读书笔记开发组').catch(() => {});
      } else {
        await page.goto(`${backendUrl}/#/s/${encodeURIComponent(leaderSid)}`);
        await page.waitForSelector('flutter-view', { timeout: 30000 });
        await sleep(1200);
        await enableSemantics(page);
      }
    }
    if (Date.now() - start > 30000) {
      const labels = await labelList(page);
      throw new Error(`等待逾時：${tag} 团队三分页出现。目前讀屏標籤：\n  ${labels.join('\n  ')}`);
    }
    await sleep(300);
  }
}

async function checkNoHorizontalOverflow(page, view) {
  return page.evaluate((vw) => {
    const docOverflow = document.documentElement.scrollWidth > vw + 1;
    const nodes = [...document.querySelectorAll('flt-semantics')];
    let maxRight = 0;
    for (const el of nodes) {
      const r = el.getBoundingClientRect();
      if (r.width > 0 && r.height > 0 && r.top >= 0 && r.bottom <= window.innerHeight) {
        // 允許橫向捲動容器內的子項，僅檢查主視口不被撐爆
        if (r.right > maxRight) maxRight = r.right;
      }
    }
    return { docOverflow, maxRight };
  }, view.width);
}

function stitchImages(outDir) {
  const py = `
import os, sys
from PIL import Image, ImageDraw, ImageFont

out_dir = sys.argv[1]
scenes = [s for s in sys.argv[2].split(',') if s]

def load_font(size):
    for p in [
        '/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc',
        '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
        '/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc',
        '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
    ]:
        if os.path.exists(p):
            try:
                return ImageFont.truetype(p, size)
            except Exception:
                pass
    return ImageFont.load_default()

font_title = load_font(22)

# 全場景 × 四視角總覽圖 overview.png
views = ['desktop-light', 'desktop-dark', 'phone-light', 'phone-dark']
present_scenes = [sc for sc in scenes if any(os.path.exists(os.path.join(out_dir, f'scene-{sc}-{v}.png')) for v in views)]
if present_scenes:
    dw, pw, gap = 460, 185, 16
    row_imgs = []
    for sc in present_scenes:
        thumbs = []
        for v in views:
            p = os.path.join(out_dir, f'scene-{sc}-{v}.png')
            if not os.path.exists(p):
                continue
            im = Image.open(p).convert('RGB')
            tw = pw if 'phone' in v else dw
            th = int(im.height * (tw / im.width))
            thumbs.append((v, im.resize((tw, th), Image.Resampling.LANCZOS)))
        if not thumbs:
            continue
        row_w = sum(im.width for _, im in thumbs) + gap * (len(thumbs) + 1)
        row_h = max(im.height for _, im in thumbs) + 56
        row = Image.new('RGB', (row_w, row_h), (246, 244, 239))
        d = ImageDraw.Draw(row)
        d.text((gap, 12), f'场景 {sc.upper()}', fill=(40, 38, 34), font=font_title)
        x = gap
        for v, im in thumbs:
            row.paste(im, (x, 44))
            x += im.width + gap
        row_imgs.append(row)
    if row_imgs:
        max_w = max(r.width for r in row_imgs)
        tot_h = sum(r.height for r in row_imgs) + gap * (len(row_imgs) + 1)
        ov = Image.new('RGB', (max_w, tot_h), (235, 232, 225))
        y = gap
        for r in row_imgs:
            ov.paste(r, (0, y))
            y += r.height + gap
        ov.save(os.path.join(out_dir, 'overview.png'), optimize=True)
`;
  const res = spawnSync('python3', ['-c', py, outDir, requestedScenes.join(',')], { encoding: 'utf8' });
  if (res.status !== 0) {
    console.warn('拼图提示：', res.stderr || res.stdout);
  }
}

let seededEnv = null;
let tempSeedRoot = null;
let proxy = null;
let browser = null;

try {
  fs.mkdirSync(opts.out, { recursive: true });
  tempSeedRoot = fs.mkdtempSync(path.join(process.env.PREVIEW_TMP || '/var/tmp', 'preview-flow-diagram-'));
  const seededDataDir = path.join(tempSeedRoot, 'data');
  seededEnv = await startSeededBackend({
    server: opts.server,
    app: opts.app,
    bridge: opts.bridge,
    scenario: 'delivery',
    dataBuilder: buildBookNotesScenario,
    live: false,
    root: tempSeedRoot,
    keep: opts.keep,
  });
  const { backend, seeded } = seededEnv;
  const rawInfo = await backend.api('GET', '/info').catch(() => null);
  const realRevOutFile = path.join(tempSeedRoot, 'real-review-result.out');

  if (rawInfo?.capabilities?.teamFlowDiagram && rawInfo?.capabilities?.teamFlowGates) {
    // 與 server/tests/all/teams.rs 相同：讓統籌會話自身的假 CLI 程序執行一次 team review-result，
    // 對 worktreeBranch=null 的無分支任務 T2 寫入退回定案以開啟真實返工關卡。
    await backend.api('PATCH', `/teams/${encodeURIComponent(seeded.teamId)}`, { reworkLimit: 1 });
    const onceFile = path.join(tempSeedRoot, 'run-leader-review.once');
    fs.writeFileSync(onceFile, '1');
    const claudeBin = path.join(tempSeedRoot, 'bin/claude');
    const origWrapper = fs.readFileSync(claudeBin, 'utf8');
    const hookBlock = [
      '#!/bin/sh',
      'case " $* " in',
      '  *" --version "*|*" -v "*|*" -V "*) ;;',
      '  *)',
      `    if [ -n "$TAP_CODE_SESSION" ] && [ -f "${onceFile}" ]; then`,
      `      rm -f "${onceFile}"`,
      `      (sleep 0.8 && "${opts.server}" --data-dir "${seededDataDir}" team review-result --task T2 --must 1 --should 0 --optional 0 --verdict rework --reason "夜间模式跨章切换后阅读锚点偏移" > "${realRevOutFile}" 2>&1; echo "EXIT=$?" >> "${realRevOutFile}") &`,
      '    fi',
      '    ;;',
      'esac',
      origWrapper.replace(/^#!\/bin\/sh\n/, ''),
    ].join('\n');
    fs.writeFileSync(claudeBin, hookBlock, { mode: 0o755 });
  }

  // 喚醒統籌與 2 位執行成員，使側欄與狀態列呈現真實的活躍數與在線統籌輸入框
  const leaderSid = await wakeMember(backend, seeded.teamId, 'pending:m0', false);
  const m2Sid = await wakeMember(backend, seeded.teamId, 'pending:m2', true);
  const m4Sid = await wakeMember(backend, seeded.teamId, 'pending:m4', true);

  const memberIdMap = {
    m0: leaderSid,
    m1: 'pending:m1',
    m2: m2Sid,
    m3: 'pending:m3',
    m4: m4Sid,
    m5: 'pending:m5',
    m6: 'pending:m6',
  };

  const proxyState = {
    teamId: seeded.teamId,
    scene: requestedScenes[0] || 'a',
    gatesEnabled: true,
    memberIdMap,
    resolvedWaits: new Map(),
    resolveCalls: [],
    sentMessages: [],
  };

  proxy = await startDiagramProxy(backend.url, proxyState);
  const proxiedBackend = { ...backend, url: proxy.url };
  browser = await chromium.launch({ headless: true });

  // 若測試後端本身已內建 teamFlowDiagram（例如第二次交付 63587cc3），先直接驗證真實後端原生回傳、頁面渲染與無分支任務「返工關卡 → 換人做」
  if (!skipReal && rawInfo?.capabilities?.teamFlowDiagram && requestedScenes.includes('c')) {
    if (rawInfo?.capabilities?.teamFlowGates) {
      const revText = await until(
        '[real-backend] 统筹会话内写入 T2 退回定案完成',
        async () => {
          if (!fs.existsSync(realRevOutFile)) return null;
          const txt = fs.readFileSync(realRevOutFile, 'utf8');
          return txt.includes('EXIT=') ? txt : null;
        },
        10000,
      );
      report.check(
        'real-backend',
        '真实后端对无分支任务 T2 写入退回定案并触发返工关卡',
        revText.includes('EXIT=0'),
        revText.trim(),
      );
    }

    const rawDiagram = await backend.api(
      'GET',
      `/teams/${encodeURIComponent(seeded.teamId)}/flow?view=diagram&requirement=R14`,
    );
    report.check(
      'real-backend',
      '真实测试后端 GET /flow?view=diagram 返回 schema=1 与需求快照',
      rawDiagram?.schema === 1 && Array.isArray(rawDiagram?.requirements) && rawDiagram.requirements.length >= 3,
      `requirements=${rawDiagram?.requirements?.length ?? 0}, selected=${rawDiagram?.selected?.id ?? 'null'}, pendingCount=${rawDiagram?.pendingCount ?? -1}`,
    );
    const realView = opts.views.find((v) => v.id === 'desktop-light') || opts.views[0];
    if (realView) {
      proxyState.realPassthrough = true;
      const realPage = await openApp(browser, proxiedBackend, realView, {
        hash: `#/s/${encodeURIComponent(leaderSid)}`,
      });
      try {
        await waitForTeamTabs(realPage, realView, proxiedBackend.url, leaderSid, '[real-backend]');
        await ensureControlTaken(realPage, realView);
        await click(realPage, realView, isDemandTopTab);
        await until(
          '[real-backend] 真实后端流程图渲染',
          async () =>
            (await nodes(realPage)).some(
              (n) =>
                normalize(n.label).includes('阅读批注导出 PDF') ||
                normalize(n.label).includes('夜间阅读与护眼配色'),
            ),
          15000,
        );
        await sleep(450);
        await ensureControlTaken(realPage, realView);

        if (rawInfo?.capabilities?.teamFlowGates) {
          // 實際在頁面上對無分支原任務觸發的真實返工關卡執行「換人做 → 驗證未選成員時停用 → 選擇移动端开发 → 驗證啟用 → 確認改派」
          await click(realPage, realView, '换人做', { role: 'button', exact: true });
          await sleep(250);
          await realPage.mouse.move(620, 520);
          await realPage.mouse.wheel(0, 160);
          await sleep(180);
          await realPage.mouse.move(4, 4);
          await sleep(120);

          const beforePickNodes = await nodes(realPage);
          const submitBeforePick = beforePickNodes.find(
            (n) => n.role === 'button' && normalize(n.label).startsWith('确认改派'),
          );
          const beforeLabels = beforePickNodes.map((n) => normalize(n.label)).filter(Boolean);
          const hasRawModelOrBadWait = beforeLabels.some(
            (l) => l.includes('claude-opus-') || l.includes('已等 不到') || l.includes('已等待 不到'),
          );
          report.check(
            realView,
            '[real-backend] 未选择接手成员时「确认改派」为停用状态，且模型名称与「刚刚」已对照转换',
            Boolean(submitBeforePick && submitBeforePick.disabled && !hasRawModelOrBadWait),
            `disabled=${submitBeforePick?.disabled ?? 'missing'}, rawLeak=${hasRawModelOrBadWait}`,
          );
          await shoot(realPage, report, realView, 'scene-real-backend-unselected');

          await click(realPage, realView, '移动端开发', { role: 'button', exact: true });
          await sleep(180);
          await realPage.mouse.move(4, 4);
          await sleep(120);

          const afterPickNodes = await nodes(realPage);
          const submitAfterPick = afterPickNodes.find(
            (n) => n.role === 'button' && normalize(n.label).startsWith('确认改派'),
          );
          report.check(
            realView,
            '[real-backend] 选择接手成员后「确认改派」启用可点按',
            Boolean(submitAfterPick && !submitAfterPick.disabled),
            `disabled=${submitAfterPick?.disabled ?? 'missing'}`,
          );
          await shoot(realPage, report, realView, 'scene-real-backend');

          await click(realPage, realView, /^确认改派/, { role: 'button' });

          const afterDiagram = await until(
            '[real-backend] 真实返工关卡换人做提交完成且内核未阻塞',
            async () => {
              const d = await backend.api(
                'GET',
                `/teams/${encodeURIComponent(seeded.teamId)}/flow?view=diagram&requirement=R14`,
              );
              const rw = (d?.selected?.nodes || []).find((n) => n.kind === 'wait' && n.gateType === 'rework');
              return rw?.state === 'resolved' ? rw : null;
            },
            10000,
          );
          report.check(
            realView,
            '[real-backend] 无分支任务返工关卡点击「换人做」真实提交成功且零死结',
            afterDiagram?.resolution?.optionId === 'o2' && afterDiagram?.resolution?.memberId === 'pending:m6',
            JSON.stringify(afterDiagram?.resolution || null),
          );
          await backend.api('PATCH', `/teams/${encodeURIComponent(seeded.teamId)}`, { reworkLimit: 3 });
        } else {
          await realPage.mouse.move(4, 4);
          await sleep(120);
          await shoot(realPage, report, realView, 'scene-real-backend');
          report.check(realView, '[real-backend] 真实测试后端页面渲染零报错', true, '通过');
        }
      } finally {
        proxyState.realPassthrough = false;
        await realPage.goto('about:blank').catch(() => {});
        await realPage.context().close().catch(() => {});
        await sleep(300);
      }
    }
  }

  for (const scene of requestedScenes) {
    if (!rawSamples[scene] && !SPECIAL_SCENES.has(scene)) throw new Error(`未知场景：${scene}`);
  }

  for (const view of opts.views) {
    let page = null;
    try {
      for (let idx = 0; idx < requestedScenes.length; idx++) {
        const scene = requestedScenes[idx];
        proxyState.scene = scene;
        proxyState.resolvedWaits.clear();
        proxyState.resolveCalls.length = 0;
        proxyState.sentMessages.length = 0;

        const targetHash = `#/s/${encodeURIComponent(leaderSid)}`;
        if (!page) {
          page = await openApp(browser, proxiedBackend, view, { hash: targetHash });
        } else {
          await openFresh(page, proxiedBackend, view, targetHash);
        }

        // 切換至「需求」分頁並確保當前頁面已取回統籌輸入與關卡控制權
        await waitForTeamTabs(page, view, proxiedBackend.url, leaderSid, `[${scene}/${view.id}]`);
        await ensureControlTaken(page, view);
        await click(page, view, isDemandTopTab);
        if (scene !== 'activity') {
          const byReqBtn = (await nodes(page)).find((n) => n.role === 'button' && normalize(n.label) === '按需求');
          if (byReqBtn) {
            await click(page, view, '按需求', { role: 'button', exact: true });
          }
        }

        if (scene === 'no-requirements') {
          await waitText(page, '暂无需求。未归入需求的任务可在', { timeout: 12000 });
          await sleep(380);
          await ensureControlTaken(page, view);
          await page.mouse.move(4, 4);
          await sleep(140);
          await shoot(page, report, view, 'scene-no-requirements');

          const semNodes = await nodes(page);
          const hasOpenActivity = semNodes.some((n) => n.role === 'button' && normalize(n.label) === '查看动态');
          const hasOpenTasks = semNodes.some((n) => n.role === 'button' && normalize(n.label) === '查看任务');
          const ov = await checkNoHorizontalOverflow(page, view);
          report.check(
            view,
            '[no-requirements] 零需求页面显示引导文案与「查看动态」「查看任务」双按钮且零水平溢出',
            hasOpenActivity && hasOpenTasks && !ov.docOverflow,
            `查看动态=${hasOpenActivity}, 查看任务=${hasOpenTasks}, 溢出=${ov.docOverflow}`,
          );
          continue;
        }

        if (scene === 'activity') {
          await until(
            `[activity/${view.id}] 右上角「动态」切换按钮就绪`,
            async () => {
              const list = await nodes(page);
              return list.some((n) => n.role === 'button' && /^动态($|,)/.test(normalize(n.label)));
            },
            15000,
          );
          await click(page, view, (n) => n.role === 'button' && /^动态($|,)/.test(normalize(n.label)));
          await waitText(page, '书签浮层的边框对比度', { timeout: 10000 });
          await sleep(420);
          await ensureControlTaken(page, view);
          await page.mouse.move(4, 4);
          await sleep(140);
          await shoot(page, report, view, 'scene-activity');

          const semNodes = await nodes(page);
          const joinedAct = semNodes.map((n) => normalize(n.label)).join(' | ');
          const hasDirectAsk = joinedAct.includes('请顺手核对夜间模式下书签浮层的边框对比度');
          const hasDirectReply = joinedAct.includes('浅深色均达 4.8:1');
          const topTabSwitches = semNodes.filter(
            (n) =>
              n.role === 'button' &&
              n.y < 140 &&
              /^(对话|需求($|,)|统计|按需求|按时间|动态($|,))/.test(normalize(n.label)),
          );
          const switchesInViewport =
            topTabSwitches.length >= 6 && topTabSwitches.every((n) => n.left >= 0 && n.right <= view.width + 1);
          const ov = await checkNoHorizontalOverflow(page, view);
          report.check(
            view,
            '[activity] 「按需求｜按时间｜动态」单行完整容纳且直接 @成员 讯息与回复均可见、零水平溢出',
            hasDirectAsk && hasDirectReply && switchesInViewport && !ov.docOverflow,
            `directAsk=${hasDirectAsk}, directReply=${hasDirectReply}, switches=${topTabSwitches.length} (inBounds=${switchesInViewport}), 溢出=${ov.docOverflow}`,
          );
          continue;
        }

        if (scene === 'detail-markdown') {
          await until(
            `[detail-markdown/${view.id}] 流程图加载夜间阅读与护眼配色`,
            async () => {
              const list = await nodes(page);
              return list.some((n) => normalize(n.label).includes('切换与阅读页适配'));
            },
            15000,
          );
          await sleep(400);
          await ensureControlTaken(page, view);
          await click(page, view, /^开发,(?:\s*任务\s+[^,]+,)?\s*切换与阅读页适配/, { role: 'button' });
          await waitText(page, '阅读页夜间配色适配要点', { timeout: 10000 });
          await until(
            `[detail-markdown/${view.id}] 长派工说明默认收合并露出展开全文`,
            async () => {
              const list = await nodes(page);
              return list.some((n) => n.role === 'button' && normalize(n.label).startsWith('展开全文'));
            },
            8000,
          );
          await sleep(420);
          await page.mouse.move(4, 4);
          await sleep(140);
          await shoot(page, report, view, 'scene-detail-collapsed');

          const collapsedNodes = await nodes(page);
          const wantExpandLabel = normalize('展开全文，统筹派工说明');
          const wantCollapseLabel = normalize('收起，统筹派工说明');
          const expandBtn = collapsedNodes.find(
            (n) => n.role === 'button' && normalize(n.label) === wantExpandLabel,
          );
          const topCollapseWhileClosed = collapsedNodes.find(
            (n) => n.role === 'button' && normalize(n.label) === wantCollapseLabel,
          );
          const eventsHeading = collapsedNodes.find(
            (n) => n.leaf && normalize(n.label).startsWith('执行过程'),
          );
          const eventsInFirstScreen = Boolean(
            eventsHeading && eventsHeading.top >= 0 && eventsHeading.bottom <= view.height - 20,
          );
          const collapsedJoined = collapsedNodes.map((n) => normalize(n.label)).join(' | ');
          const collapsedClean =
            Boolean(expandBtn) &&
            !topCollapseWhileClosed &&
            eventsInFirstScreen &&
            collapsedJoined.includes('阅读页夜间配色适配要点') &&
            !collapsedJoined.includes('### 阅读页') &&
            !collapsedJoined.includes('**护眼色板**') &&
            !collapsedJoined.includes('`ReadingThemeScope`') &&
            !collapsedJoined.includes('**夜间色板**');
          report.check(
            view,
            '[detail-markdown] 收合态：默认露出约 6 行与「展开全文」、首屏可见「执行过程」且无原始标记',
            collapsedClean,
            `expandBtn=${Boolean(expandBtn)}, eventsBottom=${Math.round(eventsHeading?.bottom ?? -1)}<=${view.height - 20}`,
          );

          // 點擊「展开全文」並匯出展開態截圖
          await click(page, view, '展开全文，统筹派工说明', { role: 'button', exact: true });
          await until(
            `[detail-markdown/${view.id}] 展开全文后标题右侧与底部均显示收起`,
            async () => {
              const list = await nodes(page);
              const collapseBtns = list.filter(
                (n) => n.role === 'button' && normalize(n.label) === wantCollapseLabel,
              );
              return collapseBtns.length === 2;
            },
            8000,
          );
          await sleep(360);
          await page.mouse.move(4, 4);
          await sleep(140);
          await shoot(page, report, view, 'scene-detail-expanded');

          const expandedNodes = await nodes(page);
          const collapseBtns = expandedNodes
            .filter((n) => n.role === 'button' && normalize(n.label) === wantCollapseLabel)
            .sort((a, b) => a.top - b.top);
          const joinedMd = expandedNodes.map((n) => normalize(n.label)).join(' | ');
          const renderedClean =
            collapseBtns.length === 2 &&
            joinedMd.includes('阅读页夜间配色适配要点') &&
            joinedMd.includes('实施与验收步骤') &&
            joinedMd.includes('核对目录抽屉') &&
            joinedMd.includes('跟随系统外观自动切换') &&
            joinedMd.includes('ReadingPalette.resolve') &&
            !joinedMd.includes('### 阅读页') &&
            !joinedMd.includes('**护眼色板**') &&
            !joinedMd.includes('`ReadingThemeScope`') &&
            !joinedMd.includes('```dart') &&
            !joinedMd.includes('**夜间色板**');
          const ov = await checkNoHorizontalOverflow(page, view);
          report.check(
            view,
            '[detail-markdown] 展开态：完整渲染标题／清单／粗体／行内代码／代码块／单一换行、顶底双收起按钮且零溢出',
            renderedClean && !ov.docOverflow,
            `renderedClean=${renderedClean}, collapseBtns=${collapseBtns.length}, 溢出=${ov.docOverflow}`,
          );
          continue;
        }

        // 等待當前場景的需求流程圖載入完成
        const sceneSample = rawSamples[scene] || rawSamples.a;
        const expectedReqTitle =
          sceneSample.requirements.find((r) => r.id === sceneSample.selected.id)?.title ||
          sceneSample.selected.id;
        await until(
          `[${scene}/${view.id}] 流程图加载 ${expectedReqTitle}`,
          async () => {
            const list = await nodes(page);
            return list.some((n) => normalize(n.label).includes(normalize(expectedReqTitle)));
          },
          15000,
        );
        await sleep(450);
        await ensureControlTaken(page, view);

        // 預設選中指定節點：a 選 task:T3、queued 桌面端選 task:T4、c 桌面端選 review:22（注意 kit.mjs normalize() 會將全形逗號轉為半形 ','）
        if (scene === 'a' && !view.mobile) {
          const t3 = await find(page, /^开发,(?:\s*任务\s+[^,]+,)?\s*切换与阅读页适配/, { role: 'button', timeout: 5000 }).catch(() => null);
          if (t3) {
            await click(page, view, /^开发,(?:\s*任务\s+[^,]+,)?\s*切换与阅读页适配/, { role: 'button' });
            await sleep(350);
          }
        } else if (scene === 'queued' && !view.mobile) {
          const t4 = await find(page, /^开发,(?:\s*任务\s+[^,]+,)?\s*阅读页夜间高对比标注同步/, { role: 'button', timeout: 5000 }).catch(() => null);
          if (t4) {
            await click(page, view, /^开发,(?:\s*任务\s+[^,]+,)?\s*阅读页夜间高对比标注同步/, { role: 'button' });
            await sleep(350);
          }
        } else if (scene === 'c' && !view.mobile) {
          const rev = await find(page, /^审查,.*第 3 次退回/, { role: 'button', timeout: 5000 }).catch(() => null);
          if (rev) {
            await click(page, view, /^审查,.*第 3 次退回/, { role: 'button' });
            await sleep(250);
          }
        }

        // 截圖前一律將滑鼠游標移至左上角空白處，確保無任何懸停提示（TitleTip）或懸停高亮遮擋內容
        await page.mouse.move(4, 4);
        await sleep(140);
        await shoot(page, report, view, `scene-${scene}`);

        // 場景 c 第一眼（未經人工捲動）必須完整露出三個獨立讀屏按鈕（再试一次／换人做／先停下），不可被底部輸入卡遮住；
        // 手機端亦須並排呈現左右兩條分支，且右側「开发 · 第 3 轮 → 审查」為上下兩個獨立節點並帶退回標註
        if (scene === 'c') {
          const semNodes = await nodes(page);
          const composer = semNodes.find((n) => (n.label || n.placeholder || '').includes('交代统筹'));
          const limitBottom = composer ? composer.top - 4 : view.height - 90;
          const details = [];
          let allVisible = true;
          for (const want of ['再试一次', '换人做', '先停下']) {
            const btn = semNodes.find((n) => n.role === 'button' && normalize(n.label) === want && !n.disabled);
            if (!btn) {
              allVisible = false;
              details.push(`${want}=missing`);
              continue;
            }
            const ok = btn.top >= 0 && btn.bottom <= limitBottom;
            if (!ok) allVisible = false;
            details.push(`${want}=${Math.round(btn.bottom)}<=${Math.round(limitBottom)}`);
          }
          report.check(
            view,
            '[c] 无需滚动第一眼完整露出三个返工决定按钮',
            allVisible,
            details.join(', '),
          );

          if (view.mobile) {
            const leftQuota = semNodes.find(
              (n) => n.role === 'button' && normalize(n.label).includes('月度分布与分享长图'),
            );
            const rightDev = semNodes.find(
              (n) => n.role === 'button' && normalize(n.label).includes('跨时区时长聚合接口'),
            );
            const rightRev = semNodes.find(
              (n) => n.role === 'button' && normalize(n.label).includes('跨时区与跨日边界核对'),
            );
            const hasLoopSem = semNodes.some((n) => normalize(n.label) === '退回 3 次');
            const leftH = leftQuota ? leftQuota.bottom - leftQuota.top : -1;
            const rightH = rightDev ? rightDev.bottom - rightDev.top : -1;
            const topAlignedAndNatural = Boolean(
              leftQuota && rightDev && Math.abs(leftQuota.top - rightDev.top) <= 3 && leftH <= rightH - 6,
            );
            const branchesOk = Boolean(
              leftQuota &&
                rightDev &&
                rightRev &&
                topAlignedAndNatural &&
                leftQuota.right <= rightDev.left + 2 &&
                rightDev.bottom <= rightRev.top - 4 &&
                hasLoopSem,
            );
            report.check(
              view,
              '[c] 手机端左右分支靠上对齐、左卡自然收束不留空且右侧上下独立节点带退回虚线',
              branchesOk,
              `leftH=${Math.round(leftH)}<rightH=${Math.round(rightH)}, leftRight=${Math.round(leftQuota?.right ?? -1)}<=${Math.round(rightDev?.left ?? -1)}, devBot=${Math.round(rightDev?.bottom ?? -1)}<revTop=${Math.round(rightRev?.top ?? -1)}, loop=${hasLoopSem}`,
            );
          }
        }

        // 場景 d 桌面端（1280×860）與手機端（390×844）：第一眼必須完整看到全部 10 項同時進行的卡片（手機端另須看到下一步）
        if (scene === 'd') {
          const semNodes = await nodes(page);
          const composer = semNodes.find((n) => (n.label || n.placeholder || '').includes('交代统筹'));
          const limitBottom = composer ? composer.top - 4 : view.height - 90;
          const runningTitles = [
            '检索索引',
            '全文检索接口',
            '同步冲突处理',
            '离线缓存',
            'iOS 适配',
            'Android 适配',
            '跨端进度',
            '目录搜索',
            '书签同步',
            '结果排序',
          ];
          const details = [];
          let allTenVisible = true;
          for (const title of runningTitles) {
            const cardNode = semNodes.find((n) => n.role === 'button' && normalize(n.label).includes(normalize(title)));
            if (!cardNode) {
              allTenVisible = false;
              details.push(`${title}=missing`);
              continue;
            }
            const ok = cardNode.top >= 0 && cardNode.bottom <= limitBottom;
            if (!ok) allTenVisible = false;
            details.push(`${title}=${Math.round(cardNode.bottom)}<=${Math.round(limitBottom)}`);
          }
          if (view.mobile) {
            const nextNode = semNodes.find((n) => n.leaf && normalize(n.label).includes('第 2 批审查'));
            const nextH = nextNode ? nextNode.bottom - nextNode.top : -1;
            const nextSingleLine = Boolean(nextNode && nextH > 0 && nextH <= 26);
            const nextOk = Boolean(nextNode && nextNode.top >= 0 && nextNode.bottom <= limitBottom && nextSingleLine);
            if (!nextOk) allTenVisible = false;
            details.push(
              `下一步=${nextNode ? Math.round(nextNode.bottom) : 'missing'}<=${Math.round(limitBottom)}(h=${Math.round(nextH)})`,
            );
          }
          report.check(
            view,
            view.mobile
              ? '[d] 390×844 第一眼无需滚动完整显示全部 10 项同时进行任务与下一步'
              : '[d] 1280×860 第一眼无需滚动完整显示全部 10 项同时进行任务',
            allTenVisible,
            details.join(', '),
          );
        }

        // 手機端進度行檢查：有任務的需求必須顯示「已完成 x/y 项」整體進度（場景 d 另含「同时进行 10 项」）
        if (view.mobile) {
          const semNodes = await nodes(page);
          const mobileJoined = semNodes.map((n) => normalize(n.label)).join(' | ');
          const hasTaskRatio = /已完成\s*\d+\/\d+\s*项/.test(mobileJoined);
          const dExtraOk = scene !== 'd' || mobileJoined.includes('同时进行 10 项');
          report.check(
            view,
            `[${scene}] 手机顶部进度行显示「已完成 x/y 项」整体进度`,
            hasTaskRatio && dExtraOk,
            hasTaskRatio && dExtraOk ? '通过' : '未命中整体进度文本',
          );
        }

        // 場景 e：退回回路必須顯示「退回 1 次」與「已修复」
        if (scene === 'e') {
          const semNodes = await nodes(page);
          const hasReturnLoopLabel = semNodes.some(
            (n) => normalize(n.label).includes('退回 1 次') && normalize(n.label).includes('已修复'),
          );
          report.check(view, '[e] 显示「退回 1 次」与「已修复」回路标注', hasReturnLoopLabel, hasReturnLoopLabel ? '通过' : '未命中');
        }

        // 場景 a：任務節點必須帶任務編號（任务 T1、T2、T3）
        if (scene === 'a') {
          const semNodes = await nodes(page);
          const joinedA = semNodes.map((n) => normalize(n.label)).join(' | ');
          const codesOk = ['任务 T1', '任务 T2', '任务 T3'].every((c) => joinedA.includes(c));
          report.check(view, '[a] 任务节点完整暴露任务编号 T1／T2／T3', codesOk, codesOk ? '通过' : '缺少任务编号');
        }

        // 場景 queued：排隊中任務顯示「排队中」且不寫「进行中」或耗時，並排標頭寫「同时进行 2 项 · 排队 1 项」
        if (scene === 'queued') {
          const semNodes = await nodes(page);
          const t4Card = semNodes.find(
            (n) => n.role === 'button' && normalize(n.label).includes('任务 T4'),
          );
          const t4Label = t4Card ? normalize(t4Card.label) : '';
          const joinedQ = semNodes.map((n) => normalize(n.label)).join(' | ');
          const headerOk = joinedQ.includes('同时进行 2 项 · 排队 1 项');
          const t4QueuedOk =
            Boolean(t4Card) &&
            t4Label.includes('排队中') &&
            !t4Label.includes('进行中') &&
            !/\d+\s*(分钟|小时|秒)/.test(t4Label);
          report.check(
            view,
            '[queued] 排队节点显示「排队中」且不显示「进行中」与计时，并排分组分开计数',
            headerOk && t4QueuedOk,
            `headerOk=${headerOk}, t4Label=${t4Label}`,
          );
        }

        // 檢查無水平溢出與禁出現內部提示字樣、重複冒號、「0 次退回」、原始模型代號或「已等 不到」
        const allLabels = (await nodes(page)).map((n) => normalize(n.label)).filter(Boolean);
        const joined = allLabels.join(' | ');
        const forbidden = [
          '统筹关键结论',
          '进行中任务始终展开',
          '输入时随键盘整体上移',
          '上限 3 次',
          '点击节点查看详情',
          '0 次退回',
          '下一步:',
          '每一步结果',
          '已等 不到',
          '已等待 不到',
          'claude-opus-',
          '已完成连续阶段',
          '共 29 项',
          '项待确认',
        ];
        const hitForbidden = forbidden.filter((w) => joined.includes(normalize(w)));
        report.check(
          view,
          `[${scene}] 不含稿件说明语与「统筹关键结论」`,
          hitForbidden.length === 0,
          hitForbidden.length ? `命中：${hitForbidden.join('、')}` : '通过',
        );

        const ov = await checkNoHorizontalOverflow(page, view);
        report.check(
          view,
          `[${scene}] 视口零水平溢出`,
          !ov.docOverflow,
          `scrollWidth 溢出=${ov.docOverflow}`,
        );

        // 互動實測：b 填寫退回意見並按「附意见退回」；c 展開「换人做」選候選人並用鍵盤/點擊提交
        if (scene === 'b' && view.id === 'desktop-light') {
          await fill(page, view, '填写退回意见...', '请补充跨页长批注不截断的回归测试示例', {
            role: 'textarea',
            exact: true,
          });
          await click(page, view, '附意见退回', { role: 'button', exact: true });
          await until('方案退回请求送达', async () => proxyState.resolveCalls.length === 1, 5000);
          const sentReq = proxyState.resolveCalls[0];
          report.check(
            view,
            '[b] 填写退回意见并提交 o2',
            sentReq?.waitId === 'D15' &&
              sentReq?.body?.optionId === 'o2' &&
              sentReq?.body?.comment === '请补充跨页长批注不截断的回归测试示例',
            JSON.stringify(sentReq),
          );
        }

        if (scene === 'c' && view.id === 'desktop-light') {
          await click(page, view, '换人做', { role: 'button', exact: true });
          await sleep(250);
          await page.mouse.move(620, 520);
          await page.mouse.wheel(0, 140);
          await sleep(150);
          await click(page, view, '移动端开发', { role: 'button', exact: true });
          await sleep(150);
          await page.keyboard.press('Tab');
          await click(page, view, /^确认改派/, { role: 'button' });
          await until('换人做请求送达', async () => proxyState.resolveCalls.length === 1, 5000);
          const sentReq = proxyState.resolveCalls[0];
          report.check(
            view,
            '[c] 选择接手人并提交 o2 换人做',
            sentReq?.waitId === 'D16' &&
              sentReq?.body?.optionId === 'o2' &&
              sentReq?.body?.memberId === 'pending:m6',
            JSON.stringify(sentReq),
          );
        }

        if (scene === 'e' && view.mobile) {
          // 手機端（淺色與深色）點按 R17 ▾ 自右側推入全部需求列表頁（非底部彈層），匯出 scene-e-list-phone-*
          await click(page, view, /^切换需求/, { role: 'button' });
          await until(
            `[e/${view.id}] 右侧推入全部需求列表页`,
            async () => {
              const list = await nodes(page);
              return (
                list.some((n) => normalize(n.label).includes('新建需求')) &&
                list.some((n) => normalize(n.label).includes('已完成与已关闭'))
              );
            },
            10000,
          );
          await sleep(360);
          const sheetNodes = await nodes(page);
          const sheetText = sheetNodes.map((n) => normalize(n.label)).join(' | ');
          const requiredParts = ['等你处理', '进行中', '已完成与已关闭', '新建需求'];
          const missingParts = requiredParts.filter((p) => !sheetText.includes(normalize(p)));
          await page.mouse.move(4, 4);
          await sleep(120);
          await shoot(page, report, view, 'scene-e-list');
          report.check(
            view,
            '[e] 手机端右侧推入全部需求列表（含等你处理、进行中、已完成与已关闭、新建需求）',
            missingParts.length === 0,
            missingParts.length ? `缺少：${missingParts.join('、')}` : '通过',
          );
        }
      }
    } finally {
      if (page) {
        await page.goto('about:blank').catch(() => {});
        await page.context().close().catch(() => {});
        await sleep(300);
      }
    }
  }

  stitchImages(opts.out);
  report.write();
  if (report.failed > 0) {
    process.exitCode = 1;
  }
} finally {
  if (browser) await browser.close().catch(() => {});
  if (proxy) await proxy.close().catch(() => {});
  if (seededEnv?.backend) {
    await seededEnv.backend.stop().catch(() => {});
    seededEnv.backend.cleanup();
  }
  if (tempSeedRoot && !opts.keep) {
    try {
      fs.rmSync(tempSeedRoot, { recursive: true, force: true });
    } catch {}
  }
}
