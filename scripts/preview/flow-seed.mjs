#!/usr/bin/env node
// 團隊流程預覽與壓力測試的資料灌入工具（只寫進測試後端的暫存資料目錄，絕不碰正式資料庫）。
//
// 三種內建情境：
// - prototype：對應原型的 4 項開放需求（R1 Windows 端支持、R2 私有版发布、R3 会话断线恢复、R4 团队面板优化）：
//   3 人執行（小林 codex、阿泽 claude、小禾 agy）、1 人排隊（阿宁）、介面審查通過且核心待審（T40 pass / T41 未審）、
//   初審要求修改且返工 1 次後複審排隊（T46 rework + retry -> T47 第 2 輪 -> T48 排隊）、整合驗證失敗（B6 / vj-42）、
//   一張統筹提問卡（live 模式由假 CLI 觸發 AskUserQuestion），另加 1 筆未歸屬任務（T12）與 1 個已取消需求（R5）。
// - stress：20 個開放需求（R1..R20）、200 個任務（含未歸屬任務與已取消需求），混合並行執行、排隊、等待資源、
//   多輪返工（最多 3 輪）、重試、部分與完整審查、驗證通過／失敗／歷史、受阻任務與看守事故，成員跨需求重複負責。
// - steps：原型的需求與成員，加上統筹記下的任務階段（方案到交付都有、含原名與沒記的）、計畫步驟（計畫中、完成、不適用、
//   取消，含接到任務的）與依賴（同需求、跨需求、已滿足與未滿足、只滿足一筆、已移除、之後的核心才會寫的共同等待）。
//   記錄照統筹命令的順序重播並套用核心的寫入檢查（`replayPlanCommands`），見 buildStepsScenario 的說明。
//
// 用法：
//   node scripts/preview/flow-seed.mjs seed --data-dir <暫存目錄> [--scenario prototype|stress|steps|delivery] [--server <執行檔>] [--project-dir <目錄>]
//   node scripts/preview/flow-seed.mjs verify --server <執行檔> [--app <網頁目錄>] [--scenario prototype|stress|steps|delivery|all] [--no-live] [--save-flow <目錄>]
//   （--save-flow 把每個情境的 /flow 快照存成 <目錄>/<情境>.json；前端測試的樣例 app/test/fixtures/flow/steps.json 就是這樣取的）
//
// 也可由預覽腳本匯入使用：`seedDataDir`、`startSeededBackend`、`activateLiveFlow`、`assertSafeTempDataDir`、`assertDataDirNotInUse`。
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { guardedPattern, startBackend, until } from './kit.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');

export const SCENARIOS = ['prototype', 'stress', 'steps', 'delivery'];

// ---- 安全檢查：拒絕正式資料目錄、非暫存路徑，以及後端正在使用的資料目錄 ----

function normalizePath(target) {
  return path.resolve(String(target)).replace(/\/+$/, '') || '/';
}

/// 解析目標路徑（含尚未建立的尾端目錄）：把最近一個已存在的祖先做 realpath，攔截指向正式目錄的符號連結。
export function resolveRealish(targetPath) {
  const abs = normalizePath(targetPath);
  const tail = [];
  let cursor = abs;
  while (!fs.existsSync(cursor)) {
    const parent = path.dirname(cursor);
    if (parent === cursor) break;
    tail.unshift(path.basename(cursor));
    cursor = parent;
  }
  let base = cursor;
  try {
    base = fs.realpathSync(cursor);
  } catch {
    base = cursor;
  }
  return normalizePath(tail.length ? path.join(base, ...tail) : base);
}

function isSameOrInside(candidate, root) {
  const normRoot = normalizePath(root);
  const normCand = normalizePath(candidate);
  if (normRoot === '/') return true;
  return normCand === normRoot || normCand.startsWith(`${normRoot}/`);
}

function isStrictSubdir(candidate, root) {
  const normRoot = normalizePath(root);
  const normCand = normalizePath(candidate);
  if (normRoot === '/') return false;
  return normCand.startsWith(`${normRoot}/`);
}

/// 檢查資料目錄必須是暫存根目錄底下的子目錄，明確拒絕 /var/lib/tap-code 等正式資料目錄與家目錄。
export function assertSafeTempDataDir(dataDir, { env = process.env } = {}) {
  if (typeof dataDir !== 'string' || !dataDir.trim()) {
    throw new Error('拒绝灌入：未指定临时数据目录（--data-dir）');
  }
  const rawAbs = normalizePath(dataDir);
  const realAbs = resolveRealish(rawAbs);

  const forbiddenRoots = [
    REPO,
    '/var/lib/tap-code',
    '/var/lib',
    '/etc',
    '/usr',
    '/opt',
    '/root',
    '/home',
    '/Users',
    '/Library',
  ];
  if (env.HOME) {
    forbiddenRoots.push(path.join(env.HOME, '.local/share'));
    forbiddenRoots.push(path.join(env.HOME, 'Library/Application Support'));
  }
  if (env.XDG_DATA_HOME) forbiddenRoots.push(env.XDG_DATA_HOME);
  if (env.TAP_CODE_DATA_DIR) forbiddenRoots.push(env.TAP_CODE_DATA_DIR);

  for (const dir of forbiddenRoots) {
    const resolvedDir = resolveRealish(dir);
    if (isSameOrInside(rawAbs, dir) || isSameOrInside(realAbs, resolvedDir)) {
      throw new Error(`拒绝灌入正式或受保护的数据目录：${dataDir}（解析为 ${realAbs}，命中禁止路径 ${dir}）`);
    }
  }

  const allowedTempRoots = [...new Set(['/tmp', '/var/tmp', '/private/tmp', '/private/var/tmp', os.tmpdir()].map(resolveRealish))];
  const inTempRoot = allowedTempRoots.some((root) => isStrictSubdir(realAbs, root));
  if (!inTempRoot) {
    throw new Error(
      `拒绝灌入非临时目录：${dataDir}（解析为 ${realAbs}）；数据目录必须位于临时目录（${allowedTempRoots.join('、')}）的子目录内`,
    );
  }
  return realAbs;
}

/// 探測一個 Unix domain socket 是否仍有後端或保管程序在監聽。
function probeUnixSocket(sockPath, timeoutMs = 500) {
  return new Promise((resolve) => {
    if (!fs.existsSync(sockPath)) {
      resolve(false);
      return;
    }
    let settled = false;
    const finish = (alive) => {
      if (settled) return;
      settled = true;
      try {
        sock.destroy();
      } catch {}
      resolve(alive);
    };
    const sock = net.createConnection({ path: sockPath });
    sock.setTimeout(timeoutMs, () => finish(true));
    sock.once('connect', () => finish(true));
    sock.once('error', () => finish(false));
  });
}

function findServerProcessesUsing(dirPath) {
  const pattern = guardedPattern(dirPath);
  const res = spawnSync('pgrep', ['-af', '--', pattern], { encoding: 'utf8' });
  if (res.error) return [];
  if (res.status !== 0 && res.status !== 1) return [];
  return (res.stdout || '')
    .split('\n')
    .filter(Boolean)
    .filter((line) => /\btap-code-server\b/.test(line));
}

/// 檢查目標資料目錄目前沒有執行中的後端或保管程序（探測 hooks.sock、holders/*.sock 與執行中程序）。
export async function assertDataDirNotInUse(dataDir) {
  const rawAbs = normalizePath(dataDir);
  const realAbs = resolveRealish(rawAbs);

  const hooksSock = path.join(realAbs, 'hooks.sock');
  if (await probeUnixSocket(hooksSock)) {
    throw new Error(`拒绝灌入：后端正在使用该数据目录（活跃套接字 ${hooksSock}）`);
  }

  const holdersDir = path.join(realAbs, 'holders');
  if (fs.existsSync(holdersDir)) {
    for (const entry of fs.readdirSync(holdersDir)) {
      if (!entry.endsWith('.sock')) continue;
      const sock = path.join(holdersDir, entry);
      if (await probeUnixSocket(sock)) {
        throw new Error(`拒绝灌入：保管程序正在使用该数据目录（活跃套接字 ${sock}）`);
      }
    }
  }

  const candidates = [...new Set([rawAbs, realAbs])];
  for (const dir of candidates) {
    const procs = findServerProcessesUsing(dir);
    if (procs.length > 0) {
      throw new Error(`拒绝灌入：检测到后端进程正在使用该数据目录（${procs[0]}）`);
    }
  }
}

// ---- 情境建構器：純資料產生，照 server/src/storage.rs 現有資料表結構 ----

function makeAttention({ id, taskId, attemptId, sessionId, kind, since, lastProgressAt = null, reason, actions = ['remind', 'reassign'] }) {
  return {
    id,
    taskId,
    attemptId,
    sessionId,
    kind,
    since,
    lastProgressAt,
    evidenceLevel: 'strong',
    deliveryState: 'none',
    reason,
    actions,
    approvalId: null,
    replyKey: null,
  };
}

function makeVerifyJob({
  id,
  teamId,
  name,
  group = 'default',
  branch = 'main',
  commit = 'a1b2c3d4e5f6',
  tree = 'tree-flow-seed',
  projectDir,
  logPath,
  requesters,
  requests,
  status,
  queuedAt,
  startedAt,
  finishedAt,
  exitCode,
  failedTests = [],
  tail = '',
  batches = null,
}) {
  return {
    id,
    team: teamId,
    name,
    group,
    limit: 1,
    command: `echo verify ${name}`,
    timeoutMinutes: 30,
    commit,
    tree,
    definitionHash: `def-${name}`,
    repo: projectDir,
    branch,
    snapshot: path.join(projectDir, '.verify-snapshot'),
    logPath,
    requesters,
    status,
    queuedAt,
    startedAt,
    finishedAt,
    exitCode,
    tail,
    pendingDelivery: [],
    noticePending: false,
    noticeStaged: false,
    failedTests,
    requestedAt: Math.max(...Object.values(requests), queuedAt),
    requests,
    // 按批次要求（`team verify --batch`）時記下的批次與輪次。
    ...(batches ? { batches } : {}),
  };
}

/// 情境 1：原型 4 項開放需求 + 未歸屬任務 + 已取消需求。
export function buildPrototypeScenario({ projectDir = '/var/tmp/flow-seed-project', nowMs = Date.now() } = {}) {
  const min = 60_000;
  const hr = 60 * min;
  const day = 24 * hr;

  const projectId = 'proj-flow-proto';
  const teamId = 'team-flow-proto';
  const teamName = '流程预览团队';
  const createdAt = nowMs - 3 * day;

  const members = [
    { sessionId: 'pending:lead', displayName: '统筹', role: 'leader', agent: 'claude', sortOrder: 0 },
    { sessionId: 'pending:lin', displayName: '小林', role: 'member', agent: 'codex', sortOrder: 1 },
    { sessionId: 'pending:ze', displayName: '阿泽', role: 'member', agent: 'claude', sortOrder: 2 },
    { sessionId: 'pending:he', displayName: '小禾', role: 'member', agent: 'agy', sortOrder: 3 },
    { sessionId: 'pending:ning', displayName: '阿宁', role: 'member', agent: 'claude', sortOrder: 4 },
    { sessionId: 'pending:qiao', displayName: '小乔', role: 'member', agent: 'codex', sortOrder: 5 },
  ];

  const requirements = [
    { id: 'R1', title: 'Windows 端支持', quote: '支持 Windows 原生客户端与内核', status: 'open', createdAt: nowMs - 2 * day, updatedAt: nowMs - 5 * min, finishedAt: null },
    { id: 'R2', title: '私有版发布', quote: '完成私有版签名与打包流程', status: 'open', createdAt: nowMs - 2 * day + hr, updatedAt: nowMs - 8 * min, finishedAt: null },
    { id: 'R3', title: '会话断线恢复', quote: '断线重连后恢复最新状态与输入权', status: 'open', createdAt: nowMs - day, updatedAt: nowMs - 3 * min, finishedAt: null },
    { id: 'R4', title: '团队面板优化', quote: '优化面板布局与移动端滚动体验', status: 'open', createdAt: nowMs - day - 2 * hr, updatedAt: nowMs - 4 * min, finishedAt: null },
    { id: 'R5', title: '主题切换', quote: '旧版静态主题切换方案（已取消）', status: 'cancelled', createdAt: nowMs - 3 * day, updatedAt: nowMs - day, finishedAt: nowMs - day },
  ];

  const batches = [
    { id: 'B6', requirementId: 'R4', title: '面板布局', status: 'integrating', mergedCommit: null, startedAt: nowMs - 5 * hr, updatedAt: nowMs - 10 * min, endedAt: null, integratingAt: nowMs - 12 * min },
    { id: 'B7', requirementId: 'R1', title: 'Windows 内核与客户端', status: 'running', mergedCommit: null, startedAt: nowMs - 8 * hr, updatedAt: nowMs - 5 * min, endedAt: null, integratingAt: null },
    { id: 'B8', requirementId: 'R2', title: '私有版打包', status: 'running', mergedCommit: null, startedAt: nowMs - 6 * hr, updatedAt: nowMs - 8 * min, endedAt: null, integratingAt: null },
    { id: 'B9', requirementId: 'R3', title: '断线恢复', status: 'running', mergedCommit: null, startedAt: nowMs - 4 * hr, updatedAt: nowMs - 3 * min, endedAt: null, integratingAt: null },
    { id: 'B5', requirementId: 'R5', title: '主题切换草案', status: 'cancelled', mergedCommit: null, startedAt: nowMs - 2 * day, updatedAt: nowMs - day, endedAt: nowMs - day, integratingAt: null },
  ];

  const tasks = [
    // R1：界面审查通过（T40 done + pass），核心待审且执行中（T41 running + 小林）
    {
      id: 't-40', code: 'T40', assigneeSessionId: 'pending:qiao', title: '客户端界面适配',
      status: 'done', worktreeBranch: 'team/win-ui', requirementId: 'R1', batchId: 'B7', reworkOf: null,
      queueId: 'q-proto-t40', waitReason: null, prompt: '完成 Windows 客户端窗口与快捷键界面适配。',
      createdAt: nowMs - 7 * hr, updatedAt: nowMs - 2 * hr, deliveredAt: nowMs - 7 * hr + 1000, finishedAt: nowMs - 2 * hr,
    },
    {
      id: 't-41', code: 'T41', assigneeSessionId: 'pending:lin', title: '内核适配',
      status: 'running', worktreeBranch: 'team/win-core', requirementId: 'R1', batchId: 'B7', reworkOf: null,
      queueId: 'q-proto-t41', waitReason: null, prompt: '实现 Windows 进程树托管与终端会话兼容。',
      createdAt: nowMs - 90 * min, updatedAt: nowMs - 5 * min, deliveredAt: nowMs - 89 * min, finishedAt: null,
    },
    // R2：打包执行中（T44 running + 阿泽）
    {
      id: 't-44', code: 'T44', assigneeSessionId: 'pending:ze', title: '打包与签名脚本',
      status: 'running', worktreeBranch: 'team/private-pkg', requirementId: 'R2', batchId: 'B8', reworkOf: null,
      queueId: 'q-proto-t44', waitReason: null, prompt: '整理私有版构建打包流程与产物校验。',
      createdAt: nowMs - 80 * min, updatedAt: nowMs - 8 * min, deliveredAt: nowMs - 79 * min, finishedAt: null,
    },
    // R3：复现 done（T45）-> 首轮开发 done + 初审要求修改（T46，含 1 次重试）-> 返工 1 次执行中（T47，小禾）-> 复审排队（T48，阿宁）
    {
      id: 't-45', code: 'T45', assigneeSessionId: 'pending:he', title: '断线场景复现',
      status: 'done', worktreeBranch: 'team/reconnect-repro', requirementId: 'R3', batchId: 'B9', reworkOf: null,
      queueId: 'q-proto-t45', waitReason: null, prompt: '构造网络抖动与重连复现用例。',
      createdAt: nowMs - 4 * hr, updatedAt: nowMs - 3 * hr, deliveredAt: nowMs - 4 * hr + 1000, finishedAt: nowMs - 3 * hr,
    },
    {
      id: 't-46', code: 'T46', assigneeSessionId: 'pending:he', title: '首轮开发：重连状态同步',
      status: 'done', worktreeBranch: 'team/reconnect-fix', requirementId: 'R3', batchId: 'B9', reworkOf: null,
      queueId: 'q-proto-t46-2', waitReason: null, prompt: '补齐断线重连后的快照重拉与版本号校验。',
      createdAt: nowMs - 3 * hr, updatedAt: nowMs - 50 * min, deliveredAt: nowMs - 170 * min, finishedAt: nowMs - 50 * min,
    },
    {
      id: 't-47', code: 'T47', assigneeSessionId: 'pending:he', title: '第 2 轮修复：乱序事件丢弃',
      status: 'running', worktreeBranch: 'team/reconnect-fix', requirementId: 'R3', batchId: 'B9', reworkOf: 'T46',
      queueId: 'q-proto-t47', waitReason: null, prompt: '按初审意见修复旧版本快照覆盖新状态的问题。',
      createdAt: nowMs - 40 * min, updatedAt: nowMs - 3 * min, deliveredAt: nowMs - 39 * min, finishedAt: null,
    },
    {
      id: 't-48', code: 'T48', assigneeSessionId: 'pending:ning', title: '复审：断线恢复与乱序回归',
      status: 'pending', worktreeBranch: 'team/reconnect-review', requirementId: 'R3', batchId: 'B9', reworkOf: null,
      queueId: 'q-proto-t48', waitReason: null, prompt: '复审 T47 修复内容并核对乱序场景测试。',
      createdAt: nowMs - 20 * min, updatedAt: nowMs - 20 * min, deliveredAt: null, finishedAt: null,
    },
    // R4：面板布局 done + pass（T49），整合中（B6），验证失败（vj-42）
    {
      id: 't-49', code: 'T49', assigneeSessionId: 'pending:qiao', title: '面板布局与窄屏适配',
      status: 'done', worktreeBranch: 'team/dashboard-layout', requirementId: 'R4', batchId: 'B6', reworkOf: null,
      queueId: 'q-proto-t49', waitReason: null, prompt: '调整团队面板卡片间距与窄屏滚动区域。',
      createdAt: nowMs - 5 * hr, updatedAt: nowMs - 30 * min, deliveredAt: nowMs - 5 * hr + 1000, finishedAt: nowMs - 30 * min,
    },
    // R5（已取消需求）：1 done + 2 cancelled
    {
      id: 't-50', code: 'T50', assigneeSessionId: 'pending:qiao', title: '主题配色调研',
      status: 'done', worktreeBranch: 'team/theme-research', requirementId: 'R5', batchId: 'B5', reworkOf: null,
      queueId: 'q-proto-t50', waitReason: null, prompt: '梳理旧版主题字段与切换逻辑。',
      createdAt: nowMs - 2 * day, updatedAt: nowMs - day - 4 * hr, deliveredAt: nowMs - 2 * day + 1000, finishedAt: nowMs - day - 4 * hr,
    },
    {
      id: 't-51', code: 'T51', assigneeSessionId: 'pending:ze', title: '静态主题开关实现',
      status: 'cancelled', worktreeBranch: 'team/theme-toggle', requirementId: 'R5', batchId: 'B5', reworkOf: null,
      queueId: null, waitReason: null, prompt: '实现旧版静态主题切换按钮（需求取消）。',
      createdAt: nowMs - 2 * day + hr, updatedAt: nowMs - day, deliveredAt: nowMs - 2 * day + hr + 1000, finishedAt: nowMs - day,
    },
    {
      id: 't-52', code: 'T52', assigneeSessionId: 'pending:ning', title: '主题切换文档补充',
      status: 'cancelled', worktreeBranch: null, requirementId: 'R5', batchId: 'B5', reworkOf: null,
      queueId: null, waitReason: null, prompt: '补充旧版主题切换文档（需求取消）。',
      createdAt: nowMs - 2 * day + 2 * hr, updatedAt: nowMs - day, deliveredAt: null, finishedAt: nowMs - day,
    },
    // 未归属任务（无 requirement_id、无 batch_id；小乔空闲、无 turn_open，属于已送达未见执行，不计入 3 位执行中成员）
    {
      id: 't-12', code: 'T12', assigneeSessionId: 'pending:qiao', title: '旧任务：清理历史脚本日志',
      status: 'running', worktreeBranch: null, requirementId: null, batchId: null, reworkOf: null,
      queueId: 'q-proto-t12', waitReason: null, prompt: '清理旧版构建脚本残留日志。',
      createdAt: nowMs - 3 * day + 2 * hr, updatedAt: nowMs - 3 * hr, deliveredAt: nowMs - 3 * day + 2 * hr + 1000, finishedAt: null,
    },
  ];

  const reviews = [
    { id: 'rv-40', taskId: 't-40', reviewerSessionId: 'pending:lead', must: 0, should: 0, optional: 1, verdict: 'pass', reportPath: '.tap-code/reviews/T40.md', createdAt: nowMs - 100 * min },
    { id: 'rv-46', taskId: 't-46', reviewerSessionId: 'pending:lead', must: 1, should: 1, optional: 0, verdict: 'rework', reportPath: '.tap-code/reviews/T46.md', createdAt: nowMs - 45 * min },
    { id: 'rv-49', taskId: 't-49', reviewerSessionId: 'pending:lead', must: 0, should: 0, optional: 0, verdict: 'pass', reportPath: '.tap-code/reviews/T49.md', createdAt: nowMs - 20 * min },
  ];

  const attempts = [
    // 执行中 3 项：write_state='written'、confirmed_at 非空、corroborated=1
    {
      id: 'att-41-1', taskId: 't-41', sessionId: 'pending:lin', queueId: 'q-proto-t41', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t41', queuedAt: nowMs - 90 * min, writeStartedAt: nowMs - 89 * min,
      writeFinishedAt: nowMs - 89 * min + 200, writtenAt: nowMs - 89 * min + 200, writeState: 'written',
      confirmedAt: nowMs - 89 * min + 1500, eventAt: nowMs - 89 * min + 1500, eventKey: 'ev-t41-1', corroborated: 1,
      body: '实现 Windows 进程树托管与终端会话兼容。',
    },
    {
      id: 'att-44-1', taskId: 't-44', sessionId: 'pending:ze', queueId: 'q-proto-t44', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t44', queuedAt: nowMs - 80 * min, writeStartedAt: nowMs - 79 * min,
      writeFinishedAt: nowMs - 79 * min + 200, writtenAt: nowMs - 79 * min + 200, writeState: 'written',
      confirmedAt: nowMs - 79 * min + 1200, eventAt: nowMs - 79 * min + 1200, eventKey: 'ev-t44-1', corroborated: 1,
      body: '整理私有版构建打包流程与产物校验。',
    },
    {
      id: 'att-47-1', taskId: 't-47', sessionId: 'pending:he', queueId: 'q-proto-t47', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t47', queuedAt: nowMs - 40 * min, writeStartedAt: nowMs - 39 * min,
      writeFinishedAt: nowMs - 39 * min + 200, writtenAt: nowMs - 39 * min + 200, writeState: 'written',
      confirmedAt: nowMs - 39 * min + 1100, eventAt: nowMs - 39 * min + 1100, eventKey: 'ev-t47-1', corroborated: 1,
      body: '按初审意见修复旧版本快照覆盖新状态的问题。',
    },
    // T46 有一次重试（kind='retry'），用于证明重试不增加返工轮次
    {
      id: 'att-46-1', taskId: 't-46', sessionId: 'pending:he', queueId: 'q-proto-t46-1', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t46-1', queuedAt: nowMs - 3 * hr, writeStartedAt: nowMs - 179 * min,
      writeFinishedAt: nowMs - 179 * min + 200, writtenAt: nowMs - 179 * min + 200, writeState: 'written',
      confirmedAt: nowMs - 179 * min + 1200, eventAt: nowMs - 179 * min + 1200, eventKey: 'ev-t46-1', corroborated: 1,
      body: '首轮派发 T46。',
    },
    {
      id: 'att-46-2', taskId: 't-46', sessionId: 'pending:he', queueId: 'q-proto-t46-2', parentAttemptId: 'att-46-1',
      kind: 'retry', digest: 'sha256:proto-t46-2', queuedAt: nowMs - 171 * min, writeStartedAt: nowMs - 170 * min,
      writeFinishedAt: nowMs - 170 * min + 200, writtenAt: nowMs - 170 * min + 200, writeState: 'written',
      confirmedAt: nowMs - 170 * min + 1000, eventAt: nowMs - 170 * min + 1000, eventKey: 'ev-t46-2', corroborated: 1,
      body: '重试派发 T46（不增加返工轮次）。',
    },
    // T48 排队中：write_state='queued'，尚未送达
    {
      id: 'att-48-1', taskId: 't-48', sessionId: 'pending:ning', queueId: 'q-proto-t48', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t48', queuedAt: nowMs - 20 * min, writeStartedAt: null,
      writeFinishedAt: null, writtenAt: null, writeState: 'queued',
      confirmedAt: null, eventAt: null, eventKey: null, corroborated: 0,
      body: '复审 T47 修复内容并核对乱序场景测试。',
    },
    // T12 未归属任务：已写入但无 confirmed_at / turn_open（仅 assigned，不算执行中）
    {
      id: 'att-12-1', taskId: 't-12', sessionId: 'pending:qiao', queueId: 'q-proto-t12', parentAttemptId: null,
      kind: 'assign', digest: 'sha256:proto-t12', queuedAt: nowMs - 3 * day + 2 * hr, writeStartedAt: nowMs - 3 * day + 2 * hr + 500,
      writeFinishedAt: nowMs - 3 * day + 2 * hr + 800, writtenAt: nowMs - 3 * day + 2 * hr + 800, writeState: 'written',
      confirmedAt: null, eventAt: null, eventKey: null, corroborated: 0,
      body: '清理旧版构建脚本残留日志。',
    },
  ];

  // team_watchdog_work：3 项执行中任务 turn_open=1 且 concluded_at=NULL；已完成任务 concluded_at 非空
  const watchdogWork = [
    { attemptId: 'att-41-1', progressAt: nowMs - 5 * min, turnOpen: 1, replyKey: null, reportKind: null, conclusionKey: null, inheritsInput: 1, concludedAt: null },
    { attemptId: 'att-44-1', progressAt: nowMs - 8 * min, turnOpen: 1, replyKey: null, reportKind: null, conclusionKey: null, inheritsInput: 1, concludedAt: null },
    { attemptId: 'att-47-1', progressAt: nowMs - 3 * min, turnOpen: 1, replyKey: null, reportKind: null, conclusionKey: null, inheritsInput: 1, concludedAt: null },
    { attemptId: 'att-46-2', progressAt: nowMs - 50 * min, turnOpen: 0, replyKey: 'rep-t46', reportKind: 'conclusion', conclusionKey: 'conc-t46', inheritsInput: 1, concludedAt: nowMs - 50 * min },
  ];

  // 1 笔已解除的历史看守事故（不让 prototype 额外增加卡住任务）
  const watchdogIncidents = [
    {
      id: 'inc-proto-t46-1',
      taskId: 't-46',
      attemptId: 'att-46-1',
      kind: 'noProgress',
      since: nowMs - 175 * min,
      resolvedAt: nowMs - 170 * min,
      episode: 1,
      data: makeAttention({
        id: 'inc-proto-t46-1',
        taskId: 't-46',
        attemptId: 'att-46-1',
        sessionId: 'pending:he',
        kind: 'noProgress',
        since: nowMs - 175 * min,
        lastProgressAt: nowMs - 179 * min,
        reason: '任务 T46：已重试并恢复进展',
      }),
    },
  ];

  // R4 / B6 本轮整合验证失败（requestedAt > B6.integratingAt）
  const verifyReqAt = nowMs - 6 * min;
  const verifies = [
    {
      id: 'vj-42',
      name: 'Flutter 相关测试',
      tree: 'tree-proto-b6',
      resource: 'test-runner',
      status: 'failed',
      finished: nowMs - 4 * min,
      data: makeVerifyJob({
        id: 'vj-42',
        teamId,
        name: 'Flutter 相关测试',
        branch: 'team/dashboard-layout',
        commit: 'a1b2c3d4e5f6',
        tree: 'tree-proto-b6',
        projectDir,
        logPath: path.join(projectDir, '.verify-logs/vj-42.log'),
        requesters: ['pending:lead', 'page'],
        requests: { 'pending:lead': verifyReqAt, page: verifyReqAt },
        status: 'failed',
        queuedAt: verifyReqAt,
        startedAt: verifyReqAt + 2000,
        finishedAt: nowMs - 4 * min,
        exitCode: 1,
        failedTests: ['窄屏标题溢出', '列表滚动定位'],
        tail: 'FAILED test/pages/team_dashboard_test.dart :: 窄屏标题溢出\nFAILED test/pages/team_dashboard_test.dart :: 列表滚动定位\n',
      }),
    },
  ];

  const events = [
    {
      kind: 'dispatch', sessionId: 'pending:lead', taskId: 't-40', createdAt: nowMs - 7 * hr,
      payload: { text: '派发任务 T40', assignments: [{ code: 'T40', memberName: '小乔', sessionId: 'pending:qiao', title: '客户端界面适配' }] },
    },
    {
      kind: 'task_done', sessionId: 'pending:lead', taskId: 't-40', createdAt: nowMs - 2 * hr,
      payload: { taskCode: 'T40', taskTitle: '客户端界面适配', status: 'done', summary: 'Windows 界面适配完成并通过审查。', text: '任务 T40 已完成' },
    },
    {
      kind: 'dispatch', sessionId: 'pending:lead', taskId: 't-41', createdAt: nowMs - 90 * min,
      payload: { text: '派发任务 T41', assignments: [{ code: 'T41', memberName: '小林', sessionId: 'pending:lin', title: '内核适配' }] },
    },
    {
      kind: 'dispatch', sessionId: 'pending:lead', taskId: 't-44', createdAt: nowMs - 80 * min,
      payload: { text: '派发任务 T44', assignments: [{ code: 'T44', memberName: '阿泽', sessionId: 'pending:ze', title: '打包与签名脚本' }] },
    },
    {
      kind: 'task_done', sessionId: 'pending:lead', taskId: 't-45', createdAt: nowMs - 3 * hr,
      payload: { taskCode: 'T45', taskTitle: '断线场景复现', status: 'done', summary: '已完成断线重连复现用例。', text: '任务 T45 已完成' },
    },
    {
      kind: 'team_watchdog', sessionId: 'pending:he', taskId: 't-46', createdAt: nowMs - 175 * min,
      payload: { id: 'inc-proto-t46-1', kind: 'noProgress', change: 'opened', taskCode: 'T46', reason: '任务 T46：暂无进展' },
    },
    {
      kind: 'team_watchdog', sessionId: 'pending:he', taskId: 't-46', createdAt: nowMs - 170 * min,
      payload: { id: 'inc-proto-t46-1', kind: 'noProgress', change: 'resolved', taskCode: 'T46', reason: '任务 T46：已重试并恢复进展' },
    },
    {
      kind: 'system', sessionId: 'pending:he', taskId: 't-46', createdAt: nowMs - 170 * min,
      payload: { taskAction: 'retry', taskCode: 'T46', text: '已重试派发任务 T46' },
    },
    {
      kind: 'task_done', sessionId: 'pending:lead', taskId: 't-46', createdAt: nowMs - 50 * min,
      payload: { taskCode: 'T46', taskTitle: '首轮开发：重连状态同步', status: 'done', summary: '首轮开发完成，等待初审。', text: '任务 T46 已完成' },
    },
    {
      kind: 'dispatch', sessionId: 'pending:lead', taskId: 't-47', createdAt: nowMs - 40 * min,
      payload: { text: '派发返工任务 T47（基于 T46）', assignments: [{ code: 'T47', memberName: '小禾', sessionId: 'pending:he', title: '第 2 轮修复：乱序事件丢弃' }] },
    },
    {
      kind: 'dispatch', sessionId: 'pending:lead', taskId: 't-48', createdAt: nowMs - 20 * min,
      payload: { text: '派发复审任务 T48（排队中）', assignments: [{ code: 'T48', memberName: '阿宁', sessionId: 'pending:ning', title: '复审：断线恢复与乱序回归' }] },
    },
    {
      kind: 'task_done', sessionId: 'pending:lead', taskId: 't-49', createdAt: nowMs - 30 * min,
      payload: { taskCode: 'T49', taskTitle: '面板布局与窄屏适配', status: 'done', summary: '面板布局修改完成，进入整合验证。', text: '任务 T49 已完成' },
    },
    {
      kind: 'verify', sessionId: 'pending:lead', taskId: null, createdAt: nowMs - 4 * min,
      payload: { jobId: 'vj-42', name: 'Flutter 相关测试', status: 'failed', failedTests: ['窄屏标题溢出', '列表滚动定位'], text: '整合验证 Flutter 相关测试失败（2 项）' },
    },
    {
      kind: 'task_cancelled', sessionId: 'pending:lead', taskId: 't-51', createdAt: nowMs - day,
      payload: { taskCode: 'T51', taskTitle: '静态主题开关实现', text: '需求 R5 已取消' },
    },
  ];

  return {
    scenario: 'prototype',
    project: { id: projectId, name: 'flow-preview', path: projectDir },
    team: {
      id: teamId,
      name: teamName,
      projectId,
      autoWorktree: 0,
      status: 'active',
      createdAt,
      updatedAt: nowMs - 3 * min,
      idleSleepMinutes: 0,
      notifyLeader: 0,
      watchdogProfile: 'standard',
    },
    members,
    requirements,
    batches,
    tasks,
    reviews,
    attempts,
    watchdogWork,
    watchdogIncidents,
    verifies,
    events,
    livePlan: {
      leaderSessionId: 'pending:lead',
      executingMembers: ['pending:lin', 'pending:ze', 'pending:he'],
      questionCard: {
        header: '支持范围',
        question: '需要支持 Windows 10 吗？',
        multiSelect: false,
        options: [
          { label: 'Windows 10 和 11', description: '同时支持两个系统版本，安装测试覆盖两者' },
          { label: '仅 Windows 11', description: '仅支持 Windows 11，减少兼容测试范围' },
        ],
      },
    },
  };
}

/// 情境 2：壓力測試樣本（20 個開放需求、200 個任務、混合所有狀態、成員跨需求負責）。
export function buildStressScenario({ projectDir = '/var/tmp/flow-seed-project', nowMs = Date.now() } = {}) {
  const min = 60_000;
  const hr = 60 * min;
  const day = 24 * hr;

  const projectId = 'proj-flow-stress';
  const teamId = 'team-flow-stress';
  const teamName = '流程压力测试团队';
  const createdAt = nowMs - 10 * day;

  const memberSpecs = [
    { sessionId: 'pending:s-lead', displayName: '统筹', role: 'leader', agent: 'claude' },
    { sessionId: 'pending:s-lin', displayName: '小林', role: 'member', agent: 'codex' },
    { sessionId: 'pending:s-ze', displayName: '阿泽', role: 'member', agent: 'claude' },
    { sessionId: 'pending:s-he', displayName: '小禾', role: 'member', agent: 'agy' },
    { sessionId: 'pending:s-zhou', displayName: '老周', role: 'member', agent: 'codex' },
    { sessionId: 'pending:s-yuan', displayName: '阿远', role: 'member', agent: 'claude' },
    { sessionId: 'pending:s-ning', displayName: '阿宁', role: 'member', agent: 'claude' },
    { sessionId: 'pending:s-qiao', displayName: '小乔', role: 'member', agent: 'codex' },
    { sessionId: 'pending:s-man', displayName: '小满', role: 'member', agent: 'agy' },
    { sessionId: 'pending:s-chuan', displayName: '阿川', role: 'member', agent: 'claude' },
    { sessionId: 'pending:s-bei', displayName: '小北', role: 'member', agent: 'codex' },
  ];
  const members = memberSpecs.map((spec, idx) => ({ ...spec, sortOrder: idx }));
  const workers = members.slice(1); // 10 位成員
  // 前 5 位成員在 live 模式會喚醒並停在忙碌，各負責 1 個不同需求的核心執行任務（同時在其他需求也持有已完成或排隊任務）
  const liveWorkers = workers.slice(0, 5);
  // 後 3 位成員承接開放看守事故（不喚醒，保持 sessionId 一致以供 watchdog::active 命中）
  const incidentWorkers = workers.slice(7);

  const reqTitles = [
    'Windows 端支持',
    '私有版发布管线',
    '会话断线恢复',
    '团队面板优化',
    '流程视图只读投影',
    '多账号额度切换',
    '移动端手势与返回键',
    '消息来源标记',
    '通知去重与合并',
    '终端审批防伪加固',
    '长命令折叠与展开',
    '预览工具热重载',
    '工作树内存上限保护',
    '日志检索与导出',
    '跨服务器中转输入权',
    '自动化定时任务收件匣',
    '附件上传与断点续传',
    '快捷指令与草稿恢复',
    '插件沙箱与权限校验',
    '离线重连状态同步',
  ];

  const requirements = [];
  const batches = [];
  const tasks = [];
  const reviews = [];
  const attempts = [];
  const watchdogWork = [];
  const watchdogIncidents = [];
  const verifies = [];
  const events = [];

  let taskSeq = 1;
  let reviewSeq = 1;
  let verifySeq = 1;

  const pushTask = (spec) => {
    const num = taskSeq++;
    const code = `T${String(num).padStart(2, '0')}`;
    const id = `ts-${num}`;
    tasks.push({ id, code, ...spec });
    return { id, code };
  };

  // 20 個開放需求，總共分配 196 個任務（前 16 個需求各 10 項 = 160，後 4 個需求各 9 項 = 36）
  // 加上 2 項已取消需求任務（R22）與 2 項未歸屬任務，全團隊共計精確 200 個任務。
  for (let i = 0; i < 20; i++) {
    const reqNum = i + 1;
    const reqId = `R${reqNum}`;
    const batchId = `B${reqNum}`;
    const reqCreated = nowMs - (25 - i) * hr;
    const isIntegrating = i % 4 === 3; // R4, R8, R12, R16, R20 處於整合驗證
    const integratingAt = isIntegrating ? nowMs - (30 + i * 2) * min : null;

    requirements.push({
      id: reqId,
      title: reqTitles[i],
      quote: `需求 ${reqId}：${reqTitles[i]}`,
      status: 'open',
      createdAt: reqCreated,
      updatedAt: nowMs - (i + 1) * min,
      finishedAt: null,
    });
    batches.push({
      id: batchId,
      requirementId: reqId,
      title: `${reqTitles[i]}批次`,
      status: isIntegrating ? 'integrating' : 'running',
      mergedCommit: null,
      startedAt: reqCreated + 5 * min,
      updatedAt: nowMs - (i + 1) * min,
      endedAt: null,
      integratingAt,
    });

    const targetCount = i < 16 ? 10 : 9;
    let prevReworkCode = null;
    for (let j = 0; j < targetCount; j++) {
      const worker = workers[(i * 3 + j) % workers.length];
      const tCreated = reqCreated + (j + 1) * 8 * min;

      // 任務 0..3：已完成（部分通過審查、部分要求修改、部分未審）
      if (j <= 3) {
        const isReworkBase = j === 2;
        const doneAt = tCreated + 25 * min;
        const t = pushTask({
          assigneeSessionId: worker.sessionId,
          title: `${reqTitles[i]}：子项 ${j + 1}`,
          status: 'done',
          worktreeBranch: `team/r${reqNum}-p${j + 1}`,
          requirementId: reqId,
          batchId,
          reworkOf: null,
          queueId: `q-s-${taskSeq}`,
          waitReason: null,
          prompt: `完成 ${reqId} 子项 ${j + 1}。`,
          createdAt: tCreated,
          updatedAt: doneAt,
          deliveredAt: tCreated + 1000,
          finishedAt: doneAt,
        });
        const attId = `att-${t.id}-1`;
        attempts.push({
          id: attId, taskId: t.id, sessionId: worker.sessionId, queueId: `q-s-${taskSeq - 1}`,
          parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}-1`,
          queuedAt: tCreated, writeStartedAt: tCreated + 500, writeFinishedAt: tCreated + 800, writtenAt: tCreated + 800,
          writeState: 'written', confirmedAt: tCreated + 1500, eventAt: tCreated + 1500, eventKey: `ev-${t.id}-1`,
          corroborated: 1, body: `派发 ${t.code}`,
        });
        // 每 3 個需求在 j=1 補一次 retry 嘗試（不增加返工輪次）
        if (j === 1 && i % 3 === 0) {
          attempts.push({
            id: `att-${t.id}-2`, taskId: t.id, sessionId: worker.sessionId, queueId: `q-s-${taskSeq - 1}-r`,
            parentAttemptId: attId, kind: 'retry', digest: `sha256:${t.id}-2`,
            queuedAt: tCreated + 5 * min, writeStartedAt: tCreated + 5 * min + 300, writeFinishedAt: tCreated + 5 * min + 600,
            writtenAt: tCreated + 5 * min + 600, writeState: 'written', confirmedAt: tCreated + 5 * min + 1200,
            eventAt: tCreated + 5 * min + 1200, eventKey: `ev-${t.id}-2`, corroborated: 1, body: `重试 ${t.code}`,
          });
        }
        watchdogWork.push({
          attemptId: attId, progressAt: doneAt, turnOpen: 0, replyKey: `rep-${t.id}`,
          reportKind: 'conclusion', conclusionKey: `conc-${t.id}`, inheritsInput: 1, concludedAt: doneAt,
        });
        if (j === 0 || j === 1) {
          reviews.push({
            id: `rv-s-${reviewSeq++}`, taskId: t.id, reviewerSessionId: 'pending:s-lead',
            must: 0, should: 0, optional: j, verdict: 'pass', reportPath: `.tap-code/reviews/${t.code}.md`,
            createdAt: doneAt + 3 * min,
          });
        } else if (isReworkBase) {
          reviews.push({
            id: `rv-s-${reviewSeq++}`, taskId: t.id, reviewerSessionId: 'pending:s-lead',
            must: 1, should: 1, optional: 0, verdict: 'rework', reportPath: `.tap-code/reviews/${t.code}.md`,
            createdAt: doneAt + 3 * min,
          });
          prevReworkCode = t.code;
        }
        if (j === 0) {
          events.push({
            kind: 'task_done', sessionId: 'pending:s-lead', taskId: t.id, createdAt: doneAt,
            payload: { taskCode: t.code, taskTitle: `${reqTitles[i]}：子项 1`, status: 'done', summary: `${t.code} 已完成并验收。`, text: `任务 ${t.code} 已完成` },
          });
        }
        continue;
      }

      // 任務 4：返工第 2 輪（j===4）；若為偶數需求已完成並再被要求修改供 j===5 組成 3 輪返工鏈
      if (j === 4) {
        const makeRound3 = i % 2 === 0;
        const doneAt = makeRound3 ? tCreated + 20 * min : null;
        const t = pushTask({
          assigneeSessionId: worker.sessionId,
          title: `${reqTitles[i]}：第 2 轮返工`,
          status: makeRound3 ? 'done' : 'running',
          worktreeBranch: `team/r${reqNum}-rework2`,
          requirementId: reqId,
          batchId,
          reworkOf: prevReworkCode,
          queueId: `q-s-rw2-${reqNum}`,
          waitReason: null,
          prompt: `根据 ${prevReworkCode} 初审意见进行第 2 轮修复。`,
          createdAt: tCreated,
          updatedAt: doneAt ?? nowMs - 12 * min,
          deliveredAt: tCreated + 1000,
          finishedAt: doneAt,
        });
        const attId = `att-${t.id}-1`;
        attempts.push({
          id: attId, taskId: t.id, sessionId: worker.sessionId, queueId: `q-s-rw2-${reqNum}`,
          parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}`,
          queuedAt: tCreated, writeStartedAt: tCreated + 500, writeFinishedAt: tCreated + 800, writtenAt: tCreated + 800,
          writeState: 'written', confirmedAt: makeRound3 ? tCreated + 1500 : null, eventAt: null, eventKey: null,
          corroborated: makeRound3 ? 1 : 0, body: `返工派发 ${t.code}`,
        });
        if (makeRound3) {
          reviews.push({
            id: `rv-s-${reviewSeq++}`, taskId: t.id, reviewerSessionId: 'pending:s-lead',
            must: 1, should: 0, optional: 0, verdict: 'rework', reportPath: `.tap-code/reviews/${t.code}.md`,
            createdAt: doneAt + 2 * min,
          });
          prevReworkCode = t.code;
        }
        continue;
      }

      // 任務 5：前 5 個需求（R1..R5）為真實執行中（交給 5 位會喚醒的成員，完整執行證據）；其餘需求為第 3 輪返工或一般已送達
      if (j === 5) {
        if (i < liveWorkers.length) {
          const execWorker = liveWorkers[i];
          const qid = `q-s-exec-${reqNum}`;
          const t = pushTask({
            assigneeSessionId: execWorker.sessionId,
            title: `${reqTitles[i]}：核心实现（执行中）`,
            status: 'running',
            worktreeBranch: `team/r${reqNum}-exec`,
            requirementId: reqId,
            batchId,
            reworkOf: i % 2 === 0 ? prevReworkCode : null,
            queueId: qid,
            waitReason: null,
            prompt: `持续推进 ${reqId} 核心实现。`,
            createdAt: nowMs - (40 - i * 3) * min,
            updatedAt: nowMs - (2 + i) * min,
            deliveredAt: nowMs - (39 - i * 3) * min,
            finishedAt: null,
          });
          const attId = `att-${t.id}-1`;
          attempts.push({
            id: attId, taskId: t.id, sessionId: execWorker.sessionId, queueId: qid,
            parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}`,
            queuedAt: nowMs - (40 - i * 3) * min, writeStartedAt: nowMs - (39 - i * 3) * min,
            writeFinishedAt: nowMs - (39 - i * 3) * min + 200, writtenAt: nowMs - (39 - i * 3) * min + 200,
            writeState: 'written', confirmedAt: nowMs - (39 - i * 3) * min + 1200,
            eventAt: nowMs - (39 - i * 3) * min + 1200, eventKey: `ev-${t.id}-1`, corroborated: 1,
            body: `派发核心任务 ${t.code}`,
          });
          watchdogWork.push({
            attemptId: attId, progressAt: nowMs - (2 + i) * min, turnOpen: 1,
            replyKey: null, reportKind: null, conclusionKey: null, inheritsInput: 1, concludedAt: null,
          });
          events.push({
            kind: 'dispatch', sessionId: 'pending:s-lead', taskId: t.id, createdAt: nowMs - (40 - i * 3) * min,
            payload: { text: `派发任务 ${t.code}`, assignments: [{ code: t.code, memberName: execWorker.displayName, sessionId: execWorker.sessionId, title: `${reqTitles[i]}：核心实现（执行中）` }] },
          });
        } else {
          // 非喚醒成員承接「已送達但未見執行」或「第 3 輪返工已送達」
          const qid = `q-s-assigned-${reqNum}`;
          const t = pushTask({
            assigneeSessionId: worker.sessionId,
            title: i % 2 === 0 ? `${reqTitles[i]}：第 3 轮返工修复` : `${reqTitles[i]}：核心实现（已送达）`,
            status: 'running',
            worktreeBranch: `team/r${reqNum}-main`,
            requirementId: reqId,
            batchId,
            reworkOf: i % 2 === 0 ? prevReworkCode : null,
            queueId: qid,
            waitReason: null,
            prompt: `推进 ${reqId} 核心任务。`,
            createdAt: tCreated,
            updatedAt: nowMs - 15 * min,
            deliveredAt: tCreated + 1000,
            finishedAt: null,
          });
          attempts.push({
            id: `att-${t.id}-1`, taskId: t.id, sessionId: worker.sessionId, queueId: qid,
            parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}`,
            queuedAt: tCreated, writeStartedAt: tCreated + 500, writeFinishedAt: tCreated + 900, writtenAt: tCreated + 900,
            writeState: 'written', confirmedAt: null, eventAt: null, eventKey: null, corroborated: 0,
            body: `派发 ${t.code}`,
          });
        }
        continue;
      }

      // 任務 6：排隊中（偶數正常 queue_id 排隊，奇數帶 wait_reason 等待資源；分派給非喚醒成員）
      if (j === 6) {
        const waitingRes = i % 2 === 1;
        const queueWorker = workers[5 + (i % 2)]; // 阿宁 / 小乔
        const qid = waitingRes ? null : `q-s-queue-${reqNum}`;
        const t = pushTask({
          assigneeSessionId: queueWorker.sessionId,
          title: waitingRes ? `${reqTitles[i]}：等待资源唤醒` : `${reqTitles[i]}：复审排队`,
          status: 'pending',
          worktreeBranch: null,
          requirementId: reqId,
          batchId,
          reworkOf: null,
          queueId: qid,
          waitReason: waitingRes ? '等待资源：可用内存低于唤醒阈值' : null,
          prompt: `排队等待执行 ${reqId} 复审与检查。`,
          createdAt: nowMs - (25 + i) * min,
          updatedAt: nowMs - (25 + i) * min,
          deliveredAt: null,
          finishedAt: null,
        });
        if (qid) {
          attempts.push({
            id: `att-${t.id}-1`, taskId: t.id, sessionId: queueWorker.sessionId, queueId: qid,
            parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}`,
            queuedAt: nowMs - (25 + i) * min, writeStartedAt: null, writeFinishedAt: null, writtenAt: null,
            writeState: 'queued', confirmedAt: null, eventAt: null, eventKey: null, corroborated: 0,
            body: `排队 ${t.code}`,
          });
        }
        continue;
      }

      // 任務 7：受阻（i % 5 === 0）或看守開放事故（i = 1, 6, 11，分派給不喚醒的 incidentWorkers）或一般排隊
      if (j === 7) {
        if (i % 5 === 0) {
          const t = pushTask({
            assigneeSessionId: worker.sessionId,
            title: `${reqTitles[i]}：外部接口受阻`,
            status: 'blocked',
            worktreeBranch: `team/r${reqNum}-blocked`,
            requirementId: reqId,
            batchId,
            reworkOf: null,
            queueId: `q-s-blk-${reqNum}`,
            waitReason: null,
            prompt: `核对 ${reqId} 外部兼容条件。`,
            createdAt: tCreated,
            updatedAt: nowMs - 18 * min,
            deliveredAt: tCreated + 1000,
            finishedAt: null,
          });
          events.push({
            kind: 'task_blocked', sessionId: worker.sessionId, taskId: t.id, createdAt: nowMs - 18 * min,
            payload: { taskCode: t.code, taskTitle: `${reqTitles[i]}：外部接口受阻`, status: 'blocked', summary: '缺少目标平台测试环境凭据，等待确认。', text: `任务 ${t.code} 受阻` },
          });
        } else if (i === 1 || i === 6 || i === 11) {
          const idx = i === 1 ? 0 : i === 6 ? 1 : 2;
          const incWorker = incidentWorkers[idx];
          const incKind = idx === 0 ? 'noProgress' : idx === 1 ? 'noConclusion' : 'exited';
          const qid = `q-s-inc-${reqNum}`;
          const t = pushTask({
            assigneeSessionId: incWorker.sessionId,
            title: `${reqTitles[i]}：看守异常（${incKind}）`,
            status: 'running',
            worktreeBranch: `team/r${reqNum}-inc`,
            requirementId: reqId,
            batchId,
            reworkOf: null,
            queueId: qid,
            waitReason: null,
            prompt: `执行 ${reqId} 后台检查任务。`,
            createdAt: nowMs - 55 * min,
            updatedAt: nowMs - 30 * min,
            deliveredAt: nowMs - 54 * min,
            finishedAt: null,
          });
          const attId = `att-${t.id}-1`;
          attempts.push({
            id: attId, taskId: t.id, sessionId: incWorker.sessionId, queueId: qid,
            parentAttemptId: null, kind: 'assign', digest: `sha256:${t.id}`,
            queuedAt: nowMs - 55 * min, writeStartedAt: nowMs - 54 * min, writeFinishedAt: nowMs - 54 * min + 200,
            writtenAt: nowMs - 54 * min + 200, writeState: 'written', confirmedAt: nowMs - 54 * min + 1000,
            eventAt: nowMs - 54 * min + 1000, eventKey: `ev-${t.id}`, corroborated: 1, body: `派发 ${t.code}`,
          });
          const incId = `inc-s-${t.id}`;
          const since = nowMs - (30 - idx * 5) * min;
          watchdogIncidents.push({
            id: incId,
            taskId: t.id,
            attemptId: attId,
            kind: incKind,
            since,
            resolvedAt: null,
            episode: 1,
            data: makeAttention({
              id: incId,
              taskId: t.id,
              attemptId: attId,
              sessionId: incWorker.sessionId,
              kind: incKind,
              since,
              lastProgressAt: nowMs - 50 * min,
              reason: `任务 ${t.code}：看守检测到 ${incKind}`,
            }),
          });
          events.push({
            kind: 'team_watchdog', sessionId: incWorker.sessionId, taskId: t.id, createdAt: since,
            payload: { id: incId, kind: incKind, change: 'opened', taskCode: t.code, reason: `任务 ${t.code}：看守检测到 ${incKind}` },
          });
        } else {
          pushTask({
            assigneeSessionId: worker.sessionId,
            title: `${reqTitles[i]}：补充单测`,
            status: 'done',
            worktreeBranch: `team/r${reqNum}-test`,
            requirementId: reqId,
            batchId,
            reworkOf: null,
            queueId: `q-s-ut-${reqNum}`,
            waitReason: null,
            prompt: `补充 ${reqId} 回归测试。`,
            createdAt: tCreated,
            updatedAt: tCreated + 15 * min,
            deliveredAt: tCreated + 1000,
            finishedAt: tCreated + 15 * min,
          });
        }
        continue;
      }

      // 任務 8..9：混合已取消與待派發／已完成
      if (j === 8) {
        pushTask({
          assigneeSessionId: worker.sessionId,
          title: `${reqTitles[i]}：已取消方案备选`,
          status: 'cancelled',
          worktreeBranch: null,
          requirementId: reqId,
          batchId,
          reworkOf: null,
          queueId: null,
          waitReason: null,
          prompt: `已放弃的备选方案。`,
          createdAt: tCreated,
          updatedAt: tCreated + 10 * min,
          deliveredAt: null,
          finishedAt: tCreated + 10 * min,
        });
      } else {
        pushTask({
          assigneeSessionId: worker.sessionId,
          title: `${reqTitles[i]}：收尾与文档同步`,
          status: 'pending',
          worktreeBranch: null,
          requirementId: reqId,
          batchId,
          reworkOf: null,
          queueId: `q-s-tail-${reqNum}`,
          waitReason: null,
          prompt: `整理 ${reqId} 使用说明。`,
          createdAt: nowMs - (15 + i) * min,
          updatedAt: nowMs - (15 + i) * min,
          deliveredAt: null,
          finishedAt: null,
        });
      }
    }

    // 處於整合中的批次建立對應驗證記錄（交替失敗、通過，並附 1 筆早於 integratingAt 的歷史驗證）
    if (isIntegrating) {
      const failed = i === 3 || i === 11;
      const vid = `vj-s-${verifySeq++}`;
      const vReqAt = integratingAt + 5 * min;
      verifies.push({
        id: vid,
        name: failed ? 'Flutter 相关测试' : '后端测试',
        tree: `tree-s-${batchId}`,
        resource: 'test-runner',
        status: failed ? 'failed' : 'passed',
        finished: vReqAt + 3 * min,
        data: makeVerifyJob({
          id: vid,
          teamId,
          name: failed ? 'Flutter 相关测试' : '后端测试',
          branch: `team/r${reqNum}-integrate`,
          commit: `deadbeef${String(reqNum).padStart(4, '0')}`,
          tree: `tree-s-${batchId}`,
          projectDir,
          logPath: path.join(projectDir, `.verify-logs/${vid}.log`),
          requesters: ['pending:s-lead', 'page'],
          requests: { 'pending:s-lead': vReqAt, page: vReqAt },
          status: failed ? 'failed' : 'passed',
          queuedAt: vReqAt,
          startedAt: vReqAt + 2000,
          finishedAt: vReqAt + 3 * min,
          exitCode: failed ? 1 : 0,
          failedTests: failed ? [`${reqId}_layout_overflow`, `${reqId}_scroll_anchor`] : [],
          tail: failed ? `FAILED ${reqId}_layout_overflow\n` : 'ok\n',
        }),
      });
      if (i === 3) {
        // 早於 integratingAt 的歷史驗證（不應算作本輪）
        const histId = `vj-s-${verifySeq++}`;
        const histAt = integratingAt - 45 * min;
        verifies.push({
          id: histId,
          name: 'Flutter 相关测试',
          tree: `tree-s-${batchId}-old`,
          resource: 'test-runner',
          status: 'passed',
          finished: histAt + 2 * min,
          data: makeVerifyJob({
            id: histId,
            teamId,
            name: 'Flutter 相关测试',
            branch: `team/r${reqNum}-old`,
            commit: '000011112222',
            tree: `tree-s-${batchId}-old`,
            projectDir,
            logPath: path.join(projectDir, `.verify-logs/${histId}.log`),
            requesters: ['pending:s-lead'],
            requests: { 'pending:s-lead': histAt },
            status: 'passed',
            queuedAt: histAt,
            startedAt: histAt + 1000,
            finishedAt: histAt + 2 * min,
            exitCode: 0,
            failedTests: [],
            tail: 'ok (previous round)\n',
          }),
        });
      }
    }
  }

  // 已結束需求（1 done + 1 cancelled，其中 R22 含 2 項任務）
  requirements.push(
    { id: 'R21', title: '基础配置迁移', quote: '历史已完成需求', status: 'done', createdAt: nowMs - 8 * day, updatedAt: nowMs - 5 * day, finishedAt: nowMs - 5 * day },
    { id: 'R22', title: '旧版静态主题切换', quote: '已取消需求', status: 'cancelled', createdAt: nowMs - 6 * day, updatedAt: nowMs - 3 * day, finishedAt: nowMs - 3 * day },
  );
  batches.push(
    { id: 'B21', requirementId: 'R21', title: '配置迁移批次', status: 'merged', mergedCommit: 'abc12345', startedAt: nowMs - 7 * day, updatedAt: nowMs - 5 * day, endedAt: nowMs - 5 * day, integratingAt: nowMs - 5 * day - hr },
    { id: 'B22', requirementId: 'R22', title: '旧主题草案', status: 'cancelled', mergedCommit: null, startedAt: nowMs - 6 * day, updatedAt: nowMs - 3 * day, endedAt: nowMs - 3 * day, integratingAt: null },
  );
  pushTask({
    assigneeSessionId: 'pending:s-qiao', title: '旧版主题调研', status: 'done', worktreeBranch: null,
    requirementId: 'R22', batchId: 'B22', reworkOf: null, queueId: null, waitReason: null, prompt: '旧主题调研。',
    createdAt: nowMs - 6 * day, updatedAt: nowMs - 4 * day, deliveredAt: nowMs - 6 * day + 1000, finishedAt: nowMs - 4 * day,
  });
  pushTask({
    assigneeSessionId: 'pending:s-ning', title: '旧版主题落地（取消）', status: 'cancelled', worktreeBranch: null,
    requirementId: 'R22', batchId: 'B22', reworkOf: null, queueId: null, waitReason: null, prompt: '已取消。',
    createdAt: nowMs - 5 * day, updatedAt: nowMs - 3 * day, deliveredAt: null, finishedAt: nowMs - 3 * day,
  });

  // 2 項未歸屬任務（湊滿全團隊精確 200 個任務）
  pushTask({
    assigneeSessionId: 'pending:s-qiao', title: '历史遗留：未归属清理任务 1', status: 'running', worktreeBranch: null,
    requirementId: null, batchId: null, reworkOf: null, queueId: 'q-s-unowned-1', waitReason: null, prompt: '未归属任务 1。',
    createdAt: nowMs - 9 * day, updatedAt: nowMs - 2 * day, deliveredAt: nowMs - 9 * day + 1000, finishedAt: null,
  });
  pushTask({
    assigneeSessionId: 'pending:s-ning', title: '历史遗留：未归属排队任务 2', status: 'pending', worktreeBranch: null,
    requirementId: null, batchId: null, reworkOf: null, queueId: 'q-s-unowned-2', waitReason: null, prompt: '未归属任务 2。',
    createdAt: nowMs - 9 * day + hr, updatedAt: nowMs - 9 * day + hr, deliveredAt: null, finishedAt: null,
  });

  return {
    scenario: 'stress',
    project: { id: projectId, name: 'flow-stress', path: projectDir },
    // 小乔那幾項「等待资源」要一直等：喚醒門檻定在最大值（1024 GB），後端的資源檢查不會在驗證途中放行、喚醒小乔
    // （不然驗證讀到它忙著的那一兩秒，執行中的成員就多一位）。腳本用 force 喚醒的成員與統筹不受門檻限制。
    settings: [{ key: 'member_limits.v1', value: JSON.stringify({ wakeMinAvailable: 1024 * 1024 ** 3 }) }],
    team: {
      id: teamId,
      name: teamName,
      projectId,
      autoWorktree: 0,
      status: 'active',
      createdAt,
      updatedAt: nowMs - min,
      idleSleepMinutes: 0,
      notifyLeader: 0,
      watchdogProfile: 'standard',
    },
    members,
    requirements,
    batches,
    tasks,
    reviews,
    attempts,
    watchdogWork,
    watchdogIncidents,
    verifies,
    events,
    livePlan: {
      leaderSessionId: 'pending:s-lead',
      executingMembers: liveWorkers.map((member) => member.sessionId),
      questionCard: {
        header: '发布策略',
        question: '压力测试中是否先冻结非关键批次合并？',
        multiSelect: false,
        options: [
          { label: '先冻结，优先清零验证失败', description: '集中处理 2 个验证失败与 4 个受阻任务' },
          { label: '继续并行推进', description: '保持 20 个需求同时推进' },
        ],
      },
    },
  };
}

// ---- 情境 3：階段、計畫步驟與依賴（照原型的需求與成員） ----

/// 六個階段，照 server/src/teams/flow_records.rs 的 `STAGE_ORDER`。
export const STAGE_ORDER = ['plan', 'develop', 'review', 'verify', 'deliver', 'other'];
const STEP_STATES = new Set(['planned', 'done', 'skipped', 'cancelled']);
const DEPENDENCY_WHENS = new Set(['done', 'passed', 'merged']);
const STAGE_NAME_MAX_CHARS = 40;
const STEP_NAME_MAX_CHARS = 80;

/// 編號裡的數字（`S12` → 12）；格式不對時是 null（照 `parse_prefixed_number`）。
function prefixedNumber(id, prefix) {
  const text = String(id ?? '').trim();
  if (!text || text[0].toUpperCase() !== prefix) return null;
  const rest = text.slice(1);
  if (!/^\d+$/.test(rest)) return null;
  const num = Number(rest);
  return num > 0 ? num : null;
}

/// 下一個編號：現有的最大數字加一（照 `next_prefixed_id`，已移除的依賴也佔號）。
function nextPrefixedId(ids, prefix) {
  return `${prefix}${Math.max(0, ...ids.map((id) => prefixedNumber(id, prefix) ?? 0)) + 1}`;
}

const sameId = (a, b) => String(a ?? '').trim().toUpperCase() === String(b ?? '').trim().toUpperCase();

/// 照統筹的命令順序重播，得到核心會寫進資料表的列：任務的階段（`team assign --stage/--stage-name/--step`）、
/// 計畫步驟（`team step add|skip|set`）與依賴（`team depend add|remove`）。每一條都照 server/src/teams/flow_records.rs
/// 的寫入檢查把關（引用只認這個團隊的、已結束的需求不能記步驟、不等自己的工作、不成環（含返工與所屬需求兩種隱含的等待，
/// 接上步驟時也查）、同一對不重複、`decided` 與 `wait:` 拒絕……），
/// 不符合時拋錯，所以不會寫出核心不會產生的資料。唯一的例外是 `futureDependency`：之後的核心（共同等待）才會寫的
/// `wait:` 引用與 `decided` 條件，這一版讀到時列為「关联未知」，只有這一種可以繞過檢查。
export function replayPlanCommands({ leaderSessionId, requirements, tasks, batches = [], ops }) {
  const taskStages = new Map();
  const steps = [];
  const dependencies = [];
  const findTask = (hint) => tasks.find((t) => sameId(t.code, hint));
  const findStep = (hint) => steps.find((s) => sameId(s.id, hint));
  const findRequirement = (hint) => requirements.find((r) => sameId(r.id, hint));
  const stageOfTask = (task) => taskStages.get(task.code) ?? { stage: null, stageName: null };
  let lastAt = -Infinity;

  ops.forEach((op, index) => {
    const fail = (msg) => {
      throw new Error(`steps 情境第 ${index + 1} 条记录（${op.op}）不符合内核的写入检查：${msg}`);
    };
    if (!Number.isFinite(op.at) || op.at < lastAt) fail('记录时刻必须按顺序递增');
    lastAt = op.at;
    const stageArg = (raw) => {
      if (raw === undefined || raw === null) return undefined;
      const stage = String(raw).trim();
      if (!STAGE_ORDER.includes(stage)) fail(`未知的阶段「${stage}」`);
      return stage;
    };
    const nameArg = (raw, label, max) => {
      if (raw === undefined || raw === null) return undefined;
      const text = String(raw).trim();
      if (!text) return null;
      if ([...text].length > max) fail(`${label}最多 ${max} 字`);
      return text;
    };
    const resolveRef = (raw) => {
      const text = String(raw ?? '').trim();
      let kind;
      let id;
      if (text.includes(':')) {
        const at = text.indexOf(':');
        kind = text.slice(0, at).trim().toLowerCase();
        id = text.slice(at + 1).trim();
      } else {
        kind = { T: 'task', S: 'step', R: 'requirement', D: 'wait' }[text[0]?.toUpperCase()];
        id = text;
      }
      if (!id || !['task', 'step', 'requirement', 'wait'].includes(kind)) fail(`无法识别的引用「${text}」`);
      if (kind === 'task') return `task:${(findTask(id) ?? fail(`找不到任务 ${id}`)).code}`;
      if (kind === 'step') return `step:${(findStep(id) ?? fail(`找不到步骤 ${id}`)).id}`;
      if (kind === 'requirement') return `requirement:${(findRequirement(id) ?? fail(`找不到需求 ${id}`)).id}`;
      return fail(`这一版还没有共同等待记录，不能引用 ${text}`);
    };
    const liveDeps = () => dependencies.filter((d) => d.removedAt === null);
    // 依賴圖（照 server/src/teams/flow_records/graph.rs）：邊是 before → after。除了記下的依賴，另有返工任務 → 原任務、
    // 任務與步驟 → 所屬需求兩種隱含的等待；接到任務的步驟與那個任務合成一個節點。
    // `unlink` 是要當成還沒接任務的步驟（檢查接上時用）。
    const planGraph = (unlink = null) => {
      const edges = new Map();
      const edge = (from, to) => edges.set(from, [...(edges.get(from) ?? []), to]);
      const taskKey = (code) => `TASK:${String(code).trim().toUpperCase()}`;
      const requirementKey = (id) => `REQUIREMENT:${String(id).trim().toUpperCase()}`;
      const ownRequirement = (task) =>
        task.requirementId || batches.find((b) => sameId(b.id, task.batchId))?.requirementId || null;
      for (const task of tasks) {
        const parent = task.reworkOf ? findTask(task.reworkOf) : null;
        if (parent && parent !== task) edge(taskKey(task.code), taskKey(parent.code));
        let requirement = ownRequirement(task);
        if (!requirement && parent) {
          // 返工任務自己與批次都沒有需求時，用返工鏈最前面那個任務的。
          let root = parent;
          const seen = new Set([task, parent]);
          for (let up = root.reworkOf ? findTask(root.reworkOf) : null; up && !seen.has(up); up = root.reworkOf ? findTask(root.reworkOf) : null) {
            seen.add(up);
            root = up;
          }
          requirement = ownRequirement(root);
        }
        if (requirement) edge(taskKey(task.code), requirementKey(requirement));
      }
      const linked = new Map();
      for (const step of steps) {
        const key = `STEP:${step.id.toUpperCase()}`;
        const task = step.taskCode && !sameId(step.id, unlink) ? findTask(step.taskCode) : null;
        if (task) linked.set(key, taskKey(task.code));
        edge(linked.get(key) ?? key, requirementKey(step.requirementId));
      }
      const unit = (ref) => {
        const key = String(ref).trim().toUpperCase();
        return linked.get(key) ?? key;
      };
      for (const dep of liveDeps()) edge(unit(dep.beforeRef), unit(dep.afterRef));
      // 從 from 沿邊走得到 to（至少走一步）。
      const reaches = (from, to) => {
        const seen = new Set([from]);
        const queue = [from];
        while (queue.length) {
          for (const next of edges.get(queue.shift()) ?? []) {
            if (next === to) return true;
            if (!seen.has(next)) {
              seen.add(next);
              queue.push(next);
            }
          }
        }
        return false;
      };
      return { unit, reaches, taskKey };
    };
    // 步驟接到任務前：接上後兩者是同一件工作，之間已有路徑（任一方向）就會成環（照 `check_link`）。
    const checkLink = (step, task) => {
      const graph = planGraph(step.id);
      const [from, to] = [`STEP:${step.id.toUpperCase()}`, graph.taskKey(task.code)];
      if (graph.reaches(from, to) || graph.reaches(to, from)) fail(`步骤 ${step.id} 接到任务 ${task.code} 后会形成依赖环`);
    };

    switch (op.op) {
      case 'stepAdd':
      case 'stepSkip': {
        const skip = op.op === 'stepSkip';
        const requirement = findRequirement(op.requirement) ?? fail(`找不到需求 ${op.requirement}`);
        if (requirement.status !== 'open') fail(`需求 ${requirement.id} 已结束，不能再记录步骤`);
        const stage = stageArg(op.stage) ?? fail('请指定阶段（--stage）');
        const name = nameArg(op.name, '步骤名称', STEP_NAME_MAX_CHARS) ?? null;
        if (!skip && !name) fail('请指定步骤名称（--name）');
        const dup = steps.find(
          (s) =>
            s.requirementId === requirement.id &&
            s.stage === stage &&
            (skip ? s.state === 'skipped' : !['skipped', 'cancelled'].includes(s.state) && s.name === name),
        );
        if (dup) fail(`与 ${dup.id} 重复（内核会回原编号，不新增）`);
        steps.push({
          id: nextPrefixedId(steps.map((s) => s.id), 'S'),
          requirementId: requirement.id,
          stage,
          name,
          state: skip ? 'skipped' : 'planned',
          taskCode: null,
          createdBy: leaderSessionId,
          createdAt: op.at,
          updatedAt: op.at,
        });
        break;
      }
      case 'stepSet': {
        const row = findStep(op.id) ?? fail(`找不到步骤 ${op.id}`);
        const name = nameArg(op.name, '步骤名称', STEP_NAME_MAX_CHARS);
        const stage = stageArg(op.stage);
        if (op.state !== undefined && !STEP_STATES.has(op.state)) fail(`步骤状态只能是 planned、done、skipped 或 cancelled`);
        if (name === undefined && stage === undefined && op.state === undefined && op.task === undefined) {
          fail('请至少指定 --name、--stage、--state 或 --task 中的一项');
        }
        if (name !== undefined) row.name = name;
        if (stage !== undefined) row.stage = stage;
        if (op.state !== undefined) row.state = op.state;
        if (op.task === '') {
          row.taskCode = null;
        } else if (op.task !== undefined) {
          const task = findTask(op.task) ?? fail(`找不到任务 ${op.task}`);
          if (task.requirementId && !sameId(task.requirementId, row.requirementId)) {
            fail(`任务 ${task.code} 属于需求 ${task.requirementId}，与步骤 ${row.id} 的需求 ${row.requirementId} 不同`);
          }
          if (!sameId(row.taskCode, task.code)) checkLink(row, task);
          row.taskCode = task.code;
        }
        row.updatedAt = op.at;
        break;
      }
      case 'assign': {
        // `team assign` 帶的階段、原名與步驟（`resolve_task_plan`）：步驟決定階段，返工沒給階段時沿用上一輪的。
        const task = findTask(op.task) ?? fail(`情境里没有任务 ${op.task}`);
        if ((op.reworkOf ?? null) !== (task.reworkOf ?? null)) fail(`--rework-of 与任务 ${task.code} 的返工来源不符`);
        let stage = stageArg(op.stage);
        let name = nameArg(op.stageName, '阶段原名', STAGE_NAME_MAX_CHARS);
        let step = null;
        if (op.step !== undefined) {
          step = findStep(op.step) ?? fail(`找不到步骤 ${op.step}`);
          if (step.state === 'cancelled') fail(`步骤 ${step.id} 已取消`);
          if (step.state === 'skipped') fail(`步骤 ${step.id} 已标为不适用`);
          const linked = step.taskCode ? findTask(step.taskCode) : null;
          if (linked && linked.code !== task.code && linked.status !== 'cancelled') {
            fail(`步骤 ${step.id} 已接到任务 ${linked.code}`);
          }
          if (task.requirementId && !sameId(task.requirementId, step.requirementId)) {
            fail(`步骤 ${step.id} 属于需求 ${step.requirementId}，与任务的需求 ${task.requirementId} 不同`);
          }
          if (stage !== undefined && stage !== step.stage) fail(`步骤 ${step.id} 的阶段与 --stage 不同`);
          stage = step.stage;
          if (!sameId(step.taskCode, task.code)) checkLink(step, task);
        }
        if (stage === undefined && task.reworkOf) {
          const previous = findTask(task.reworkOf);
          const prev = previous ? stageOfTask(previous) : { stage: null };
          if (prev.stage) {
            stage = prev.stage;
            if (name === undefined) name = prev.stageName;
          }
        }
        if ((stage ?? null) === null && name) fail('任务还没有阶段：--stage-name 需要配合 --stage');
        if (stage !== undefined) taskStages.set(task.code, { stage, stageName: name ?? null });
        if (step) {
          step.taskCode = task.code;
          step.updatedAt = op.at;
        }
        break;
      }
      case 'dependAdd':
      case 'futureDependency': {
        const future = op.op === 'futureDependency';
        const when = String(op.when ?? 'done').trim().toLowerCase();
        let before;
        if (future) {
          // 之後的核心（共同等待）才會寫的記錄：只允許 `wait:<等待 ID>` 加 `decided`。
          if (!/^wait:D\d+$/.test(String(op.before)) || when !== 'decided') {
            fail('只有共同等待（wait: 引用加 decided 条件）可以按之后的内核的写法写入');
          }
          before = op.before;
        } else {
          if (when === 'decided') fail('decided 用于共同等待（wait:），这一版还没有共同等待记录');
          if (!DEPENDENCY_WHENS.has(when)) fail(`未知的依赖条件「${when}」`);
          before = resolveRef(op.before);
        }
        const after = resolveRef(op.after);
        if (before.toUpperCase() === after.toUpperCase()) fail(`依赖的前后两端不能相同（${before}）`);
        const dup = liveDeps().find((d) => sameId(d.beforeRef, before) && sameId(d.afterRef, after));
        if (dup) fail(`已有依赖 ${dup.id}`);
        const graph = planGraph();
        if (graph.unit(before) === graph.unit(after)) fail(`依赖的前后两端是同一件工作（${before}、${after}）`);
        if (graph.reaches(graph.unit(after), graph.unit(before))) fail(`加入后会形成依赖环（${before} → ${after}）`);
        dependencies.push({
          id: nextPrefixedId(dependencies.map((d) => d.id), 'L'),
          beforeRef: before,
          afterRef: after,
          kind: 'requires',
          when,
          createdBy: leaderSessionId,
          createdAt: op.at,
          removedAt: null,
          removedBy: null,
          ...(future ? { future: true } : {}),
        });
        break;
      }
      case 'dependRemove': {
        const row = dependencies.find((d) => sameId(d.id, op.id)) ?? fail(`找不到依赖 ${op.id}`);
        if (row.removedAt !== null) fail(`依赖 ${row.id} 已移除`);
        row.removedAt = op.at;
        row.removedBy = leaderSessionId;
        break;
      }
      default:
        fail('未知的命令');
    }
  });
  return { taskStages, steps, dependencies };
}

/// 原型的主鍵換成 steps 專用的：任務、審查、嘗試、驗證、看守事故的 ID 是全域主鍵，換掉後同一個暫存目錄也能同時灌原型與 steps。
const STEPS_ID_RULES = [
  [/^pending:([a-z]+)$/, 'pending:st-$1'],
  [/^team-flow-proto$/, 'team-flow-steps'],
  [/^proj-flow-proto$/, 'proj-flow-steps'],
  [/^t-(\d+)$/, 't-st-$1'],
  [/^rv-(\d+)$/, 'rv-st-$1'],
  [/^att-(\d+-\d+)$/, 'att-st-$1'],
  [/^vj-(\d+)$/, 'vj-st-$1'],
  [/^inc-proto-/, 'inc-steps-'],
  [/^q-proto-/, 'q-steps-'],
  [/^sha256:proto-/, 'sha256:steps-'],
  [/^tree-proto-/, 'tree-steps-'],
  [/^(ev|rep|conc)-t(\d+)/, '$1-st-t$2'],
];

function remapStepsIds(value) {
  if (typeof value === 'string') {
    const rule = STEPS_ID_RULES.find(([re]) => re.test(value));
    return rule ? value.replace(rule[0], rule[1]) : value;
  }
  if (Array.isArray(value)) return value.map(remapStepsIds);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([key, val]) => [remapStepsIds(key), remapStepsIds(val)]));
  }
  return value;
}

/// steps 情境在 `/flow` 應有的樣子（verify 與單元測試共用）。live 模式下 S7、S8 照接到的任務（T47 執行中、T48 排隊）。
export const STEPS_EXPECTED = {
  next: { R1: ['step:S2', 'step:S3'], R2: ['step:S5'], R3: ['step:S9'], R4: ['step:S11'] },
  steps: {
    S1: { requirementId: 'R1', stage: 'plan', status: 'done', state: 'done', stateReason: null, taskCode: null },
    S2: { requirementId: 'R1', stage: 'verify', status: 'planned', state: 'planned', stateReason: null, taskCode: null },
    S3: { requirementId: 'R1', stage: 'deliver', status: 'planned', state: 'planned', stateReason: null, taskCode: null },
    S4: { requirementId: 'R2', stage: 'review', status: 'skipped', state: 'notApplicable', stateReason: null, taskCode: null },
    S5: { requirementId: 'R2', stage: 'deliver', status: 'planned', state: 'planned', stateReason: null, taskCode: null },
    S6: { requirementId: 'R2', stage: 'verify', status: 'cancelled', state: 'cancelled', stateReason: null, taskCode: null },
    S7: { requirementId: 'R3', stage: 'develop', status: 'planned', state: 'running', stateReason: 'task', taskCode: 'T47', live: true },
    S8: { requirementId: 'R3', stage: 'review', status: 'planned', state: 'queued', stateReason: 'task', taskCode: 'T48', live: true },
    S9: { requirementId: 'R3', stage: 'verify', status: 'planned', state: 'planned', stateReason: null, taskCode: null },
    S10: { requirementId: 'R4', stage: 'verify', status: 'planned', state: 'done', stateReason: 'task', taskCode: 'T53' },
    S11: { requirementId: 'R4', stage: 'deliver', status: 'planned', state: 'planned', stateReason: null, taskCode: null },
  },
  taskStages: {
    T40: { stage: 'develop', stageName: null },
    T41: { stage: 'develop', stageName: '移植' },
    T44: { stage: 'develop', stageName: null },
    T45: { stage: 'plan', stageName: '复现' },
    T46: { stage: 'develop', stageName: null },
    T47: { stage: 'develop', stageName: null },
    T48: { stage: 'review', stageName: null },
    T53: { stage: 'verify', stageName: null },
    T54: { stage: 'deliver', stageName: '上传' },
  },
  stageNotRecorded: ['task:T12', 'task:T49'],
  // 幾個有代表性的欄：接到任務、任務也在同一欄的步驟只列任務；取消的步驟不列；不適用與計畫中的狀態。
  columns: {
    'R1.plan': { state: 'done', nodes: ['step:S1'] },
    'R1.verify': { state: 'notStarted', nodes: ['step:S2'] },
    'R2.review': { state: 'notApplicable', nodes: ['step:S4'] },
    'R2.verify': { state: 'notStarted', nodes: [] },
    'R2.deliver': { state: 'notStarted', nodes: ['task:T54', 'step:S5'] },
    'R3.plan': { state: 'done', nodes: ['task:T45'] },
    'R3.review': { state: 'queued', nodes: ['review:rv-st-46', 'task:T48'], live: true },
    'R4.verify': { state: 'failed', nodes: ['verify:B6:vj-st-42', 'task:T53'] },
    'R4.other': { state: 'done', nodes: ['task:T49'] },
  },
  // L8 已移除，不在快照裡；L9 是之後的核心才會寫的共同等待（`wait:D1`、`decided`）。
  // 畫的節點（`beforeAnchor`、`afterAnchor`）沒寫時與 `before`、`after` 相同；L10 的前置 S8 沒列在任何一欄，畫在 T48 上。
  dependencies: {
    L1: { before: 'task:T45', after: 'task:T46', when: 'done', satisfied: true, beforeRequirementId: 'R3', afterRequirementId: 'R3' },
    L2: { before: 'step:S4', after: 'step:S5', when: 'done', satisfied: true, beforeRequirementId: 'R2', afterRequirementId: 'R2' },
    L3: { before: 'step:S1', after: 'task:T41', when: 'done', satisfied: true, beforeRequirementId: 'R1', afterRequirementId: 'R1' },
    L4: { before: 'task:T40', after: 'step:S3', when: 'passed', satisfied: true, beforeRequirementId: 'R1', afterRequirementId: 'R1' },
    L5: { before: 'task:T41', after: 'step:S3', when: 'done', satisfied: false, beforeRequirementId: 'R1', afterRequirementId: 'R1' },
    L6: { before: 'task:T47', after: 'task:T48', when: 'done', satisfied: false, beforeRequirementId: 'R3', afterRequirementId: 'R3' },
    L7: { before: 'requirement:R2', after: 'requirement:R3', when: 'merged', satisfied: false, beforeRequirementId: 'R2', afterRequirementId: 'R3' },
    L9: { before: null, after: 'step:S2', when: 'decided', satisfied: null, beforeRequirementId: null, afterRequirementId: 'R1' },
    L10: { before: 'step:S8', beforeAnchor: 'task:T48', after: 'step:S9', when: 'done', satisfied: false, beforeRequirementId: 'R3', afterRequirementId: 'R3' },
  },
  removedDependencies: ['L8'],
  unknownReferences: [{ node: 'dependency:L9', field: 'before' }],
  gapCodes: ['legacyTasksWithoutRequirement', 'stageNotRecorded', 'unknownReference'],
};

/// 情境 3：原型的需求、成員與任務，加上統筹記下的任務階段、計畫步驟與依賴。
/// 另加兩個任務：T53（R4 的整合驗證，已完成）、T54（R2 的交付，已取消）。
/// 依賴涵蓋同需求內、跨需求（R3 等 R2 合入）、已滿足與未滿足、一個步驟等兩筆只滿足一筆（S3）、已移除（L8），
/// 之後的核心才會寫的共同等待（L9：S2 安装测试等 D1「需要支持 Windows 10 吗？」决定，這一版讀不到、列為「关联未知」），
/// 以及一端是接到任務、沒列在任何一欄的步驟（L10：`beforeAnchor` 是接到的任務 T48）。
export function buildStepsScenario({ projectDir = '/var/tmp/flow-seed-project', nowMs = Date.now() } = {}) {
  const min = 60_000;
  const hr = 60 * min;
  const base = remapStepsIds(buildPrototypeScenario({ projectDir, nowMs }));
  const leader = 'pending:st-lead';

  const extraTasks = [
    {
      id: 't-st-53', code: 'T53', assigneeSessionId: 'pending:st-qiao', title: '整合验证：真机窄屏回归',
      status: 'done', worktreeBranch: 'team/dashboard-layout', requirementId: 'R4', batchId: 'B6', reworkOf: null,
      queueId: 'q-steps-t53', waitReason: null, prompt: '在真机上回归窄屏标题与列表滚动定位。',
      createdAt: nowMs - 26 * min, updatedAt: nowMs - 10 * min, deliveredAt: nowMs - 26 * min + 1000, finishedAt: nowMs - 10 * min,
    },
    {
      id: 't-st-54', code: 'T54', assigneeSessionId: 'pending:st-ning', title: '交付：上传私有版签名包',
      status: 'cancelled', worktreeBranch: null, requirementId: 'R2', batchId: 'B8', reworkOf: null,
      queueId: null, waitReason: null, prompt: '把签名后的私有版安装包上传到发布目录（改由统筹手动上传）。',
      createdAt: nowMs - 70 * min, updatedAt: nowMs - 60 * min, deliveredAt: null, finishedAt: nowMs - 60 * min,
    },
  ];
  const tasks = [...base.tasks, ...extraTasks];

  // 統筹的記錄，照時間先後（編號照這個順序配）。
  const ops = [
    { op: 'assign', at: nowMs - 7 * hr, task: 'T40', stage: 'develop' },
    { op: 'stepAdd', at: nowMs - 6 * hr - 50 * min, requirement: 'R1', stage: 'plan', name: '方案评审' },
    { op: 'stepSet', at: nowMs - 6 * hr - 20 * min, id: 'S1', state: 'done' },
    { op: 'stepAdd', at: nowMs - 6 * hr - 10 * min, requirement: 'R1', stage: 'verify', name: '安装测试' },
    { op: 'stepAdd', at: nowMs - 6 * hr - 9 * min, requirement: 'R1', stage: 'deliver', name: '发布 Windows 安装包' },
    { op: 'assign', at: nowMs - 4 * hr, task: 'T45', stage: 'plan', stageName: '复现' },
    { op: 'stepSkip', at: nowMs - 3 * hr - 40 * min, requirement: 'R2', stage: 'review' },
    { op: 'stepAdd', at: nowMs - 3 * hr - 39 * min, requirement: 'R2', stage: 'deliver', name: '上传签名包' },
    { op: 'stepAdd', at: nowMs - 3 * hr - 38 * min, requirement: 'R2', stage: 'verify', name: '安装包冒烟测试' },
    { op: 'assign', at: nowMs - 3 * hr, task: 'T46', stage: 'develop' },
    { op: 'dependAdd', at: nowMs - 3 * hr + 1000, before: 'T45', after: 'T46' },
    { op: 'dependAdd', at: nowMs - 3 * hr + 2000, before: 'S4', after: 'S5' },
    { op: 'assign', at: nowMs - 90 * min, task: 'T41', stage: 'develop', stageName: '移植' },
    { op: 'dependAdd', at: nowMs - 89 * min, before: 'S1', after: 'T41' },
    { op: 'dependAdd', at: nowMs - 88 * min, before: 'T40', after: 'S3', when: 'passed' },
    { op: 'dependAdd', at: nowMs - 88 * min + 1000, before: 'T41', after: 'S3' },
    { op: 'assign', at: nowMs - 80 * min, task: 'T44', stage: 'develop' },
    { op: 'assign', at: nowMs - 70 * min, task: 'T54', stage: 'deliver', stageName: '上传' },
    { op: 'stepAdd', at: nowMs - 45 * min, requirement: 'R3', stage: 'develop', name: '修复乱序事件' },
    { op: 'stepAdd', at: nowMs - 44 * min, requirement: 'R3', stage: 'review', name: '复审断线恢复' },
    { op: 'stepAdd', at: nowMs - 43 * min, requirement: 'R3', stage: 'verify', name: '弱网回归' },
    // T47 是 T46 的返工：步驟 S7 決定階段（開發）。
    { op: 'assign', at: nowMs - 40 * min, task: 'T47', reworkOf: 'T46', step: 'S7' },
    { op: 'stepAdd', at: nowMs - 28 * min, requirement: 'R4', stage: 'verify', name: '真机窄屏回归' },
    { op: 'stepAdd', at: nowMs - 27 * min, requirement: 'R4', stage: 'deliver', name: '合入 main 并写发布说明' },
    { op: 'assign', at: nowMs - 26 * min, task: 'T53', step: 'S10' },
    { op: 'assign', at: nowMs - 20 * min, task: 'T48', step: 'S8' },
    { op: 'dependAdd', at: nowMs - 20 * min + 1000, before: 'T47', after: 'T48' },
    { op: 'dependAdd', at: nowMs - 19 * min, before: 'R2', after: 'R3', when: 'merged' },
    { op: 'dependAdd', at: nowMs - 18 * min, before: 'R4', after: 'R1', when: 'merged' },
    { op: 'dependRemove', at: nowMs - 17 * min, id: 'L8' },
    // 冒烟测试并入 R1 的安装测试。
    { op: 'stepSet', at: nowMs - 15 * min, id: 'S6', state: 'cancelled' },
    // 之後的核心（共同等待）才會寫：S2 安装测试等統筹提問卡的決定（D1）。
    { op: 'futureDependency', at: nowMs - 5 * min, before: 'wait:D1', after: 'S2', when: 'decided' },
    // 一端是接到任務的步驟：弱网回归（S9）等复审（S8，接到 T48）。S8 與 T48 同在審查欄、不列出，畫在 T48 上。
    { op: 'dependAdd', at: nowMs - 4 * min, before: 'S8', after: 'S9' },
  ];
  const plan = replayPlanCommands({ leaderSessionId: leader, requirements: base.requirements, tasks, batches: base.batches, ops });

  const events = [
    ...base.events,
    {
      kind: 'dispatch', sessionId: leader, taskId: 't-st-54', createdAt: nowMs - 70 * min,
      payload: { text: '派发任务 T54', assignments: [{ code: 'T54', memberName: '阿宁', sessionId: 'pending:st-ning', title: '交付：上传私有版签名包' }] },
    },
    {
      kind: 'task_cancelled', sessionId: leader, taskId: 't-st-54', createdAt: nowMs - 60 * min,
      payload: { taskCode: 'T54', taskTitle: '交付：上传私有版签名包', text: '任务 T54 已取消：改由统筹手动上传' },
    },
    {
      kind: 'dispatch', sessionId: leader, taskId: 't-st-53', createdAt: nowMs - 26 * min,
      payload: { text: '派发任务 T53', assignments: [{ code: 'T53', memberName: '小乔', sessionId: 'pending:st-qiao', title: '整合验证：真机窄屏回归' }] },
    },
    {
      kind: 'task_done', sessionId: leader, taskId: 't-st-53', createdAt: nowMs - 10 * min,
      payload: { taskCode: 'T53', taskTitle: '整合验证：真机窄屏回归', status: 'done', summary: '真机窄屏回归完成。', text: '任务 T53 已完成' },
    },
  ].sort((a, b) => a.createdAt - b.createdAt);

  return {
    ...base,
    scenario: 'steps',
    project: { ...base.project, name: 'flow-steps' },
    team: { ...base.team, name: '流程步骤预览团队' },
    tasks: tasks.map((t) => {
      const recorded = plan.taskStages.get(t.code);
      return { ...t, stage: recorded?.stage ?? null, stageName: recorded?.stageName ?? null };
    }),
    events,
    flowSteps: plan.steps,
    dependencies: plan.dependencies,
  };
}

/// 情境 4：原型的需求、成員與任務，加上驗證的批次與輪次、交付記錄與需求、批次的變更事件。
/// - B6（R4，整合中）已是第 2 輪：本輪的「Flutter 相关测试」（vj-42）失敗；上一輪的同名驗證（vj-dl-41，通過）列為歷史。
/// - B4（R2，已合入）有發布、部署兩筆交付記錄（DL1、DL2）；R2 另有開發中的 B8，合入是 partial。
/// - R6（已完成）的 B3 已合入、沒有交付記錄：「未记录交付」。R5 已取消：交付不適用。
/// - 時間線：B6 第二次轉入整合、B4 與 B3 合入、R6 完成。
export function buildDeliveryScenario({ projectDir = '/var/tmp/flow-seed-project', nowMs = Date.now() } = {}) {
  const min = 60_000;
  const hr = 60 * min;
  const day = 24 * hr;
  const base = JSON.parse(
    JSON.stringify(buildPrototypeScenario({ projectDir, nowMs }))
      .replaceAll('team-flow-proto', 'team-flow-delivery')
      .replaceAll('proj-flow-proto', 'proj-flow-delivery'),
  );
  const leader = 'pending:lead';
  const teamId = base.team.id;

  const requirements = [
    ...base.requirements,
    {
      id: 'R6', title: '通知去重', quote: '同一条通知不要重复推送', status: 'done',
      createdAt: nowMs - 2 * day - hr, updatedAt: nowMs - day - 3 * hr, finishedAt: nowMs - day - 3 * hr,
    },
  ];
  const batches = [
    ...base.batches.map((b) => (b.id === 'B6' ? { ...b, integrationRound: 2 } : b)),
    {
      id: 'B4', requirementId: 'R2', title: '私有版签名', status: 'merged', mergedCommit: 'b4c5d6e7f8a9',
      startedAt: nowMs - 2 * day + 2 * hr, updatedAt: nowMs - 20 * hr, endedAt: nowMs - 20 * hr,
      integratingAt: nowMs - 22 * hr, integrationRound: 1,
    },
    {
      id: 'B3', requirementId: 'R6', title: '通知去重', status: 'merged', mergedCommit: 'c3d4e5f6a7b8',
      startedAt: nowMs - 2 * day, updatedAt: nowMs - day - 4 * hr, endedAt: nowMs - day - 4 * hr,
      integratingAt: nowMs - day - 6 * hr, integrationRound: 1,
    },
  ];

  const roundOneAt = nowMs - 3 * hr;
  const verifies = [
    ...base.verifies.map((v) => (v.id === 'vj-42' ? { ...v, data: { ...v.data, batches: { B6: 2 } } } : v)),
    {
      id: 'vj-dl-41',
      name: 'Flutter 相关测试',
      tree: 'tree-proto-b6-r1',
      resource: 'test-runner',
      status: 'passed',
      finished: roundOneAt + 5 * min,
      data: makeVerifyJob({
        id: 'vj-dl-41',
        teamId,
        name: 'Flutter 相关测试',
        branch: 'team/dashboard-layout',
        commit: 'f1e2d3c4b5a6',
        tree: 'tree-proto-b6-r1',
        projectDir,
        logPath: path.join(projectDir, '.verify-logs/vj-dl-41.log'),
        requesters: [leader],
        requests: { [leader]: roundOneAt },
        status: 'passed',
        queuedAt: roundOneAt,
        startedAt: roundOneAt + 2000,
        finishedAt: roundOneAt + 5 * min,
        exitCode: 0,
        batches: { B6: 1 },
      }),
    },
  ];

  const deliveries = [
    {
      id: 'DL1', requirementId: 'R2', batchId: 'B4', kind: 'released', ref: 'v0.41.0', note: '私有版签名包',
      createdBy: leader, createdAt: nowMs - 19 * hr,
    },
    {
      id: 'DL2', requirementId: 'R2', batchId: 'B4', kind: 'deployed', ref: 'v0.41.0', note: null,
      createdBy: leader, createdAt: nowMs - 18 * hr,
    },
  ];

  const batchUpdate = (batch, from, to, at) => ({
    kind: 'batch_update', sessionId: leader, taskId: null, createdAt: at,
    payload: {
      batchId: batch.id, requirementId: batch.requirementId, title: batch.title, from, to,
      mergedCommit: to === 'merged' ? batch.mergedCommit : null, integrationRound: batch.integrationRound ?? 0,
      text: `批次 ${batch.id}「${batch.title}」：${BATCH_STATUS_TEXT[from]} → ${BATCH_STATUS_TEXT[to]}` +
        (to === 'merged' ? `（${batch.mergedCommit.slice(0, 7)}）` : ''),
    },
  });
  const byId = Object.fromEntries(batches.map((b) => [b.id, b]));
  const events = [
    ...base.events,
    batchUpdate(byId.B3, 'integrating', 'merged', nowMs - day - 4 * hr),
    {
      kind: 'requirement_update', sessionId: leader, taskId: null, createdAt: nowMs - day - 3 * hr,
      payload: {
        requirementId: 'R6', title: '通知去重', from: 'open', to: 'done', finishedAt: nowMs - day - 3 * hr,
        text: '需求 R6「通知去重」：开放 → 已完成',
      },
    },
    batchUpdate(byId.B4, 'integrating', 'merged', nowMs - 20 * hr),
    batchUpdate(byId.B6, 'running', 'integrating', byId.B6.integratingAt),
  ].sort((a, b) => a.createdAt - b.createdAt);

  return {
    ...base,
    scenario: 'delivery',
    project: { ...base.project, name: 'flow-delivery' },
    team: { ...base.team, name: '流程交付预览团队' },
    requirements,
    batches,
    verifies,
    events,
    deliveries,
  };
}

const BATCH_STATUS_TEXT = { running: '进行中', integrating: '整合中', merged: '已合入', cancelled: '已取消' };

/// delivery 情境在 `/flow` 應有的樣子（verify 與單元測試共用）。
export const DELIVERY_EXPECTED = {
  deliveries: ['DL1', 'DL2'],
  b6: { state: 'failed', match: 'batchRound', round: 2, nodes: ['verify:B6:vj-42'], history: [['vj-dl-41', 1]] },
  milestones: {
    R1: { merged: 'notStarted', delivered: 'notStarted' },
    R2: { merged: 'partial', delivered: 'recorded', records: ['DL1', 'DL2'] },
    R4: { merged: 'notStarted', delivered: 'notStarted' },
  },
  ended: {
    R5: { closed: 'cancelled', delivered: 'notApplicable' },
    R6: { closed: 'done', merged: 'done', delivered: 'notRecorded' },
  },
};

/// 對照 delivery 情境的 `/flow` 快照，列出每一處不符；全部相符時傳回摘要。
export function checkDeliveryFlow(flowSnap) {
  const problems = [];
  const expect = (ok, message) => {
    if (!ok) problems.push(message);
  };
  const want = DELIVERY_EXPECTED;
  expect(flowSnap?.capabilities?.verifyMatch === 'batchRound', `capabilities.verifyMatch 应为 batchRound，实际 ${flowSnap?.capabilities?.verifyMatch}`);
  expect(flowSnap?.capabilities?.deliveryRecords === true, `capabilities.deliveryRecords 应为 true，实际 ${flowSnap?.capabilities?.deliveryRecords}`);
  const deliveryIds = (flowSnap?.deliveries || []).map((d) => d.id);
  expect(JSON.stringify(deliveryIds) === JSON.stringify(want.deliveries), `交付记录应为 ${want.deliveries.join('、')}，实际 ${deliveryIds.join('、')}`);
  const open = Object.fromEntries((flowSnap?.requirements || []).map((r) => [r.id, r]));
  const ended = Object.fromEntries((flowSnap?.ended?.requirements || []).map((r) => [r.id, r]));
  const b6 = open.R4?.batches?.find((b) => b.id === 'B6')?.verify;
  expect(b6, 'R4 缺少批次 B6 的验证');
  if (b6) {
    expect(b6.state === want.b6.state && b6.match === want.b6.match && b6.round === want.b6.round,
      `B6 验证应为 ${want.b6.state}/${want.b6.match}/第 ${want.b6.round} 轮，实际 ${b6.state}/${b6.match}/第 ${b6.round} 轮`);
    expect(JSON.stringify(b6.nodes) === JSON.stringify(want.b6.nodes), `B6 本轮节点应为 ${want.b6.nodes.join('、')}，实际 ${(b6.nodes || []).join('、')}`);
    const history = (b6.history || []).map((h) => [h.jobId, h.round]);
    expect(JSON.stringify(history) === JSON.stringify(want.b6.history), `B6 历史应为 ${JSON.stringify(want.b6.history)}，实际 ${JSON.stringify(history)}`);
  }
  for (const [id, w] of Object.entries(want.milestones)) {
    const m = open[id]?.milestones;
    expect(m, `${id} 缺少 milestones`);
    if (!m) continue;
    expect(m.merged?.state === w.merged, `${id} 合入应为 ${w.merged}，实际 ${m.merged?.state}`);
    expect(m.delivered?.state === w.delivered, `${id} 交付应为 ${w.delivered}，实际 ${m.delivered?.state}`);
    if (w.records) {
      expect(JSON.stringify(m.delivered?.records) === JSON.stringify(w.records), `${id} 交付记录应为 ${w.records.join('、')}，实际 ${(m.delivered?.records || []).join('、')}`);
    }
  }
  for (const [id, w] of Object.entries(want.ended)) {
    const m = ended[id]?.milestones;
    expect(m, `已结束的 ${id} 缺少 milestones`);
    if (!m) continue;
    expect(m.closed?.state === w.closed, `${id} 关闭应为 ${w.closed}，实际 ${m.closed?.state}`);
    expect(m.delivered?.state === w.delivered, `${id} 交付应为 ${w.delivered}，实际 ${m.delivered?.state}`);
    if (w.merged) expect(m.merged?.state === w.merged, `${id} 合入应为 ${w.merged}，实际 ${m.merged?.state}`);
  }
  if (problems.length > 0) {
    throw new Error(`delivery /flow 与预期不符：\n- ${problems.join('\n- ')}`);
  }
  return {
    verifyMatch: flowSnap.capabilities.verifyMatch,
    deliveries: deliveryIds,
    b6: { state: b6.state, round: b6.round, history: b6.history.length },
  };
}

export function buildScenario(scenario, opts = {}) {
  if (scenario === 'prototype') return buildPrototypeScenario(opts);
  if (scenario === 'stress') return buildStressScenario(opts);
  if (scenario === 'steps') return buildStepsScenario(opts);
  if (scenario === 'delivery') return buildDeliveryScenario(opts);
  throw new Error(`未知情境：${scenario}（仅支持 ${SCENARIOS.join('、')}）`);
}

/// 把離線情境裡的待喚醒席位（`pending:*`）改綁為真會話 ID 與原生對話 ID（`conversation_id`），
/// 供核心在恢復同一段對話時由 `attempts::replace_session` 自動承接已寫入的嘗試證據。
export function applySessionBindings(data, sessionBindings) {
  if (!sessionBindings || Object.keys(sessionBindings).length === 0) return data;
  const mapSid = (sid) => (sid && sessionBindings[sid]?.sessionId ? sessionBindings[sid].sessionId : sid);
  const convOf = (sid) => (sid && sessionBindings[sid]?.conversationId ? sessionBindings[sid].conversationId : null);

  return {
    ...data,
    members: data.members.map((m) => ({ ...m, sessionId: mapSid(m.sessionId) })),
    tasks: data.tasks.map((t) => ({ ...t, assigneeSessionId: mapSid(t.assigneeSessionId) })),
    reviews: data.reviews.map((rv) => ({ ...rv, reviewerSessionId: mapSid(rv.reviewerSessionId) })),
    attempts: data.attempts.map((att) => ({
      ...att,
      sessionId: mapSid(att.sessionId),
      conversationId: convOf(att.sessionId) ?? att.conversationId ?? null,
    })),
    watchdogIncidents: data.watchdogIncidents.map((inc) => ({
      ...inc,
      data: { ...inc.data, sessionId: mapSid(inc.data.sessionId) },
    })),
    verifies: data.verifies.map((v) => ({
      ...v,
      data: {
        ...v.data,
        requesters: (v.data.requesters || []).map(mapSid),
        requests: Object.fromEntries(Object.entries(v.data.requests || {}).map(([k, val]) => [mapSid(k), val])),
      },
    })),
    events: data.events.map((ev) => ({
      ...ev,
      sessionId: mapSid(ev.sessionId),
      payload: Array.isArray(ev.payload?.assignments)
        ? {
            ...ev.payload,
            assignments: ev.payload.assignments.map((a) => ({ ...a, sessionId: mapSid(a.sessionId) })),
          }
        : ev.payload,
    })),
    ...(data.flowSteps ? { flowSteps: data.flowSteps.map((s) => ({ ...s, createdBy: mapSid(s.createdBy) })) } : {}),
    ...(data.dependencies
      ? {
          dependencies: data.dependencies.map((d) => ({
            ...d,
            createdBy: mapSid(d.createdBy),
            removedBy: mapSid(d.removedBy),
          })),
        }
      : {}),
    ...(data.deliveries ? { deliveries: data.deliveries.map((d) => ({ ...d, createdBy: mapSid(d.createdBy) })) } : {}),
    livePlan: {
      ...data.livePlan,
      leaderSessionId: mapSid(data.livePlan.leaderSessionId),
      executingMembers: data.livePlan.executingMembers.map(mapSid),
      executingBindings: data.livePlan.executingMembers.map((pendingSid) => ({
        pendingSessionId: pendingSid,
        sessionId: mapSid(pendingSid),
        conversationId: convOf(pendingSid),
      })),
    },
  };
}

// ---- SQLite 寫入（經 python3 -I 標準庫 sqlite3，由 tap-code-server 先跑正式遷移） ----

const PYTHON_SEED_SQL = `
import json, sqlite3, sys

db_path = sys.argv[1]
payload = json.load(sys.stdin)

conn = sqlite3.connect(db_path, timeout=0)
conn.isolation_level = None
cur = conn.cursor()

try:
    cur.execute("BEGIN IMMEDIATE")
    required = {
        "projects", "teams", "team_members", "team_requirements", "team_batches",
        "team_tasks", "team_task_reviews", "team_task_attempts",
        "team_watchdog_work", "team_watchdog_incidents", "team_verify", "team_events",
    }
    present = {row[0] for row in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    missing = sorted(required - present)
    if missing:
        raise RuntimeError(f"数据库缺少必要数据表（请先由 tap-code-server 初始化）：{', '.join(missing)}")
    # 階段、計畫步驟與依賴（第二步第一批）：舊內核沒有這些欄位與資料表，只有 steps 情境需要。
    has_plan_tables = {"team_flow_steps", "team_dependencies"} <= present
    has_stage_cols = {"stage", "stage_name"} <= {row[1] for row in cur.execute("PRAGMA table_info(team_tasks)")}
    if (payload.get("flowSteps") or payload.get("dependencies")) and not has_plan_tables:
        raise RuntimeError("数据库缺少 team_flow_steps、team_dependencies：这个情境需要能记录计划步骤与依赖的内核")
    if any(t.get("stage") or t.get("stageName") for t in payload.get("tasks", [])) and not has_stage_cols:
        raise RuntimeError("数据库的 team_tasks 缺少 stage、stage_name：这个情境需要能记录任务阶段的内核")
    # 驗證的批次與輪次、交付記錄（第二步第三批）：只有 delivery 情境需要。
    has_deliveries = "team_deliveries" in present
    has_round_col = "integration_round" in {row[1] for row in cur.execute("PRAGMA table_info(team_batches)")}
    if payload.get("deliveries") and not has_deliveries:
        raise RuntimeError("数据库缺少 team_deliveries：这个情境需要能记录交付的内核")
    if any(b.get("integrationRound") for b in payload.get("batches", [])) and not has_round_col:
        raise RuntimeError("数据库的 team_batches 缺少 integration_round：这个情境需要能记录整合轮次的内核")

    proj = payload["project"]
    team = payload["team"]
    tid = team["id"]

    # 同一暫存目錄重複灌同一個團隊時先清理舊列，避免主鍵衝突。
    plan_tables = [("team_dependencies", "team_id"), ("team_flow_steps", "team_id")] if has_plan_tables else []
    if has_deliveries:
        plan_tables.append(("team_deliveries", "team_id"))
    for table, col in plan_tables + [
        ("team_events", "team_id"),
        ("team_verify", "team"),
        ("team_watchdog_incidents", "team_id"),
        ("team_watchdog_work", "team_id"),
        ("team_task_attempts", "team_id"),
        ("team_task_reviews", "team_id"),
        ("team_tasks", "team_id"),
        ("team_batches", "team_id"),
        ("team_requirements", "team_id"),
        ("team_members", "team_id"),
        ("teams", "id"),
    ]:
        cur.execute(f"DELETE FROM {table} WHERE {col} = ?", (tid,))

    # 若同路徑的專案已存在，沿用該專案 id 以符合 projects.path UNIQUE。
    existing_proj = cur.execute("SELECT id FROM projects WHERE path = ?", (proj["path"],)).fetchone()
    if existing_proj:
        project_id = existing_proj[0]
    else:
        project_id = proj["id"]
        cur.execute(
            "INSERT INTO projects (id, name, path) VALUES (?, ?, ?)",
            (project_id, proj["name"], proj["path"]),
        )

    cur.execute(
        """INSERT INTO teams (
            id, name, project_id, auto_worktree, status, created_at, updated_at,
            idle_sleep_minutes, notify_leader, watchdog_profile
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        (
            tid, team["name"], project_id, team["autoWorktree"], team["status"],
            team["createdAt"], team["updatedAt"], team["idleSleepMinutes"],
            team["notifyLeader"], team["watchdogProfile"],
        ),
    )

    for m in payload["members"]:
        cur.execute(
            """INSERT INTO team_members (
                team_id, session_id, display_name, role, use_worktree, sort_order,
                agent, args_json, profile, sleeping_at, briefed_at, joined_at
            ) VALUES (?, ?, ?, ?, 0, ?, ?, '[]', NULL, NULL, ?, ?)""",
            (tid, m["sessionId"], m["displayName"], m["role"], m["sortOrder"], m["agent"], team["createdAt"], team["createdAt"]),
        )

    if payload.get("stage") == "bootstrap":
        cur.execute("COMMIT")
        print(json.dumps({"projectId": project_id, "teamId": tid}))
        sys.exit(0)

    for r in payload["requirements"]:
        cur.execute(
            """INSERT INTO team_requirements (
                team_id, id, title, quote, status, created_at, updated_at, finished_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            (tid, r["id"], r["title"], r["quote"], r["status"], r["createdAt"], r["updatedAt"], r["finishedAt"]),
        )

    for b in payload["batches"]:
        cur.execute(
            """INSERT INTO team_batches (
                team_id, id, requirement_id, title, status, merged_commit,
                started_at, updated_at, ended_at, integrating_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                tid, b["id"], b["requirementId"], b["title"], b["status"],
                b["mergedCommit"], b["startedAt"], b["updatedAt"], b["endedAt"], b["integratingAt"],
            ),
        )
        if b.get("integrationRound"):
            cur.execute(
                "UPDATE team_batches SET integration_round = ? WHERE team_id = ? AND id = ?",
                (b["integrationRound"], tid, b["id"]),
            )

    for d in payload.get("deliveries", []):
        cur.execute(
            """INSERT INTO team_deliveries (
                team_id, id, requirement_id, batch_id, kind, ref, note, created_by, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                tid, d["id"], d["requirementId"], d["batchId"], d["kind"], d["ref"], d["note"],
                d["createdBy"], d["createdAt"],
            ),
        )

    for t in payload["tasks"]:
        cur.execute(
            """INSERT INTO team_tasks (
                id, team_id, code, assignee_session_id, title, status, worktree_branch,
                created_at, updated_at, requirement_id, batch_id, rework_of,
                queue_id, delivered_at, finished_at, prompt, wait_reason
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                t["id"], tid, t["code"], t["assigneeSessionId"], t["title"], t["status"],
                t["worktreeBranch"], t["createdAt"], t["updatedAt"], t["requirementId"],
                t["batchId"], t["reworkOf"], t["queueId"], t["deliveredAt"], t["finishedAt"],
                t["prompt"], t["waitReason"],
            ),
        )
        if t.get("stage") or t.get("stageName"):
            cur.execute(
                "UPDATE team_tasks SET stage = ?, stage_name = ? WHERE team_id = ? AND id = ?",
                (t.get("stage"), t.get("stageName"), tid, t["id"]),
            )

    for s in payload.get("flowSteps", []):
        cur.execute(
            """INSERT INTO team_flow_steps (
                team_id, id, requirement_id, stage, name, state, task_code, created_by, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                tid, s["id"], s["requirementId"], s["stage"], s["name"], s["state"],
                s["taskCode"], s["createdBy"], s["createdAt"], s["updatedAt"],
            ),
        )

    for d in payload.get("dependencies", []):
        cur.execute(
            """INSERT INTO team_dependencies (
                team_id, id, before_ref, after_ref, kind, when_cond, created_by, created_at, removed_at, removed_by
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                tid, d["id"], d["beforeRef"], d["afterRef"], d["kind"], d["when"],
                d["createdBy"], d["createdAt"], d["removedAt"], d["removedBy"],
            ),
        )

    for rv in payload["reviews"]:
        cur.execute(
            """INSERT INTO team_task_reviews (
                id, team_id, task_id, reviewer_session_id, must_count, should_count,
                optional_count, verdict, report_path, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                rv["id"], tid, rv["taskId"], rv["reviewerSessionId"], rv["must"],
                rv["should"], rv["optional"], rv["verdict"], rv["reportPath"], rv["createdAt"],
            ),
        )

    for att in payload["attempts"]:
        cur.execute(
            """INSERT INTO team_task_attempts (
                id, team_id, task_id, session_id, queue_id, parent_attempt_id, kind, digest,
                queued_at, write_started_at, write_finished_at, written_at, write_state,
                conversation_id, baseline, checkpoint, confirmed_at, event_at, event_key, corroborated, body
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?)""",
            (
                att["id"], tid, att["taskId"], att["sessionId"], att["queueId"],
                att["parentAttemptId"], att["kind"], att["digest"], att["queuedAt"],
                att["writeStartedAt"], att["writeFinishedAt"], att["writtenAt"],
                att["writeState"], att.get("conversationId"), att["confirmedAt"], att["eventAt"], att["eventKey"],
                att["corroborated"], att["body"],
            ),
        )

    for w in payload["watchdogWork"]:
        cur.execute(
            """INSERT INTO team_watchdog_work (
                attempt_id, team_id, progress_at, turn_open, reply_key,
                report_kind, conclusion_key, inherits_input, concluded_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                w["attemptId"], tid, w["progressAt"], w["turnOpen"], w["replyKey"],
                w["reportKind"], w["conclusionKey"], w["inheritsInput"], w["concludedAt"],
            ),
        )

    for inc in payload["watchdogIncidents"]:
        cur.execute(
            """INSERT INTO team_watchdog_incidents (
                id, team_id, task_id, attempt_id, kind, since, resolved_at, data, episode
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                inc["id"], tid, inc["taskId"], inc["attemptId"], inc["kind"],
                inc["since"], inc["resolvedAt"], json.dumps(inc["data"], ensure_ascii=False), inc["episode"],
            ),
        )

    for v in payload["verifies"]:
        cur.execute(
            """INSERT INTO team_verify (id, team, name, tree, resource, status, finished, data)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                v["id"], tid, v["name"], v["tree"], v["resource"], v["status"],
                v["finished"], json.dumps(v["data"], ensure_ascii=False),
            ),
        )

    for ev in payload["events"]:
        cur.execute(
            """INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?)""",
            (tid, ev["kind"], ev["sessionId"], ev["taskId"], json.dumps(ev["payload"], ensure_ascii=False), ev["createdAt"]),
        )

    for setting in payload.get("settings", []):
        cur.execute(
            "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (setting["key"], setting["value"]),
        )

    cur.execute("COMMIT")
    print(json.dumps({"projectId": project_id, "teamId": tid}))
except Exception as exc:
    try:
        cur.execute("ROLLBACK")
    except Exception:
        pass
    print(str(exc), file=sys.stderr)
    sys.exit(1)
finally:
    conn.close()
`;

function cleanEnvForServer() {
  const env = {};
  for (const [key, val] of Object.entries(process.env)) {
    if (/^(TAP_CODE|CLAUDE|ANTHROPIC|DISABLE_TELEMETRY|GEMINI|GOOGLE|OPENAI|CODEX|GIT_)/.test(key)) continue;
    env[key] = val;
  }
  return env;
}

/// 離線把情境寫進暫存資料目錄（先做安全與佔用檢查，若尚未初始化則由 tap-code-server 執行遷移）。
export async function seedDataDir({
  dataDir,
  scenario = 'prototype',
  dataBuilder = null,
  server = path.join(REPO, 'server/target/debug/tap-code-server'),
  projectDir,
  nowMs = Date.now(),
  stage = 'full',
  sessionBindings = null,
} = {}) {
  const safeDir = assertSafeTempDataDir(dataDir);
  await assertDataDirNotInUse(safeDir);
  fs.mkdirSync(safeDir, { recursive: true, mode: 0o700 });

  const dbPath = path.join(safeDir, 'tap-code.sqlite3');
  if (!fs.existsSync(dbPath)) {
    if (!fs.existsSync(server)) {
      throw new Error(`找不到 tap-code-server 用来初始化数据库结构：${server}`);
    }
    execFileSync(server, ['--data-dir', safeDir, 'token', 'create', '--label', 'flow-seed'], {
      stdio: 'pipe',
      env: cleanEnvForServer(),
    });
  }

  const effectiveProject = projectDir ? resolveRealish(projectDir) : path.join(path.dirname(safeDir), 'project');
  const rawData =
    typeof dataBuilder === 'function'
      ? dataBuilder({ projectDir: effectiveProject, nowMs })
      : buildScenario(scenario, { projectDir: effectiveProject, nowMs });
  const data = applySessionBindings(rawData, sessionBindings);

  const pyRes = spawnSync('python3', ['-I', '-c', PYTHON_SEED_SQL, dbPath], {
    input: JSON.stringify({ ...data, stage }),
    encoding: 'utf8',
  });
  if (pyRes.status !== 0) {
    throw new Error(`写入测试数据库失败：${(pyRes.stderr || pyRes.stdout || '').trim()}`);
  }
  const written = JSON.parse(pyRes.stdout.trim());

  const openRequirements = data.requirements.filter((r) => r.status === 'open').length;
  const cancelledRequirements = data.requirements.filter((r) => r.status === 'cancelled').length;
  const unownedTasks = data.tasks.filter((t) => !t.requirementId).length;
  const openWatchdogIncidents = data.watchdogIncidents.filter((inc) => inc.resolvedAt === null).length;

  return {
    scenario,
    stage,
    dataDir: safeDir,
    dbPath,
    projectId: written.projectId,
    teamId: written.teamId,
    teamName: data.team.name,
    counts: {
      members: data.members.length,
      requirements: data.requirements.length,
      openRequirements,
      cancelledRequirements,
      batches: data.batches.length,
      tasks: data.tasks.length,
      unownedTasks,
      reviews: data.reviews.length,
      attempts: data.attempts.length,
      watchdogWork: data.watchdogWork.length,
      watchdogIncidents: data.watchdogIncidents.length,
      openWatchdogIncidents,
      verifies: data.verifies.length,
      events: data.events.length,
      ...(data.flowSteps ? { flowSteps: data.flowSteps.length } : {}),
      ...(data.dependencies ? { dependencies: data.dependencies.length } : {}),
      ...(data.deliveries ? { deliveries: data.deliveries.length } : {}),
    },
    livePlan: data.livePlan,
  };
}

// ---- 執行證據與提問卡（記憶體狀態）：在測試後端裡喚醒假 CLI 並停在忙碌／提問卡 ----

async function wakeAndWaitIdle(backend, teamId, sessionId, label) {
  const detail = await backend.api('GET', `/teams/${encodeURIComponent(teamId)}`);
  const members = detail.members ?? detail.team?.members ?? [];
  const existing = members.find((m) => m.sessionId === sessionId);
  let realId = sessionId;
  if (!existing || existing.status !== 'running') {
    const woke = await backend.api(
      'POST',
      `/teams/${encodeURIComponent(teamId)}/members/${encodeURIComponent(realId)}/wake?force=true`,
      {},
    );
    realId = woke.sessionId ?? realId;
  }
  await until(`${label}（${realId}）空閒`, async () => (await backend.live(realId))?.cli?.state === 'idle', 60000);
  return realId;
}

/// 階段 1：在尚未寫入任務與嘗試的暫時後端中喚醒執行成員並跑一輪就緒對話，拿到真會話 ID 與原生對話 ID（`agentSessionId`），
/// 讓階段 2 離線寫入的嘗試帶有相同 `conversation_id`，階段 3 恢復會話時由核心 `attempts::replace_session` 自動承接。
async function bootstrapExecutingSessions(backend, seeded) {
  const { teamId, livePlan } = seeded;
  const bindings = {};
  for (const pendingSid of livePlan.executingMembers) {
    const realId = await wakeAndWaitIdle(backend, teamId, pendingSid, `预热成员 ${pendingSid}`);
    // 送一則不產生助理回覆的初始化輸入：寫出原生對話檔並綁定 agentSessionId，
    // 避免階段 3 恢復會話時被團隊輪詢誤判為剛完成的任務結論（concluded_at）。
    await backend.api('POST', `/sessions/${encodeURIComponent(realId)}/queue`, { text: 'FAKE_INIT_SESSION' });
    const conversationId = await until(
      `预热成员 ${pendingSid}（${realId}）生成对话记录并回到空闲`,
      async () => {
        const snap = await backend.live(realId);
        if (snap?.cli?.state !== 'idle') return null;
        const tr = await backend.api('GET', `/sessions/${encodeURIComponent(realId)}/transcript`).catch(() => null);
        if (tr?.available && tr?.agentSessionId && Array.isArray(tr.events) && tr.events.length > 0) {
          return tr.agentSessionId;
        }
        return null;
      },
      45000,
    );
    bindings[pendingSid] = { sessionId: realId, conversationId };
  }
  return bindings;
}

/// 讓測試後端裡的目標執行成員真正進入 CliState::Busy，並讓統筹的假 CLI 開出一張還在等的 AskUserQuestion 提問卡。
export async function activateLiveFlow(backend, seeded) {
  const { teamId, livePlan } = seeded;
  const executingSessionIds = {};
  const entries =
    livePlan.executingBindings ??
    livePlan.executingMembers.map((sid) => ({ pendingSessionId: sid, sessionId: sid }));

  for (const entry of entries) {
    const realId = await wakeAndWaitIdle(backend, teamId, entry.sessionId, `成员 ${entry.pendingSessionId}`);
    await backend.api('POST', `/sessions/${encodeURIComponent(realId)}/queue`, { text: '一直工作' });
    await until(
      `成员 ${entry.pendingSessionId}（${realId}）进入忙碌`,
      async () => (await backend.live(realId))?.cli?.state === 'busy',
      30000,
    );
    executingSessionIds[entry.pendingSessionId] = realId;
  }

  const leaderId = await wakeAndWaitIdle(backend, teamId, livePlan.leaderSessionId, '统筹');
  const askPayload = JSON.stringify({ questions: [livePlan.questionCard] });
  await backend.api('POST', `/sessions/${encodeURIComponent(leaderId)}/queue`, {
    text: `FAKE_ASK_QUESTION:${askPayload}`,
  });
  const leaderLive = await until(
    `统筹（${leaderId}）打开提问卡`,
    async () => {
      const snap = await backend.live(leaderId);
      if (snap?.cli?.state === 'waiting' && snap?.approval?.tool === 'AskUserQuestion') return snap;
      return null;
    },
    30000,
  );

  return {
    leaderId,
    executingSessionIds,
    approvalId: leaderLive.approval.id,
    approval: leaderLive.approval,
  };
}

/// 一步到位：建立暫存目錄、灌入情境、啟動測試後端（--listen 127.0.0.1:0），視需要啟動假 CLI 產生即時執行證據與提問卡。
/// live 模式分三階段且嚴格遵守「後端執行中不寫資料庫」：
/// 1. 只灌入專案、團隊與成員，啟動暫時後端喚醒執行成員取得真會話與原生對話 ID，接著完全停止暫時後端並確認無殘留程序；
/// 2. 在離線狀態經安全與佔用檢查寫入完整情境，使執行中任務的嘗試已綁定真會話與 `conversation_id`；
/// 3. 啟動最終測試後端，恢復上述執行成員（核心 `attempts::replace_session` 自動承接已寫入的嘗試）並切入 `CliState::Busy`，
///    最後才喚醒統籌開出 `AskUserQuestion` 提問卡（不會因重啟被標成過期）。
export async function startSeededBackend({
  server = path.join(REPO, 'server/target/debug/tap-code-server'),
  app,
  bridge,
  scenario = 'prototype',
  dataBuilder = null,
  live = true,
  root,
  keep = false,
} = {}) {
  const ownsRoot = !root;
  const rawRoot = root
    ? (fs.mkdirSync(root, { recursive: true }), root)
    : fs.mkdtempSync(path.join(process.env.PREVIEW_TMP || '/var/tmp', `preview-flow-${scenario}-`));
  const realRoot = assertSafeTempDataDir(rawRoot);
  const dataDir = path.join(realRoot, 'data');
  const projectDir = path.join(realRoot, 'project');

  let effectiveApp = app;
  if (!effectiveApp || !fs.existsSync(path.join(effectiveApp, 'index.html'))) {
    effectiveApp = path.join(realRoot, 'web-placeholder');
    fs.mkdirSync(effectiveApp, { recursive: true });
    fs.writeFileSync(path.join(effectiveApp, 'index.html'), '<!doctype html><title>flow-seed</title>\n');
  }

  let bootBackend = null;
  let backend = null;
  try {
    let sessionBindings = null;
    if (live) {
      const bootSeeded = await seedDataDir({ dataDir, scenario, dataBuilder, server, projectDir, stage: 'bootstrap' });
      bootBackend = await startBackend({ server, app: effectiveApp, bridge, root: realRoot, keep: true });
      sessionBindings = await bootstrapExecutingSessions(bootBackend, bootSeeded);
      await bootBackend.stop();
      const bootLeft = bootBackend.leftovers();
      bootBackend.cleanup();
      bootBackend = null;
      if (bootLeft.length > 0) {
        throw new Error(`预热后端收尾后仍残留进程：${bootLeft.join('；')}`);
      }
    }

    const seeded = await seedDataDir({ dataDir, scenario, dataBuilder, server, projectDir, sessionBindings });
    backend = await startBackend({ server, app: effectiveApp, bridge, root: realRoot, keep: true });
    const liveState = live ? await activateLiveFlow(backend, seeded) : null;

    const origStop = backend.stop.bind(backend);
    const origCleanup = backend.cleanup.bind(backend);
    backend.stop = async () => {
      await origStop();
    };
    backend.cleanup = () => {
      origCleanup();
      if (!keep && ownsRoot) {
        try {
          fs.rmSync(realRoot, { recursive: true, force: true });
        } catch {}
      }
    };
    return { backend, seeded, live: liveState };
  } catch (err) {
    if (bootBackend) {
      await bootBackend.stop().catch(() => {});
      bootBackend.cleanup();
    }
    if (backend) {
      await backend.stop().catch(() => {});
      backend.cleanup();
    }
    if (!keep && ownsRoot) {
      try {
        fs.rmSync(realRoot, { recursive: true, force: true });
      } catch {}
    }
    throw err;
  }
}

// ---- 驗證情境：起測試後端、查 API 並確認收尾無殘留 ----

/// 當 /flow 的 executingMembers 少於預期時，整理出少掉的成員與其進行中任務節點的 state／stateReason，便於定位競態或回歸。
export function describeMissingExecutingMembers(flowSnap, executingSessionIds) {
  if (!flowSnap || !executingSessionIds) return '';
  const membersById = new Map((flowSnap.members || []).map((m) => [m.memberId, m]));
  const allNodes = [
    ...(flowSnap.requirements || []).flatMap((r) => r.nodes || []),
    ...(flowSnap.unowned?.nodes || []),
  ];
  const details = [];
  for (const [pendingSid, realSid] of Object.entries(executingSessionIds)) {
    const member = membersById.get(realSid);
    if (member && Array.isArray(member.executing) && member.executing.length > 0) continue;
    const tasks = allNodes
      .filter((n) => n.kind === 'task' && n.owner?.memberId === realSid && n.status === 'running')
      .map((n) => `${n.taskCode}(state=${n.state},stateReason=${n.stateReason ?? 'null'})`);
    const label = member ? `${member.name}(${member.agent},cli=${member.cli},state=${member.state})` : `未找到成员(${pendingSid}/${realSid})`;
    details.push(`${label}: ${tasks.length ? tasks.join('、') : '无 running 任务节点'}`);
  }
  return details.join('；');
}

/// 當 /flow 的 executingMembers 多於預期時，列出不在預期名單卻有執行中任務的成員，以及那些任務最近一次嘗試的種類，
/// 便於找出是誰被後端喚醒（例如等待資源的任務被放行時是 resume）。
export function describeExtraExecutingMembers(flowSnap, executingSessionIds) {
  if (!flowSnap || !executingSessionIds) return '';
  const expected = new Set(Object.values(executingSessionIds));
  const allNodes = [
    ...(flowSnap.requirements || []).flatMap((r) => r.nodes || []),
    ...(flowSnap.unowned?.nodes || []),
  ];
  return (flowSnap.members || [])
    .filter((m) => Array.isArray(m.executing) && m.executing.length > 0 && !expected.has(m.memberId))
    .map((m) => {
      const tasks = allNodes
        .filter((n) => n.kind === 'task' && m.executing.includes(n.id))
        .map((n) => {
          const attempt = (n.evidence || []).find((e) => e.kind === 'attempt');
          return `${n.taskCode}(attempt=${attempt?.attemptKind ?? 'null'})`;
        });
      return `${m.name}(${m.agent},cli=${m.cli},state=${m.state}): ${tasks.length ? tasks.join('、') : '无任务节点'}`;
    })
    .join('；');
}

/// steps 情境的 `/flow` 檢查（預期值見 `STEPS_EXPECTED`）：能力值、各需求的下一步、步驟節點、任務階段、依賴的滿足與否與缺漏。
/// `leaderId` 是統筹現在的會話 ID：記錄者跟著成員換會話，live 模式下是喚醒後的真會話。不符時拋錯，列出全部不符的地方。
export function checkStepsFlow(flowSnap, { live = true, leaderId = 'pending:st-lead' } = {}) {
  const problems = [];
  const expect = (ok, msg) => {
    if (!ok) problems.push(msg);
  };
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  const caps = flowSnap?.capabilities || {};
  expect(caps.stages === 'explicit', `capabilities.stages 应为 explicit，实际 ${caps.stages}`);
  expect(caps.explicitDependencies === true, `capabilities.explicitDependencies 应为 true，实际 ${caps.explicitDependencies}`);

  const reqs = new Map((flowSnap?.requirements || []).map((r) => [r.id, r]));
  for (const [rid, next] of Object.entries(STEPS_EXPECTED.next)) {
    const actual = reqs.get(rid)?.next ?? [];
    expect(same(actual, next), `需求 ${rid} 的 next 应为 ${JSON.stringify(next)}，实际 ${JSON.stringify(actual)}`);
  }

  const nodes = [...(flowSnap?.requirements || []).flatMap((r) => r.nodes || []), ...(flowSnap?.unowned?.nodes || [])];
  const stepNodes = new Map(nodes.filter((n) => n.kind === 'step').map((n) => [n.stepId, n]));
  expect(
    same([...stepNodes.keys()].sort(), Object.keys(STEPS_EXPECTED.steps).sort()),
    `步骤节点应为 ${Object.keys(STEPS_EXPECTED.steps).join('、')}，实际 ${[...stepNodes.keys()].join('、')}`,
  );
  for (const [sid, want] of Object.entries(STEPS_EXPECTED.steps)) {
    const node = stepNodes.get(sid);
    if (!node) continue;
    // --no-live 時沒有執行證據：接到執行中、排隊任務的步驟只核對接到哪個任務。
    const fields = ['requirementId', 'stage', 'status', 'stateReason', 'taskCode'];
    if (live || !want.live) fields.push('state');
    for (const field of fields) {
      expect(node[field] === want[field], `步骤 ${sid} 的 ${field} 应为 ${want[field]}，实际 ${node[field]}`);
    }
    expect(node.stageSource === 'explicit', `步骤 ${sid} 的 stageSource 应为 explicit，实际 ${node.stageSource}`);
    expect(node.taskNode === (want.taskCode ? `task:${want.taskCode}` : null), `步骤 ${sid} 的 taskNode 不符：${node.taskNode}`);
    expect(node.createdBy === leaderId, `步骤 ${sid} 的 createdBy 应为统筹 ${leaderId}，实际 ${node.createdBy}`);
    expect(
      (reqs.get(want.requirementId)?.nodes || []).some((n) => n.id === `step:${sid}`),
      `步骤 ${sid} 应在需求 ${want.requirementId} 底下`,
    );
  }

  for (const [key, want] of Object.entries(STEPS_EXPECTED.columns)) {
    const [rid, stage] = key.split('.');
    const column = reqs.get(rid)?.stages?.[stage];
    expect(same(column?.nodes, want.nodes), `需求 ${rid} 的 ${stage} 栏节点应为 ${JSON.stringify(want.nodes)}，实际 ${JSON.stringify(column?.nodes)}`);
    if (live || !want.live) {
      expect(column?.state === want.state, `需求 ${rid} 的 ${stage} 栏应为 ${want.state}，实际 ${column?.state}`);
    }
  }

  const taskNodes = new Map(nodes.filter((n) => n.kind === 'task').map((n) => [n.taskCode, n]));
  for (const [code, want] of Object.entries(STEPS_EXPECTED.taskStages)) {
    const node = taskNodes.get(code);
    expect(
      node?.stage === want.stage && (node?.stageName ?? null) === want.stageName && node?.stageSource === 'explicit',
      `任务 ${code} 的阶段应为 ${want.stage}（原名 ${want.stageName}，explicit），实际 ${node?.stage}（原名 ${node?.stageName}，${node?.stageSource}）`,
    );
  }
  for (const id of STEPS_EXPECTED.stageNotRecorded) {
    const node = taskNodes.get(id.slice('task:'.length));
    expect(
      node?.stage === 'other' && node?.stageSource === 'notRecorded',
      `任务 ${id} 应没有记录阶段（other、notRecorded），实际 ${node?.stage}、${node?.stageSource}`,
    );
  }

  const deps = flowSnap?.dependencies || [];
  expect(
    same(deps.map((d) => d.id), Object.keys(STEPS_EXPECTED.dependencies)),
    `依赖应为 ${Object.keys(STEPS_EXPECTED.dependencies).join('、')}（已移除的 ${STEPS_EXPECTED.removedDependencies.join('、')} 不在快照里），实际 ${deps.map((d) => d.id).join('、')}`,
  );
  for (const [lid, want] of Object.entries(STEPS_EXPECTED.dependencies)) {
    const dep = deps.find((d) => d.id === lid);
    if (!dep) continue;
    const actual = {
      before: dep.before,
      beforeAnchor: dep.beforeAnchor,
      beforeRef: dep.beforeRef,
      after: dep.after,
      afterAnchor: dep.afterAnchor,
      afterRef: dep.afterRef,
      when: dep.when,
      satisfied: dep.satisfied,
      beforeRequirementId: dep.beforeRequirementId,
      afterRequirementId: dep.afterRequirementId,
      createdBy: dep.createdBy,
    };
    const wanted = {
      before: want.before,
      beforeAnchor: 'beforeAnchor' in want ? want.beforeAnchor : want.before,
      beforeRef: want.before,
      after: want.after,
      afterAnchor: 'afterAnchor' in want ? want.afterAnchor : want.after,
      afterRef: want.after,
      when: want.when,
      satisfied: want.satisfied,
      beforeRequirementId: want.beforeRequirementId,
      afterRequirementId: want.afterRequirementId,
      createdBy: leaderId,
    };
    expect(same(actual, wanted), `依赖 ${lid} 应为 ${JSON.stringify(wanted)}，实际 ${JSON.stringify(actual)}`);
  }
  // 畫的節點一定畫得出來：在某一欄、unowned 裡，或是快照裡的需求。
  const drawn = new Set([
    ...(flowSnap?.requirements || []).flatMap((r) => Object.values(r.stages || {}).flatMap((c) => c?.nodes || [])),
    ...(flowSnap?.unowned?.nodes || []).map((n) => n.id),
    ...(flowSnap?.requirements || []).map((r) => `requirement:${r.id}`),
    ...(flowSnap?.ended?.requirements || []).map((r) => `requirement:${r.id}`),
  ]);
  for (const dep of deps) {
    for (const anchor of [dep.beforeAnchor, dep.afterAnchor]) {
      expect(anchor === null || drawn.has(anchor), `依赖 ${dep.id} 画的节点 ${anchor} 不在任何一栏、unowned 或需求里`);
    }
  }
  const s3 = deps.filter((d) => d.afterRef === 'step:S3').map((d) => d.satisfied);
  expect(same(s3, [true, false]), `S3 的两笔依赖应只满足一笔，实际 ${JSON.stringify(s3)}`);

  const gaps = flowSnap?.gaps || [];
  expect(
    same(gaps.map((g) => g.code), STEPS_EXPECTED.gapCodes),
    `gaps 应为 ${STEPS_EXPECTED.gapCodes.join('、')}，实际 ${gaps.map((g) => g.code).join('、')}`,
  );
  const stageGap = gaps.find((g) => g.code === 'stageNotRecorded');
  expect(
    stageGap?.count === STEPS_EXPECTED.stageNotRecorded.length && same([...(stageGap?.nodes || [])].sort(), STEPS_EXPECTED.stageNotRecorded),
    `stageNotRecorded 应为 ${STEPS_EXPECTED.stageNotRecorded.join('、')}，实际 ${JSON.stringify(stageGap)}`,
  );
  const refGap = gaps.find((g) => g.code === 'unknownReference');
  expect(
    refGap?.count === STEPS_EXPECTED.unknownReferences.length && same(refGap?.refs, STEPS_EXPECTED.unknownReferences),
    `unknownReference 应为 ${JSON.stringify(STEPS_EXPECTED.unknownReferences)}，实际 ${JSON.stringify(refGap)}`,
  );

  if (problems.length > 0) {
    throw new Error(`steps 情境的 /flow 不符（${problems.length} 处）：${problems.join('；')}`);
  }
  return {
    stages: caps.stages,
    explicitDependencies: caps.explicitDependencies,
    next: Object.fromEntries([...reqs].map(([rid, r]) => [rid, r.next ?? []])),
    steps: Object.fromEntries([...stepNodes].map(([sid, n]) => [sid, n.state])),
    dependencies: Object.fromEntries(deps.map((d) => [d.id, d.satisfied])),
    gaps: Object.fromEntries(gaps.map((g) => [g.code, g.count])),
  };
}

export async function verifyScenario({ server, app, scenario = 'prototype', live = true, saveFlowDir = null } = {}) {
  const { backend, seeded, live: liveState } = await startSeededBackend({ server, app, scenario, live });
  try {
    const info = await backend.api('GET', '/info');
    const teamsList = await backend.api('GET', '/teams');
    const teams = Array.isArray(teamsList) ? teamsList : teamsList.teams || [];
    const listed = teams.find((item) => item.id === seeded.teamId);
    if (!listed) throw new Error(`GET /api/v1/teams 找不到刚灌入的团队 ${seeded.teamId}`);

    const detail = await backend.api('GET', `/teams/${encodeURIComponent(seeded.teamId)}`);
    const detailTeam = detail.team ?? detail;
    if (detailTeam.id !== seeded.teamId) {
      throw new Error(`GET /api/v1/teams/${seeded.teamId} 返回的团队 ID 不符：${detailTeam.id}`);
    }
    const detailTasks = detail.tasks ?? [];
    const detailReqs = detail.requirements ?? [];
    const detailBatches = detail.batches ?? [];
    if (detailTasks.length !== seeded.counts.tasks) {
      throw new Error(`任务数不符：实际 ${detailTasks.length}，预期 ${seeded.counts.tasks}`);
    }
    if (detailReqs.length !== seeded.counts.requirements) {
      throw new Error(`需求数不符：实际 ${detailReqs.length}，预期 ${seeded.counts.requirements}`);
    }
    if (detailBatches.length !== seeded.counts.batches) {
      throw new Error(`批次数不符：实际 ${detailBatches.length}，预期 ${seeded.counts.batches}`);
    }

    const dashboard = await backend.api('GET', `/teams/${encodeURIComponent(seeded.teamId)}/dashboard`);
    const verifyResp = await backend.api('GET', `/teams/${encodeURIComponent(seeded.teamId)}/verify`);
    const verifyJobs = Array.isArray(verifyResp) ? verifyResp : verifyResp.jobs || [];
    if (verifyJobs.length !== seeded.counts.verifies) {
      throw new Error(`验证记录数不符：实际 ${verifyJobs.length}，预期 ${seeded.counts.verifies}`);
    }

    let flowStatus = null;
    if (info?.capabilities?.teamFlow) {
      const flowSnap = await backend.api('GET', `/teams/${encodeURIComponent(seeded.teamId)}/flow`);
      const summary = flowSnap?.summary;
      if (!summary || typeof summary !== 'object') {
        throw new Error(`GET /api/v1/teams/${seeded.teamId}/flow 缺少 summary 字段`);
      }
      if (flowSnap.complete !== true) {
        throw new Error(`/flow 快照不完整（complete=${flowSnap.complete}，gaps=${JSON.stringify(flowSnap.gaps)}）`);
      }
      if (summary.openRequirements !== seeded.counts.openRequirements) {
        throw new Error(`/flow summary.openRequirements 不符：实际 ${summary.openRequirements}，预期 ${seeded.counts.openRequirements}`);
      }
      if (summary.unownedTasks !== seeded.counts.unownedTasks) {
        throw new Error(`/flow summary.unownedTasks 不符：实际 ${summary.unownedTasks}，预期 ${seeded.counts.unownedTasks}`);
      }
      if (live) {
        const expectedExec = seeded.livePlan.executingMembers.length;
        if (summary.executingMembers !== expectedExec) {
          const detailMsg = describeMissingExecutingMembers(flowSnap, liveState?.executingSessionIds);
          const extraMsg = describeExtraExecutingMembers(flowSnap, liveState?.executingSessionIds);
          throw new Error(
            `/flow summary.executingMembers 不符：实际 ${summary.executingMembers}，预期 ${expectedExec}` +
              (detailMsg ? `；缺少成员：${detailMsg}` : '') +
              (extraMsg ? `；多出成员：${extraMsg}` : ''),
          );
        }
        if (summary.userPending?.items !== 1 || summary.userPending?.unknownTargets !== 1) {
          throw new Error(`/flow summary.userPending 不符：实际 ${JSON.stringify(summary.userPending)}`);
        }
        if (scenario === 'prototype' || scenario === 'steps' || scenario === 'delivery') {
          // steps、delivery 照原型的需求、成員與執行情形，摘要相同。
          const label = scenario === 'prototype' ? '原型' : scenario;
          if (summary.queuedMembers !== 1) {
            throw new Error(`${label} /flow summary.queuedMembers 不符：实际 ${summary.queuedMembers}，预期 1`);
          }
          if (summary.userPending?.targets !== 0) {
            throw new Error(`${label} /flow summary.userPending.targets 不符：实际 ${summary.userPending?.targets}，预期 0`);
          }
          if (summary.failures !== 1) {
            throw new Error(`${label} /flow summary.failures 不符：实际 ${summary.failures}，预期 1`);
          }
          if (flowSnap.requirements?.[0]?.id !== 'R4') {
            throw new Error(`${label} /flow 首位需求应为验证失败的 R4，实际 ${flowSnap.requirements?.[0]?.id}`);
          }
        } else if (scenario === 'stress') {
          if (!(summary.failures >= 1)) {
            throw new Error(`stress /flow summary.failures 应至少为 1，实际 ${summary.failures}`);
          }
        }
      } else if (summary.executingMembers !== 0) {
        throw new Error(`--no-live 模式下 /flow summary.executingMembers 应为 0，实际 ${summary.executingMembers}`);
      }
      const plan =
        scenario === 'steps'
          ? checkStepsFlow(flowSnap, { live, leaderId: live ? liveState?.leaderId : seeded.livePlan.leaderSessionId })
          : scenario === 'delivery'
            ? checkDeliveryFlow(flowSnap)
            : null;
      if (saveFlowDir) {
        fs.mkdirSync(saveFlowDir, { recursive: true });
        fs.writeFileSync(path.join(saveFlowDir, `${scenario}.json`), `${JSON.stringify(flowSnap, null, 2)}\n`);
      }
      flowStatus = {
        supported: true,
        complete: flowSnap.complete,
        topRequirement: flowSnap.requirements?.[0]?.id ?? null,
        summary,
        ...(plan ? { plan } : {}),
      };
    } else {
      flowStatus = { supported: false };
    }

    let liveReport = null;
    if (live && liveState) {
      const allSessions = await backend.sessions();
      const byId = new Map(allSessions.map((s) => [s.id, s]));
      const busyCount = Object.values(liveState.executingSessionIds).filter((sid) => byId.get(sid)?.cli?.state === 'busy').length;
      if (busyCount !== seeded.livePlan.executingMembers.length) {
        throw new Error(`忙碌成员数不符：实际 ${busyCount}，预期 ${seeded.livePlan.executingMembers.length}`);
      }
      const leaderSnap = byId.get(liveState.leaderId);
      if (leaderSnap?.cli?.state !== 'waiting' || leaderSnap?.approval?.tool !== 'AskUserQuestion') {
        throw new Error(`统筹未处于 AskUserQuestion 等待状态：${JSON.stringify(leaderSnap?.cli)} / ${JSON.stringify(leaderSnap?.approval)}`);
      }
      const detailEvents = detail.events ?? [];
      const openApprovalEvent = detailEvents.find(
        (ev) => ev.kind === 'approval' && ev.payload?.approvalId === liveState.approvalId && ev.payload?.resolved === false,
      );
      if (!openApprovalEvent) {
        throw new Error(`team_events 中未找到统筹开放的提问卡事件（approvalId=${liveState.approvalId}）`);
      }
      liveReport = {
        busyMembers: busyCount,
        leaderId: liveState.leaderId,
        approvalId: liveState.approvalId,
        question: liveState.approval.questions?.[0]?.question ?? null,
        options: (liveState.approval.questions?.[0]?.options ?? []).map((o) => o.label),
      };
    }

    return {
      scenario,
      teamId: seeded.teamId,
      counts: seeded.counts,
      dashboardRange: dashboard?.range ?? null,
      verifyJobs: verifyJobs.length,
      flowStatus,
      live: liveReport,
    };
  } finally {
    await backend.stop();
    const left = backend.leftovers();
    backend.cleanup();
    if (left.length > 0) {
      throw new Error(`收尾后仍残留进程：${left.join('；')}`);
    }
  }
}

// ---- CLI 入口 ----

function parseFlags(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const token = argv[i];
    if (!token.startsWith('--')) continue;
    const key = token.slice(2);
    const next = argv[i + 1];
    if (!next || next.startsWith('--')) {
      out[key] = true;
    } else {
      out[key] = next;
      i++;
    }
  }
  return out;
}

async function main() {
  const [sub, ...rest] = process.argv.slice(2);
  const flags = parseFlags(rest);
  if (sub === 'seed') {
    const result = await seedDataDir({
      dataDir: flags['data-dir'],
      scenario: flags.scenario || 'prototype',
      server: flags.server || path.join(REPO, 'server/target/debug/tap-code-server'),
      projectDir: flags['project-dir'],
    });
    console.log(JSON.stringify(result, null, 2));
    return;
  }
  if (sub === 'verify') {
    const server = flags.server || path.join(REPO, 'server/target/debug/tap-code-server');
    const app = flags.app;
    const live = !flags['no-live'];
    const target = flags.scenario || 'all';
    const list = target === 'all' ? SCENARIOS : [target];
    const saveFlowDir = typeof flags['save-flow'] === 'string' ? path.resolve(flags['save-flow']) : null;
    const results = [];
    for (const sc of list) {
      results.push(await verifyScenario({ server, app, scenario: sc, live, saveFlowDir }));
    }
    console.log(JSON.stringify({ ok: true, results }, null, 2));
    return;
  }
  console.error(
    '用法：\n' +
      '  node scripts/preview/flow-seed.mjs seed --data-dir <临时目录> [--scenario prototype|stress|steps|delivery] [--server <执行档>] [--project-dir <目录>]\n' +
      '  node scripts/preview/flow-seed.mjs verify --server <执行档> [--app <网页目录>] [--scenario prototype|stress|steps|delivery|all] [--no-live] [--save-flow <目录>]',
  );
  process.exit(2);
}

const isDirectRun = process.argv[1] && path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));
if (isDirectRun) {
  main().catch((err) => {
    console.error(`flow-seed 失败：${err.message}`);
    process.exit(1);
  });
}
