#!/usr/bin/env node
// 團隊流程「按时间」視圖預覽與驗收腳本：
// - 接真的測試後端（不攔截 API），涵蓋兩組真實資料庫情境：
//   1. 常規跨日情境（含開放提問等待、跨日團隊空檔、多輪任務與派工／續派／回報、兩輪間停下進行中任務、失敗驗證、批次合入）；
//   2. 忙碌日情境（7 位活躍成員、60 項任務，含多輪進行中、忙碌時段收合、失敗任務與失敗驗證不被收合、灰色已暫停）；
// - 四種畫面（desktop-light、desktop-dark、phone-light、phone-dark）皆截圖並檢查：
//   任務名稱完整可讀未被編號或時間擠掉、手機無水平溢出、點選任務原地展開、成員與範圍選單可篩選、
//   左側欄第二行顯示 latestReply 第一句、側欄／面板／時間線三處同一成員顏色一致。
// 用法：node scripts/preview/team-timeline.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { buildDeliveryScenario, startSeededBackend } from './flow-seed.mjs';
import {
  click,
  collectTexts,
  enableSemantics,
  ensureSidebarOpen,
  loadPlaywright,
  nodes,
  normalize,
  openApp,
  options,
  Report,
  shoot,
  sleep,
  until,
  waitText,
} from './kit.mjs';

const opts = options();
const report = new Report(opts.out);
const { chromium } = loadPlaywright();

const MIN = 60 * 1000;
const HR = 60 * MIN;

/// 在 delivery 情境基礎上補齊：跨日大空檔昨日完成項、3 輪完成任務（附派工／續派／回報）、兩輪之間停下的進行中任務。
function buildRichNormalData({ projectDir, nowMs }) {
  const base = buildDeliveryScenario({ projectDir, nowMs });

  // 1. 昨天下午完成的跨日任務（距今 17 小時，形成 > 10 小時的跨日團隊空檔）
  const yStart = nowMs - 17 * HR;
  base.tasks.push({
    id: 't-38',
    code: 'T38',
    title: '客户端离线快照缓存与主题切换无闪烁校验',
    prompt: '验证离线重连与主题切换时的缓存一致性。',
    assigneeSessionId: 'pending:lin',
    status: 'done',
    worktreeBranch: null,
    requirementId: 'R3',
    batchId: 'B3',
    reworkOf: null,
    reviewOf: null,
    stage: 'develop',
    queueId: 'q-t38-1',
    waitReason: null,
    createdAt: yStart - 5 * MIN,
    updatedAt: yStart + 38 * MIN,
    deliveredAt: yStart,
    finishedAt: yStart + 38 * MIN,
  });
  base.attempts.push({
    id: 'att-38-1',
    taskId: 't-38',
    sessionId: 'pending:lin',
    queueId: 'q-t38-1',
    parentAttemptId: null,
    kind: 'assign',
    digest: 'sha256:t38-1',
    queuedAt: yStart - 2 * MIN,
    writeStartedAt: yStart,
    writeFinishedAt: yStart + 200,
    writtenAt: yStart + 200,
    writeState: 'written',
    confirmedAt: yStart + 1000,
    eventAt: yStart + 1000,
    eventKey: 'ev-t38-1',
    corroborated: 1,
    body: '完成离线快照缓存与主题切换校验。',
  });
  base.watchdogWork.push({
    attemptId: 'att-38-1',
    progressAt: yStart + 38 * MIN,
    turnOpen: 0,
    replyKey: 'rep-t38',
    reportKind: 'conclusion',
    conclusionKey: 'conc-t38',
    inheritsInput: 1,
    concludedAt: yStart + 38 * MIN,
  });

  // 2. 將已完成任務 T46 擴充為 3 輪（att-46-1, att-46-2 既有，再加第 3 輪 att-46-3）並補齊派工與續派事件
  const r1End = nowMs - 165 * MIN;
  const r2End = nowMs - 135 * MIN;
  const r3Start = nowMs - 85 * MIN;
  const r3End = nowMs - 50 * MIN;
  base.watchdogWork.push({
    attemptId: 'att-46-1',
    progressAt: r1End,
    turnOpen: 0,
    replyKey: 'rep-t46-1',
    reportKind: 'progress',
    conclusionKey: null,
    inheritsInput: 1,
    concludedAt: r1End,
  });
  const w46_2 = base.watchdogWork.find((w) => w.attemptId === 'att-46-2');
  if (w46_2) w46_2.concludedAt = r2End;

  base.attempts.push({
    id: 'att-46-3',
    taskId: 't-46',
    sessionId: 'pending:he',
    queueId: 'q-proto-t46-3',
    parentAttemptId: 'att-46-2',
    kind: 'followup',
    digest: 'sha256:proto-t46-3',
    queuedAt: r3Start - MIN,
    writeStartedAt: r3Start,
    writeFinishedAt: r3Start + 200,
    writtenAt: r3Start + 200,
    writeState: 'written',
    confirmedAt: r3Start + 1000,
    eventAt: r3Start + 1000,
    eventKey: 'ev-t46-3',
    corroborated: 1,
    body: '补充断线重连时的版本比对单测。',
  });
  base.watchdogWork.push({
    attemptId: 'att-46-3',
    progressAt: r3End,
    turnOpen: 0,
    replyKey: 'rep-t46-3',
    reportKind: 'conclusion',
    conclusionKey: 'conc-t46-3',
    inheritsInput: 1,
    concludedAt: r3End,
  });
  base.events.push(
    {
      kind: 'dispatch',
      sessionId: 'pending:lead',
      taskId: 't-46',
      createdAt: nowMs - 179 * MIN,
      payload: {
        text: '请实现断线重连后的快照版本比对与状态同步。',
        assignments: [{ code: 'T46', memberName: '小禾', sessionId: 'pending:he', title: '首轮开发：重连状态同步' }],
      },
    },
    {
      kind: 'dispatch',
      sessionId: 'pending:lead',
      taskId: 't-46',
      createdAt: r3Start,
      payload: {
        text: '补上离线期间多次推送合并后的单测覆盖。',
        assignments: [{ code: 'T46', memberName: '小禾', sessionId: 'pending:he', title: '首轮开发：重连状态同步' }],
      },
    },
  );

  // 3. 仍在進行中、但兩輪之間停下 14 分鐘的任務（status='running'，無 open 段落）
  base.tasks.push({
    id: 't-58',
    code: 'T58',
    title: '共享文件夹同步状态浮层无障碍焦点与键盘导航核对',
    prompt: '核对浮层与菜单的键盘可达性。',
    assigneeSessionId: 'pending:ning',
    status: 'running',
    worktreeBranch: null,
    requirementId: 'R4',
    batchId: 'B6',
    reworkOf: null,
    reviewOf: null,
    stage: 'develop',
    queueId: 'q-t58-2',
    waitReason: null,
    createdAt: nowMs - 65 * MIN,
    updatedAt: nowMs - 14 * MIN,
    deliveredAt: nowMs - 60 * MIN,
    finishedAt: null,
  });
  for (const [idx, [sOff, eOff]] of [
    [60, 42],
    [34, 14],
  ].entries()) {
    const aid = `att-58-${idx + 1}`;
    const st = nowMs - sOff * MIN;
    const en = nowMs - eOff * MIN;
    base.attempts.push({
      id: aid,
      taskId: 't-58',
      sessionId: 'pending:ning',
      queueId: `q-t58-${idx + 1}`,
      parentAttemptId: idx === 0 ? null : 'att-58-1',
      kind: idx === 0 ? 'assign' : 'followup',
      digest: `sha256:t58-${idx + 1}`,
      queuedAt: st - MIN,
      writeStartedAt: st,
      writeFinishedAt: st + 200,
      writtenAt: st + 200,
      writeState: 'written',
      confirmedAt: st + 1000,
      eventAt: st + 1000,
      eventKey: `ev-t58-${idx + 1}`,
      corroborated: 1,
      body: '核对浮层键盘导航。',
    });
    base.watchdogWork.push({
      attemptId: aid,
      progressAt: en,
      turnOpen: 0,
      replyKey: `rep-t58-${idx + 1}`,
      reportKind: 'progress',
      conclusionKey: null,
      inheritsInput: 1,
      concludedAt: en,
    });
  }

  return base;
}

/// 忙碌日情境：7 位活躍工作成員、60 項任務（4 項進行中＋56 項已結束，含多輪、失敗任務、灰色已暫停、失敗驗證與批次合入）。
function buildBusyDayData({ projectDir, nowMs }) {
  const base = buildDeliveryScenario({ projectDir, nowMs });
  base.members = [
    { sessionId: 'pending:b-lead', displayName: '统筹', role: 'leader', agent: 'claude', sortOrder: 0 },
    { sessionId: 'pending:b-m0', displayName: '全栈架构专家', role: 'member', agent: 'claude', sortOrder: 1 },
    { sessionId: 'pending:b-m1', displayName: '前端后备成员', role: 'member', agent: 'claude', sortOrder: 2 },
    { sessionId: 'pending:b-m2', displayName: '运维发布审计', role: 'member', agent: 'agy', sortOrder: 3 },
    { sessionId: 'pending:b-m3', displayName: '全栈开发', role: 'member', agent: 'agy', sortOrder: 4 },
    { sessionId: 'pending:b-m4', displayName: '后端主力', role: 'member', agent: 'codex', sortOrder: 5 },
    { sessionId: 'pending:b-m5', displayName: '前端主力', role: 'member', agent: 'agy', sortOrder: 6 },
    { sessionId: 'pending:b-m6', displayName: '后端协作成员', role: 'member', agent: 'codex', sortOrder: 7 },
    { sessionId: 'pending:b-idle', displayName: '文档成员', role: 'member', agent: 'claude', sortOrder: 8 },
  ];
  base.leaderSessionId = 'pending:b-lead';

  const workers = [
    'pending:b-m0',
    'pending:b-m1',
    'pending:b-m2',
    'pending:b-m3',
    'pending:b-m4',
    'pending:b-m5',
    'pending:b-m6',
  ];
  const sampleTitles = [
    '桌面客户端自更新：下载包签名校验、原子替换与自动重启衔接',
    '影响范围分析脚本：原生壳层与公钥改动不再退回全套客户端测试',
    '核心池共享文件夹：远端会话同步浮层直接切换本机分支与冲突提示',
    '新会话页手机窄屏下审批模式收缩为盾牌图标以完整显示项目与工具名',
    '共享文件夹使用说明改为图文分步卡片并导出浅色文档配图',
    '全部更新一键流程：重连后核对实际内核兼容等级并自动刷新网页',
    '版本与更新页面：签名工具订阅来源按当前频道分流探测与复制',
    '对话步骤列表在触屏设备收紧行高并保持右侧预览按钮点击热区',
  ];

  base.tasks = [];
  base.attempts = [];
  base.watchdogWork = [];
  base.reviews = [];
  base.watchdogIncidents = [];
  base.waits = [];
  base.deliveries = [];
  base.events = [];
  base.flowSteps = [];
  base.dependencies = [];

  // 56 項已結束任務（含多輪、第 2 項 cancelled、第 7 項 failed）
  for (let i = 0; i < 56; i++) {
    const sid = workers[i % workers.length];
    const code = `T${200 + i}`;
    const tid = `bt-${i}`;
    const title = sampleTitles[i % sampleTitles.length];
    const endAt = nowMs - 16 * MIN - i * 21 * MIN;
    const rounds = i % 4 === 0 ? 3 : i % 3 === 0 ? 2 : 1;
    const totalDur = (18 + (i % 5) * 9) * MIN;
    const startAt = endAt - totalDur;
    const step = Math.floor(totalDur / rounds);
    const status = i === 1 ? 'cancelled' : i === 6 ? 'failed' : 'done';

    base.tasks.push({
      id: tid,
      code,
      title,
      prompt: title,
      assigneeSessionId: sid,
      status,
      worktreeBranch: null,
      requirementId: 'R1',
      batchId: 'B4',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: `bq-${i}-${rounds - 1}`,
      waitReason: null,
      createdAt: startAt - 2 * MIN,
      updatedAt: endAt,
      deliveredAt: startAt,
      finishedAt: status === 'done' || status === 'cancelled' ? endAt : null,
    });

    for (let r = 0; r < rounds; r++) {
      const aid = `batt-${i}-${r}`;
      const rs = startAt + r * step;
      const re = r === rounds - 1 ? endAt : rs + step - 2 * MIN;
      base.attempts.push({
        id: aid,
        taskId: tid,
        sessionId: sid,
        queueId: `bq-${i}-${r}`,
        parentAttemptId: r === 0 ? null : `batt-${i}-${r - 1}`,
        kind: r === 0 ? 'assign' : 'followup',
        digest: `sha256:b-${i}-${r}`,
        queuedAt: rs - MIN,
        writeStartedAt: rs,
        writeFinishedAt: rs + 150,
        writtenAt: rs + 150,
        writeState: 'written',
        confirmedAt: rs + 800,
        eventAt: rs + 800,
        eventKey: `bev-${i}-${r}`,
        corroborated: 1,
        body: title,
      });
      base.watchdogWork.push({
        attemptId: aid,
        progressAt: re,
        turnOpen: 0,
        replyKey: `brep-${i}-${r}`,
        reportKind: r === rounds - 1 ? 'conclusion' : 'progress',
        conclusionKey: r === rounds - 1 ? `bconc-${i}` : null,
        inheritsInput: 1,
        concludedAt: re,
      });
    }
  }

  // 4 項正在進行的任務（2 項活躍 open、1 項兩輪間停下 11 分鐘、1 項 paused 已暫停 15 分鐘）
  const runningSpecs = [
    ['pending:b-m0', 'T301', '客户端全套测试加速：常驻工作目录、增量编译与每日定时回归', 52, 3, 'running', true],
    ['pending:b-m1', 'T302', '截图基准瘦身：仅保留必要主题组合并合并慢速渲染用例', 46, 2, 'running', true],
    ['pending:b-m2', 'T303', '桌面客户端从配置仓库下载并安装本地执行内核流程验证', 34, 2, 'running', false],
    ['pending:b-m3', 'T304', '发布版本说明与标签自动汇总更新日志中英文条目', 42, 2, 'paused', false],
  ];
  for (let idx = 0; idx < runningSpecs.length; idx++) {
    const [sid, code, title, minsAgo, rounds, status, lastOpen] = runningSpecs[idx];
    const tid = `brun-${idx}`;
    const startAt = nowMs - minsAgo * MIN;
    const step = Math.floor((minsAgo * MIN) / rounds);
    base.tasks.push({
      id: tid,
      code,
      title,
      prompt: title,
      assigneeSessionId: sid,
      status,
      worktreeBranch: null,
      requirementId: 'R1',
      batchId: 'B6',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: `brq-${idx}-${rounds - 1}`,
      waitReason: null,
      createdAt: startAt - 2 * MIN,
      updatedAt: nowMs - 2 * MIN,
      deliveredAt: startAt,
      finishedAt: null,
    });
    for (let r = 0; r < rounds; r++) {
      const aid = `bratt-${idx}-${r}`;
      const rs = startAt + r * step;
      const isLast = r === rounds - 1;
      const open = isLast && lastOpen;
      const re = open ? null : isLast ? nowMs - (status === 'paused' ? 15 : 11) * MIN : rs + step - 2 * MIN;
      base.attempts.push({
        id: aid,
        taskId: tid,
        sessionId: sid,
        queueId: `brq-${idx}-${r}`,
        parentAttemptId: r === 0 ? null : `bratt-${idx}-${r - 1}`,
        kind: r === 0 ? 'assign' : 'followup',
        digest: `sha256:br-${idx}-${r}`,
        queuedAt: rs - MIN,
        writeStartedAt: rs,
        writeFinishedAt: rs + 150,
        writtenAt: rs + 150,
        writeState: 'written',
        confirmedAt: rs + 800,
        eventAt: rs + 800,
        eventKey: `brev-${idx}-${r}`,
        corroborated: 1,
        body: title,
      });
      base.watchdogWork.push({
        attemptId: aid,
        progressAt: re ?? nowMs - MIN,
        turnOpen: open ? 1 : 0,
        replyKey: open ? null : `brrep-${idx}-${r}`,
        reportKind: open ? null : 'progress',
        conclusionKey: null,
        inheritsInput: 1,
        concludedAt: re,
      });
    }
  }

  base.verifies = JSON.parse(JSON.stringify(base.verifies).replaceAll('pending:lead', 'pending:b-lead'));
  return base;
}

async function applyOfficialTheme(page, view) {
  const needsReload = await page.evaluate(
    ({ dark }) => {
      const wantVariant = dark ? 'dark' : 'light';
      const cur = JSON.parse(localStorage.getItem('tap-code.app.prefs.json') || '{}');
      if ((!cur.theme || cur.theme === 'official') && cur.themeVariant === wantVariant) {
        return false;
      }
      localStorage.setItem(
        'tap-code.app.prefs.json',
        JSON.stringify({ ...cur, theme: 'official', themeVariant: wantVariant }),
      );
      return true;
    },
    { dark: view.dark },
  );
  if (needsReload) {
    await page.reload();
    await page.waitForSelector('flutter-view', { timeout: 30000 });
    await page.waitForTimeout(1200);
    await enableSemantics(page);
  }
}

/// 將目標按鈕捲動至避開頂部標題／分頁列與底部輸入卡／狀態列的可視中間區再點擊。
async function clickInFlowArea(page, view, testFn, desc) {
  const maxY = view.height - 200;
  const midX = Math.round(view.width / 2);
  await page.mouse.move(midX, Math.round(view.height * 0.42));

  let prevY = null;
  for (let step = 0; step < 18; step++) {
    const list = await nodes(page);
    const flowTab = list.find((n) => normalize(n.label) === '流程');
    const minY = flowTab ? Math.ceil(flowTab.bottom) + 4 : 84;
    const midY = Math.round((minY + maxY) / 2);
    const matches = list.filter((n) => !n.disabled && testFn(n));
    if (matches.length > 0) {
      matches.sort((a, b) => a.area - b.area);
      const target = matches[0];
      const hitScrollLimit = prevY !== null && Math.abs(target.y - prevY) < 1 && target.y >= minY - 4 && target.y <= view.height - 130;
      if ((target.y >= minY && target.y <= maxY) || hitScrollLimit) {
        await page.mouse.click(target.x, target.y);
        await sleep(450);
        return target;
      }
      prevY = target.y;
      await page.mouse.move(midX, midY);
      const delta = target.y < minY ? Math.max(-320, target.y - midY) : Math.min(320, target.y - midY);
      await page.mouse.wheel(0, delta === 0 ? 120 : delta);
      await sleep(220);
      continue;
    }
    await page.mouse.wheel(0, 260);
    await sleep(220);
  }
  throw new Error(`无法在流程可视区域内定位并点击：${desc}`);
}

let normalRun = null;
let busyRun = null;
let browser = null;

try {
  // ──────────────── 1. 常規跨日情境（真後端＋假 CLI live 模式） ────────────────
  normalRun = await startSeededBackend({
    server: opts.server,
    app: opts.app,
    bridge: opts.bridge,
    scenario: 'delivery',
    dataBuilder: buildRichNormalData,
    live: true,
    keep: opts.keep,
  });
  const { backend, seeded, live } = normalRun;
  const teamId = seeded.teamId;
  const leaderId = live.leaderId;

  const info = await backend.api('GET', '/info');
  report.check(
    '',
    '后端 /info 宣告 capabilities.teamTimeline',
    Number(info?.capabilities?.teamTimeline) >= 1,
    JSON.stringify(info?.capabilities?.teamTimeline),
  );

  // 喚醒閒置成員「小乔」並完成一輪回覆，驗證真實後端填入 latestReply 並在側欄第二行顯示。
  const detailBefore = await backend.api('GET', `/teams/${teamId}`);
  const qiaoSeat = (detailBefore?.members ?? []).find((m) => m.displayName === '小乔');
  let qiaoReplyFirstLine = null;
  if (qiaoSeat) {
    const woke = await backend.api(
      'POST',
      `/teams/${teamId}/members/${encodeURIComponent(qiaoSeat.sessionId)}/wake`,
      {},
    );
    const qiaoId = woke.sessionId ?? qiaoSeat.sessionId;
    await until('小乔空闲', async () => (await backend.live(qiaoId))?.cli?.state === 'idle', 45000);
    await backend.api('POST', `/sessions/${qiaoId}/queue`, { text: '汇报时间线改版验收结果' });
    await sleep(1500);
    await until('小乔完成回复', async () => (await backend.live(qiaoId))?.cli?.state === 'idle', 30000);
    await backend.api('DELETE', `/sessions/${qiaoId}/seen`).catch(() => {});
    const replyMember = await until(
      '后端摘要带出小乔 latestReply',
      async () => {
        const cur = await backend.api('GET', `/teams/${teamId}`);
        const m = (cur?.members ?? []).find((x) => x.displayName === '小乔');
        return m?.latestReply?.text ? m : null;
      },
      20000,
    ).catch(() => null);
    if (replyMember?.latestReply?.text) {
      qiaoReplyFirstLine = String(replyMember.latestReply.text)
        .split(/\r?\n/)
        .map((s) => s.replace(/^[#>*\-\s`]+/, '').trim())
        .find(Boolean);
    }
  }

  // 核對側欄（/teams）、面板（/dashboard）與時間線（/timeline）三處同一成員 colorIndex 一致。
  const [teamApi, dashApi, timelineApi] = await Promise.all([
    backend.api('GET', `/teams/${teamId}`),
    backend.api('GET', `/teams/${teamId}/dashboard`),
    backend.api('GET', `/teams/${teamId}/timeline`),
  ]);

  const colorMapOf = (list) => {
    const out = {};
    for (const m of list ?? []) {
      const name = m.displayName ?? m.name;
      if (name && m.role !== 'leader' && m.left !== true) out[name] = m.colorIndex ?? null;
    }
    return out;
  };
  const teamColors = colorMapOf(teamApi?.members);
  const dashColors = colorMapOf(dashApi?.members);
  const timelineColors = colorMapOf(timelineApi?.members);
  const colorNames = Object.keys(teamColors);
  const colorConsistent =
    colorNames.length >= 5 &&
    colorNames.every(
      (n) =>
        typeof teamColors[n] === 'number' &&
        teamColors[n] === dashColors[n] &&
        teamColors[n] === timelineColors[n],
    );
  report.check(
    '',
    '侧栏、面板与时间线三处同一位成员的 colorIndex 完全一致',
    colorConsistent,
    JSON.stringify({ team: teamColors, dash: dashColors, timeline: timelineColors }),
  );

  browser = await chromium.launch();

  for (const view of opts.views) {
    let page = null;
    try {
      page = await openApp(browser, backend, view, { hash: `#/s/${leaderId}` });
      await applyOfficialTheme(page, view);
      await waitText(page, '流程', { timeout: 25000 });

      if (view.id === 'desktop-light') {
        await ensureSidebarOpen(page, view);
        await sleep(1000);
        const sideNodes = await nodes(page);
        const qiaoRow = sideNodes.find((n) => /^小乔，/.test(n.label ?? ''));
        const qiaoText = [qiaoRow?.label, qiaoRow?.description].filter(Boolean).join(' | ');
        const firstSentence = qiaoReplyFirstLine
          ? qiaoReplyFirstLine.split(/[。！？!?\n]/)[0].trim().slice(0, 12)
          : null;
        const replyShown = Boolean(firstSentence && qiaoText.includes(firstSentence));
        report.check(
          view,
          '左侧成员清单第二行显示 latestReply 第一句',
          replyShown,
          `expected~="${firstSentence}", row="${qiaoText}"`,
        );
        await shoot(page, report, view, '00-sidebar');

        await click(page, view, '面板', { exact: true });
        await sleep(800);
        await click(page, view, /^成员 \d+\/\d+/);
        await sleep(800);
        await shoot(page, report, view, '00-dashboard-members');
      }

      await click(page, view, '流程', { exact: true });
      await waitText(page, '按时间', { timeout: 20000 });
      await click(page, view, '按时间', { exact: true });
      await waitText(page, '正在进行', { timeout: 20000 });
      await sleep(700);

      // 檢查：手機沒有水平溢出。
      const noOverflow = await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth + 1,
      );
      report.check(view, '页面无水平溢出', noOverflow);

      // 檢查：在等你 → 正在进行 → 最近完成与节点 順序與完整任務名稱顯示（未被編號或時間擠掉）。
      const pageNodes = await nodes(page);
      const waitSectionShown = pageNodes.some((n) => normalize(n.label).includes('在等你'));
      const stoppedShown = pageNodes.some((n) => normalize(n.label).includes('已停下'));
      const taskTitleNode = pageNodes.find((n) => normalize(n.label).includes('首轮开发:重连状态同步') || normalize(n.label).includes('首轮开发：重连状态同步'));
      const titleReadable = Boolean(taskTitleNode && taskTitleNode.right - taskTitleNode.left >= 180);
      report.check(
        view,
        '开放等待、两轮间已停下任务与完整任务名称正常显示且未被挤掉',
        waitSectionShown && stoppedShown && titleReadable,
        `wait=${waitSectionShown}, stopped=${stoppedShown}, titleW=${taskTitleNode ? Math.round(taskTitleNode.right - taskTitleNode.left) : 0}`,
      );

      await shoot(page, report, view, '01-timeline-normal');

      // 點選多輪任務 T46 原處展開：先捲到避開底部輸入卡的可視區再點擊，核對派工、續派與跳轉按鈕出現。
      await clickInFlowArea(
        page,
        view,
        (n) => n.role === 'button' && /首轮开发.*重连状态同步/.test(normalize(n.label)),
        '首轮开发：重连状态同步',
      );
      if (view.mobile) {
        await page.mouse.move(Math.round(view.width / 2), 360);
        await page.mouse.wheel(0, 140);
        await sleep(300);
      }
      const afterNodes = await nodes(page);
      const afterText = afterNodes.map((n) => normalize(`${n.label} ${n.description}`)).join('\n');
      const expandedOk =
        afterText.includes('派工') &&
        afterText.includes('续派') &&
        afterText.includes('查看任务') &&
        afterText.includes('查看对话过程');
      report.check(view, '点选多轮任务原处展开派工、续派与操作入口', expandedOk);
      if (view.id === 'desktop-light' || view.id === 'phone-light') {
        await shoot(page, report, view, '02-timeline-expanded');
      }

      // 選單篩選檢查：先捲回頂部工具列可視區再點「筛选成员」，切到「小林」確認過濾後再切回「所有成员」。
      await clickInFlowArea(
        page,
        view,
        (n) => n.role === 'button' && /^筛选成员[:：]/.test(normalize(n.label)),
        '筛选成员选单',
      );
      await click(page, view, '小林', { exact: true });
      await sleep(500);
      const filteredNodes = await nodes(page);
      const filterApplied = filteredNodes.some(
        (n) => normalize(n.label).includes('筛选成员:小林') || normalize(n.label).includes('筛选成员：小林'),
      );
      report.check(view, '成员筛选选单可切换并过滤内容', filterApplied);
      await clickInFlowArea(
        page,
        view,
        (n) => n.role === 'button' && /^筛选成员[:：]/.test(normalize(n.label)),
        '筛选成员选单（切回所有成员）',
      );
      await click(page, view, '所有成员', { exact: true });
      await sleep(400);
    } catch (err) {
      report.check(view, '常规情境流程', false, String(err?.message ?? err).slice(0, 1500));
      if (page) await shoot(page, report, view, 'error-normal').catch(() => {});
    } finally {
      await page?.context().close().catch(() => {});
    }
  }

  // 先結束第一台測試後端以釋放資源，再啟動忙碌日測試後端。
  await normalRun.backend.stop();
  await sleep(400);
  const normalLeft = normalRun.backend.leftovers();
  report.check('', '常规情境收尾：测试后端与假 CLI 已全部结束', normalLeft.length === 0, normalLeft.join('；'));
  normalRun.backend.cleanup();
  normalRun = null;

  // ──────────────── 2. 忙碌日情境（7 位活躍成員、60 項任務，四種畫面） ────────────────
  busyRun = await startSeededBackend({
    server: opts.server,
    app: opts.app,
    bridge: opts.bridge,
    scenario: 'delivery',
    dataBuilder: buildBusyDayData,
    live: false,
    keep: opts.keep,
  });
  const busyBackend = busyRun.backend;
  const busyTeamId = busyRun.seeded.teamId;
  const wokeLeader = await busyBackend.api(
    'POST',
    `/teams/${busyTeamId}/members/${encodeURIComponent('pending:b-lead')}/wake`,
    {},
  );
  const busyLeaderId = wokeLeader.sessionId ?? 'pending:b-lead';
  await until('忙碌日统筹空闲', async () => (await busyBackend.live(busyLeaderId))?.cli?.state === 'idle', 45000);

  const busySnap = await busyBackend.api('GET', `/teams/${busyTeamId}/timeline`);
  report.check(
    '',
    '忙碌日真实 /timeline 返回 7 位活跃成员与约 60 项任务（truncated 为 false）',
    (busySnap?.members?.length ?? 0) >= 8 &&
      (busySnap?.segments?.length ?? 0) >= 60 &&
      busySnap?.truncated === false,
    `members=${busySnap?.members?.length}, segments=${busySnap?.segments?.length}, truncated=${busySnap?.truncated}`,
  );

  for (const view of opts.views) {
    let page = null;
    try {
      page = await openApp(browser, busyBackend, view, { hash: `#/s/${busyLeaderId}` });
      await applyOfficialTheme(page, view);
      await waitText(page, '流程', { timeout: 25000 });
      await click(page, view, '流程', { exact: true });
      await waitText(page, '按时间', { timeout: 20000 });
      await click(page, view, '按时间', { exact: true });
      await waitText(page, '正在进行', { timeout: 20000 });
      await sleep(700);

      const noOverflow = await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth + 1,
      );
      await shoot(page, report, view, '03-timeline-busy');

      const texts = await collectTexts(page, view, { steps: 5 });
      const hasFold = texts.some((t) => t.includes('展开本时段其余'));
      const noFalseTruncated = !texts.some((t) => t.includes('仅显示较新的部分'));
      const hasPaused = texts.some((t) => t.includes('已暂停'));
      const hasFailedVerify = texts.some((t) => t.includes('验证失败'));
      report.check(
        view,
        '忙碌日显示时段收合、已暂停与失败验证，无水平溢出且未误报截断',
        noOverflow && hasFold && noFalseTruncated && hasPaused && hasFailedVerify,
        `overflow=${!noOverflow}, fold=${hasFold}, noTrunc=${noFalseTruncated}, paused=${hasPaused}, failVerify=${hasFailedVerify}`,
      );
    } catch (err) {
      report.check(view, '忙碌日流程', false, String(err?.message ?? err).slice(0, 1500));
      if (page) await shoot(page, report, view, 'error-busy').catch(() => {});
    } finally {
      await page?.context().close().catch(() => {});
    }
  }
} catch (err) {
  report.check('', '执行', false, String(err?.stack ?? err).slice(0, 1500));
} finally {
  await browser?.close().catch(() => {});
  for (const [label, runObj] of [
    ['常规', normalRun],
    ['忙碌日', busyRun],
  ]) {
    if (runObj?.backend) {
      await runObj.backend.stop().catch(() => {});
      await sleep(500);
      try {
        const left = runObj.backend.leftovers();
        report.check('', `${label}收尾：测试后端与假 CLI 已全部结束`, left.length === 0, left.join('；'));
      } catch (err) {
        report.check('', `${label}收尾：测试后端与假 CLI 已全部结束`, false, String(err?.message ?? err));
      }
      runObj.backend.cleanup();
    }
  }
  report.write();
  console.log(`检查 ${report.checks.length} 项，失败 ${report.failed} 项；报告在 ${report.dir}`);
  process.exitCode = report.failed ? 1 : 0;
}
