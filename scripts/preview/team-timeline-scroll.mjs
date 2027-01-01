#!/usr/bin/env node
// 团队「需求 → 按时间」长列表（近 7 天）滚动与状态保留预览脚本：
// - 接真实测试后端，灌入跨 7 天的 30 余项完成与进行中记录；
// - 桌面端以鼠标滚轮、手机端以手指滑动一路滚至最底部并截图；
// - 核对顶部「按需求｜按时间｜动态」固定不动、最底部最早一项完整露在输入卡上方不被遮挡，
//   以及切到「按需求」再切回「按时间」保留原本的底部滚动位置。
// 用法：node scripts/preview/team-timeline-scroll.mjs --server <tap-code-server> --app <app/build/web> --out <目录>
import { buildDeliveryScenario, startSeededBackend } from './flow-seed.mjs';
import {
  click,
  enableSemantics,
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
const OLDEST_TITLE = '最早完成项：跨端离线快照与索引归档校验';

function buildSevenDayData({ projectDir, nowMs }) {
  const base = buildDeliveryScenario({ projectDir, nowMs });
  base.members = [
    { sessionId: 'pending:s-lead', displayName: '统筹', role: 'leader', agent: 'claude', sortOrder: 0 },
    { sessionId: 'pending:s-m0', displayName: '前端开发', role: 'member', agent: 'agy', sortOrder: 1 },
    { sessionId: 'pending:s-m1', displayName: '后端开发', role: 'member', agent: 'codex', sortOrder: 2 },
    { sessionId: 'pending:s-m2', displayName: '全栈开发', role: 'member', agent: 'claude', sortOrder: 3 },
    { sessionId: 'pending:s-m3', displayName: '系统架构', role: 'member', agent: 'claude', sortOrder: 4 },
  ];
  base.leaderSessionId = 'pending:s-lead';
  const workers = ['pending:s-m0', 'pending:s-m1', 'pending:s-m2', 'pending:s-m3'];
  const titles = [
    '桌面与手机长列表惯性滚动及滚动条一致性校验',
    '核心池共享目录增量同步与冲突提示文案整理',
    '会话重连后快照版本比对与输入权自动恢复',
    '需求流程图双栏分支等高对齐与返工虚线绘制',
    '代码块横向滚动边界与暗色主题语法配色校准',
    '终端审批多行脚本保留缩进与空行完整性检查',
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

  // 28 项跨近 7 天的已完成任务（最远距今约 156 小时，即 6.5 天前）
  const totalDone = 28;
  for (let i = 0; i < totalDone; i++) {
    const sid = workers[i % workers.length];
    const code = `T${i + 1}`;
    const tid = `sd-${i + 1}`;
    const isOldest = i === totalDone - 1;
    const title = isOldest ? OLDEST_TITLE : `${titles[i % titles.length]}（第 ${totalDone - i} 阶段）`;
    const hoursAgo = 2 + i * 5.5;
    const endAt = Math.round(nowMs - hoursAgo * HR);
    const startAt = endAt - (24 + (i % 4) * 11) * MIN;

    base.tasks.push({
      id: tid,
      code,
      title,
      prompt: title,
      assigneeSessionId: sid,
      status: 'done',
      worktreeBranch: null,
      requirementId: 'R1',
      batchId: 'B1',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: `sdq-${i + 1}`,
      waitReason: null,
      createdAt: startAt - 2 * MIN,
      updatedAt: endAt,
      deliveredAt: startAt,
      finishedAt: endAt,
    });
    base.attempts.push({
      id: `sdatt-${i + 1}`,
      taskId: tid,
      sessionId: sid,
      queueId: `sdq-${i + 1}`,
      parentAttemptId: null,
      kind: 'assign',
      digest: `sha256:sd-${i + 1}`,
      queuedAt: startAt - MIN,
      writeStartedAt: startAt,
      writeFinishedAt: startAt + 150,
      writtenAt: startAt + 150,
      writeState: 'written',
      confirmedAt: startAt + 800,
      eventAt: startAt + 800,
      eventKey: `sdev-${i + 1}`,
      corroborated: 1,
      body: title,
    });
    base.watchdogWork.push({
      attemptId: `sdatt-${i + 1}`,
      progressAt: endAt,
      turnOpen: 0,
      replyKey: `sdrep-${i + 1}`,
      reportKind: 'conclusion',
      conclusionKey: `sdconc-${i + 1}`,
      inheritsInput: 1,
      concludedAt: endAt,
    });
  }

  // 2 项正在进行的任务
  for (const [idx, sid, code, title] of [
    [0, 'pending:s-m0', 'T30', '按时间视图补回纵向滚动容器与位置记忆'],
    [1, 'pending:s-m1', 'T31', '验证近七天跨日任务与织线布面滑到底部显示'],
  ]) {
    const startAt = nowMs - (22 - idx * 7) * MIN;
    const tid = `sd-open-${idx}`;
    base.tasks.push({
      id: tid,
      code,
      title,
      prompt: title,
      assigneeSessionId: sid,
      status: 'running',
      worktreeBranch: null,
      requirementId: 'R1',
      batchId: 'B2',
      reworkOf: null,
      reviewOf: null,
      stage: 'develop',
      queueId: `sdoq-${idx}`,
      waitReason: null,
      createdAt: startAt - 2 * MIN,
      updatedAt: nowMs - MIN,
      deliveredAt: startAt,
      finishedAt: null,
    });
    base.attempts.push({
      id: `sdoatt-${idx}`,
      taskId: tid,
      sessionId: sid,
      queueId: `sdoq-${idx}`,
      parentAttemptId: null,
      kind: 'assign',
      digest: `sha256:sdo-${idx}`,
      queuedAt: startAt - MIN,
      writeStartedAt: startAt,
      writeFinishedAt: startAt + 150,
      writtenAt: startAt + 150,
      writeState: 'written',
      confirmedAt: startAt + 800,
      eventAt: startAt + 800,
      eventKey: `sdoev-${idx}`,
      corroborated: 1,
      body: title,
    });
    base.watchdogWork.push({
      attemptId: `sdoatt-${idx}`,
      progressAt: nowMs - MIN,
      turnOpen: 1,
      replyKey: null,
      reportKind: null,
      conclusionKey: null,
      inheritsInput: 1,
      concludedAt: null,
    });
  }

  base.verifies = JSON.parse(JSON.stringify(base.verifies).replaceAll('pending:lead', 'pending:s-lead'));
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

async function touchDragUp(cdp, x, startY, endY) {
  await cdp.send('Input.dispatchTouchEvent', {
    type: 'touchStart',
    touchPoints: [{ x, y: startY, radiusX: 4, radiusY: 4, force: 1, id: 1 }],
  });
  const steps = 10;
  for (let i = 1; i <= steps; i++) {
    const y = Math.round(startY + ((endY - startY) * i) / steps);
    await cdp.send('Input.dispatchTouchEvent', {
      type: 'touchMove',
      touchPoints: [{ x, y, radiusX: 4, radiusY: 4, force: 1, id: 1 }],
    });
    await sleep(16);
  }
  await cdp.send('Input.dispatchTouchEvent', {
    type: 'touchEnd',
    touchPoints: [],
  });
}

let seededRun = null;
let browser = null;

try {
  seededRun = await startSeededBackend({
    server: opts.server,
    app: opts.app,
    bridge: opts.bridge,
    scenario: 'delivery',
    dataBuilder: buildSevenDayData,
    live: false,
    keep: opts.keep,
  });
  const { backend, seeded } = seededRun;
  const teamId = seeded.teamId;
  const wokeLeader = await backend.api(
    'POST',
    `/teams/${teamId}/members/${encodeURIComponent('pending:s-lead')}/wake`,
    {},
  );
  const leaderId = wokeLeader.sessionId ?? 'pending:s-lead';
  await until('统筹会话空闲', async () => (await backend.live(leaderId))?.cli?.state === 'idle', 45000);

  browser = await chromium.launch();

  for (const view of opts.views) {
    let page = null;
    try {
      page = await openApp(browser, backend, view, { hash: `#/s/${leaderId}` });
      await applyOfficialTheme(page, view);
      await waitText(page, '需求', { timeout: 25000 });
      await click(page, view, /^需求/);
      await waitText(page, '按时间', { timeout: 20000 });
      await click(page, view, '按时间', { exact: true });
      await waitText(page, '正在进行', { timeout: 20000 });
      await sleep(700);

      // 切换时间范围到「近 7 天」以加载完整长列表
      await click(page, view, /^时间范围[:：]/);
      await sleep(400);
      await click(page, view, '近 7 天', { exact: true });
      await sleep(1200);

      const beforeNodes = await nodes(page);
      const byTimeTabBefore = beforeNodes.find((n) => normalize(n.label) === '按时间');
      const topYBefore = byTimeTabBefore ? byTimeTabBefore.top : null;

      // 桌面用滚轮，手机用真实触控滑动（CDP touchStart/touchMove/touchEnd），一路滚至最底部
      const cdp = view.mobile ? await page.context().newCDPSession(page) : null;
      const scrollX = view.mobile ? Math.round(view.width * 0.72) : Math.round(view.width * 0.62);
      for (let step = 0; step < 18; step++) {
        if (view.mobile) {
          await touchDragUp(cdp, scrollX, Math.round(view.height * 0.72), Math.round(view.height * 0.24));
          await sleep(280);
        } else {
          await page.mouse.move(scrollX, Math.round(view.height * 0.48));
          await page.mouse.wheel(0, 560);
          await sleep(220);
        }
      }
      await cdp?.detach().catch(() => {});
      await sleep(600);

      const afterNodes = await nodes(page);
      const byTimeTabAfter = afterNodes.find((n) => normalize(n.label) === '按时间');
      const topYAfter = byTimeTabAfter ? byTimeTabAfter.top : null;
      const topFixed =
        topYBefore !== null && topYAfter !== null && Math.abs(topYAfter - topYBefore) <= 1.5;
      report.check(
        view,
        '顶部「按需求｜按时间｜动态」切换条滚动后保持固定',
        topFixed,
        `before=${topYBefore}, after=${topYAfter}`,
      );

      const pickLeaf = (list, pred) => {
        const hits = list.filter(pred);
        hits.sort((a, b) => a.area - b.area);
        return hits[0] ?? null;
      };

      const composerNode = pickLeaf(
        afterNodes,
        (n) =>
          (n.role === 'textbox' || n.tag === 'textarea' || n.tag === 'input' || n.area < view.width * 220) &&
          (normalize(n.label).includes('发给团队') || normalize(n.label).includes('会话输入')),
      );
      const oldestNode = pickLeaf(
        afterNodes,
        (n) => n.role === 'button' && normalize(n.label).includes(normalize(OLDEST_TITLE)),
      );
      // 输入框外框（Composer 卡片）上缘略高于内部文本框约 10px，核对最末项完整露在输入卡上方不被遮挡
      const composerTop = composerNode ? composerNode.top - 8 : view.height - 96;
      const oldestVisibleAboveComposer = Boolean(
        oldestNode &&
          oldestNode.top >= (byTimeTabAfter ? byTimeTabAfter.bottom : 60) &&
          oldestNode.bottom <= composerTop + 2,
      );
      report.check(
        view,
        '滚到底部后 7 天内最早一项完整露在输入卡上方不被遮挡',
        oldestVisibleAboveComposer,
        `oldest=${oldestNode ? `${Math.round(oldestNode.top)}..${Math.round(oldestNode.bottom)}` : 'missing'}, composerTop=${Math.round(composerTop)}`,
      );

      await shoot(page, report, view, '01-timeline-7d-scrolled-bottom');

      // 切到「按需求」再切回「按时间」，底部位置应保留
      await click(page, view, '按需求', { exact: true });
      await sleep(500);
      await click(page, view, '按时间', { exact: true });
      await sleep(600);
      const roundTripNodes = await nodes(page);
      const roundTripOldest = pickLeaf(
        roundTripNodes,
        (n) => n.role === 'button' && normalize(n.label).includes(normalize(OLDEST_TITLE)),
      );
      const preserved = Boolean(
        roundTripOldest && roundTripOldest.bottom <= composerTop + 4 && roundTripOldest.top >= 60,
      );
      report.check(
        view,
        '切到「按需求」再切回「按时间」保留底部滚动位置不跳回顶端',
        preserved,
        `roundTripOldest=${roundTripOldest ? `${Math.round(roundTripOldest.top)}..${Math.round(roundTripOldest.bottom)}` : 'missing'}`,
      );
    } catch (err) {
      report.check(view, '按时间长列表滚动预览', false, String(err?.message ?? err).slice(0, 1500));
      if (page) await shoot(page, report, view, 'error-timeline-scroll').catch(() => {});
    } finally {
      await page?.context().close().catch(() => {});
    }
  }
} catch (err) {
  report.check('', '执行', false, String(err?.stack ?? err).slice(0, 1500));
} finally {
  await browser?.close().catch(() => {});
  if (seededRun?.backend) {
    await seededRun.backend.stop().catch(() => {});
    await sleep(500);
    try {
      const left = seededRun.backend.leftovers();
      report.check('', '收尾：测试后端与假 CLI 已全部结束', left.length === 0, left.join('；'));
    } catch (err) {
      report.check('', '收尾：测试后端与假 CLI 已全部结束', false, String(err?.message ?? err));
    }
    seededRun.backend.cleanup();
  }
  report.write();
  console.log(`检查 ${report.checks.length} 项，失败 ${report.failed} 项；报告在 ${report.dir}`);
  process.exitCode = report.failed ? 1 : 0;
}
