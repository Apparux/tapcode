// scripts/preview/flow-seed.mjs 的單元與安全測試（不觸碰正式目錄、只用暫存目錄）。
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  applySessionBindings,
  assertDataDirNotInUse,
  assertSafeTempDataDir,
  buildDeliveryScenario,
  buildPrototypeScenario,
  buildStepsScenario,
  buildStressScenario,
  checkDeliveryFlow,
  checkStepsFlow,
  DELIVERY_EXPECTED,
  describeExtraExecutingMembers,
  describeMissingExecutingMembers,
  replayPlanCommands,
  SCENARIOS,
  STAGE_ORDER,
  STEPS_EXPECTED,
} from './flow-seed.mjs';

const STEPS_FIXTURE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../app/test/fixtures/flow/steps.json');
const DELIVERY_FIXTURE = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../app/test/fixtures/flow/delivery.json');

test('assertSafeTempDataDir 拒絕正式資料目錄、家目錄與暫存根目錄本身', () => {
  const fakeEnv = {
    HOME: '/home/tester',
    XDG_DATA_HOME: '/home/tester/.local/share',
    TAP_CODE_DATA_DIR: '/var/tmp/caller-live-session-data',
  };
  const rejected = [
    '',
    '   ',
    '/var/lib/tap-code',
    '/var/lib/tap-code/data',
    '/var/lib/tap-code-prod',
    '/etc/tap-code',
    '/root/demo',
    '/home/tester/.local/share/tap-code/data',
    '/var/tmp/caller-live-session-data',
    '/var/tmp/caller-live-session-data/sub',
    '/tmp',
    '/var/tmp',
    '/srv/projects/demo',
    process.cwd(),
  ];
  for (const dir of rejected) {
    assert.throws(
      () => assertSafeTempDataDir(dir, { env: fakeEnv }),
      /拒绝灌入/,
      `應該拒絕路徑：${dir}`,
    );
  }
});

test('assertSafeTempDataDir 拒絕指向正式目錄的符號連結，放行暫存子目錄', () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'flow-seed-guard-'));
  try {
    const okDir = path.join(base, 'data');
    const resolved = assertSafeTempDataDir(okDir, { env: {} });
    assert.ok(resolved.endsWith('/data'));

    const link = path.join(base, 'sneaky-link');
    fs.symlinkSync('/var/lib/tap-code', link);
    assert.throws(() => assertSafeTempDataDir(link, { env: {} }), /拒绝灌入/);
    assert.throws(() => assertSafeTempDataDir(path.join(link, 'nested'), { env: {} }), /拒绝灌入/);
  } finally {
    fs.rmSync(base, { recursive: true, force: true });
  }
});

test('assertDataDirNotInUse 偵測活躍的 hooks.sock 與 holders/*.sock，放行閒置或殘留的死 socket', async () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'flow-seed-lock-'));
  try {
    const hooksSock = path.join(base, 'hooks.sock');
    const server = net.createServer();
    await new Promise((resolve) => server.listen(hooksSock, resolve));
    try {
      await assert.rejects(() => assertDataDirNotInUse(base), /后端正在使用该数据目录/);
    } finally {
      await new Promise((resolve) => server.close(resolve));
    }

    // 關閉後留下死 socket 檔（沒有程序監聽），應該放行
    fs.writeFileSync(hooksSock, '');
    await assertDataDirNotInUse(base);
    fs.rmSync(hooksSock, { force: true });

    // 活躍的保管程序 socket 也必須拒絕
    const holdersDir = path.join(base, 'holders');
    fs.mkdirSync(holdersDir, { recursive: true });
    const holderSock = path.join(holdersDir, 'sess-1.sock');
    const holderSrv = net.createServer();
    await new Promise((resolve) => holderSrv.listen(holderSock, resolve));
    try {
      await assert.rejects(() => assertDataDirNotInUse(base), /保管程序正在使用该数据目录/);
    } finally {
      await new Promise((resolve) => holderSrv.close(resolve));
    }
  } finally {
    fs.rmSync(base, { recursive: true, force: true });
  }
});

test('prototype 情境覆蓋原型的 4 項需求、3 執行 1 排隊、返工、失敗驗證、未歸屬與已取消', () => {
  const data = buildPrototypeScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const openReqs = data.requirements.filter((r) => r.status === 'open');
  const cancelledReqs = data.requirements.filter((r) => r.status === 'cancelled');
  assert.equal(openReqs.length, 4);
  assert.equal(cancelledReqs.length, 1);

  // 3 位執行中成員（小林、阿泽、小禾）各有完整的執行中資料庫證據，且使用 pending: 前綴
  assert.equal(data.livePlan.executingMembers.length, 3);
  assert.ok(data.members.every((m) => m.sessionId.startsWith('pending:')));
  for (const sid of data.livePlan.executingMembers) {
    const runningTask = data.tasks.find((t) => t.assigneeSessionId === sid && t.status === 'running');
    assert.ok(runningTask, `成員 ${sid} 應有 running 任務`);
    const att = data.attempts.find((a) => a.taskId === runningTask.id && a.writeState === 'written' && a.confirmedAt != null);
    assert.ok(att, `任務 ${runningTask.code} 應有已確認寫入的 attempt`);
    const work = data.watchdogWork.find((w) => w.attemptId === att.id && w.turnOpen === 1 && w.concludedAt === null);
    assert.ok(work, `任務 ${runningTask.code} 應有開啟中的 team_watchdog_work`);
  }

  // 1 位排隊成員（阿宁 / T48）
  const queued = data.tasks.filter((t) => t.status === 'pending' && t.queueId);
  assert.equal(queued.length, 1);
  assert.equal(queued[0].code, 'T48');

  // R1 部分審查：T40 pass、T41 未審
  const r1Tasks = data.tasks.filter((t) => t.requirementId === 'R1');
  assert.equal(r1Tasks.length, 2);
  assert.ok(data.reviews.some((rv) => rv.taskId === 't-40' && rv.verdict === 'pass'));
  assert.ok(!data.reviews.some((rv) => rv.taskId === 't-41'));

  // R3 返工與重試：T46 有 retry 與 rework 審查，T47 rework_of='T46'
  assert.ok(data.attempts.some((a) => a.taskId === 't-46' && a.kind === 'retry'));
  assert.ok(data.reviews.some((rv) => rv.taskId === 't-46' && rv.verdict === 'rework'));
  assert.equal(data.tasks.find((t) => t.code === 'T47')?.reworkOf, 'T46');

  // R4 整合驗證失敗：B6 integratingAt < vj-42 requestedAt
  const b6 = data.batches.find((b) => b.id === 'B6');
  const vj42 = data.verifies.find((v) => v.id === 'vj-42');
  assert.equal(b6?.status, 'integrating');
  assert.equal(vj42?.status, 'failed');
  assert.ok(vj42.data.requestedAt > b6.integratingAt);
  assert.ok(vj42.data.failedTests.length >= 2);

  // 未歸屬任務與統筹提問卡
  assert.equal(data.tasks.filter((t) => !t.requirementId).length, 1);
  assert.ok(data.livePlan.questionCard.options.length >= 2);
});

test('stress 情境包含 20 個開放需求、200 個任務、多輪返工、跨需求成員與開放看守事故', () => {
  const data = buildStressScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  assert.equal(data.requirements.filter((r) => r.status === 'open').length, 20);
  assert.equal(data.tasks.length, 200);

  const taskByCode = new Map(data.tasks.map((t) => [t.code, t]));
  const depthOf = (task) => {
    let depth = 1;
    let cur = task;
    while (cur?.reworkOf) {
      cur = taskByCode.get(cur.reworkOf);
      depth++;
    }
    return depth;
  };
  const maxDepth = Math.max(...data.tasks.map(depthOf));
  assert.ok(maxDepth >= 3, `應含至少 3 輪返工鏈，實際 ${maxDepth}`);

  // 成員跨需求
  const reqsByMember = new Map();
  for (const t of data.tasks) {
    if (!t.requirementId) continue;
    if (!reqsByMember.has(t.assigneeSessionId)) reqsByMember.set(t.assigneeSessionId, new Set());
    reqsByMember.get(t.assigneeSessionId).add(t.requirementId);
  }
  const crossReqMembers = [...reqsByMember.values()].filter((set) => set.size > 1).length;
  assert.ok(crossReqMembers >= 8, `應有多位成員跨需求，實際 ${crossReqMembers}`);

  // 狀態多樣性：done / running / pending(queue) / pending(waitReason) / blocked / cancelled / unowned
  assert.ok(data.tasks.some((t) => t.status === 'blocked'));
  assert.ok(data.tasks.some((t) => t.status === 'pending' && t.waitReason));
  assert.ok(data.tasks.some((t) => t.status === 'pending' && t.queueId && !t.waitReason));
  assert.ok(data.tasks.some((t) => t.status === 'cancelled'));
  assert.ok(data.tasks.some((t) => !t.requirementId));

  // 開放看守事故的 sessionId 與 attemptId 須與任務一致（不跟會喚醒的執行成員重疊）
  const liveSet = new Set(data.livePlan.executingMembers);
  const openIncs = data.watchdogIncidents.filter((inc) => inc.resolvedAt === null);
  assert.ok(openIncs.length >= 3);
  for (const inc of openIncs) {
    const task = data.tasks.find((t) => t.id === inc.taskId);
    assert.ok(task);
    assert.equal(inc.data.sessionId, task.assigneeSessionId);
    assert.ok(!liveSet.has(inc.data.sessionId), '開放看守事故不應落在會被喚醒換 sessionId 的成員上');
  }
});

test('applySessionBindings 僅改綁指定執行成員的會話與 conversationId，保留其餘成員與未歸屬任務', () => {
  const raw = buildPrototypeScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const bindings = {
    'pending:lin': { sessionId: 'real-lin', conversationId: 'conv-lin' },
    'pending:ze': { sessionId: 'real-ze', conversationId: 'conv-ze' },
    'pending:he': { sessionId: 'real-he', conversationId: 'conv-he' },
  };
  const bound = applySessionBindings(raw, bindings);

  assert.deepEqual(bound.livePlan.executingMembers, ['real-lin', 'real-ze', 'real-he']);
  assert.deepEqual(
    bound.livePlan.executingBindings.map((b) => [b.pendingSessionId, b.sessionId, b.conversationId]),
    [
      ['pending:lin', 'real-lin', 'conv-lin'],
      ['pending:ze', 'real-ze', 'conv-ze'],
      ['pending:he', 'real-he', 'conv-he'],
    ],
  );
  // 執行成員與其任務／嘗試／事件改綁到真會話並帶上 conversationId
  for (const [pendingSid, realSid, convId, taskCode] of [
    ['pending:lin', 'real-lin', 'conv-lin', 'T41'],
    ['pending:ze', 'real-ze', 'conv-ze', 'T44'],
    ['pending:he', 'real-he', 'conv-he', 'T47'],
  ]) {
    assert.ok(bound.members.some((m) => m.sessionId === realSid));
    assert.ok(!bound.members.some((m) => m.sessionId === pendingSid));
    const task = bound.tasks.find((t) => t.code === taskCode);
    assert.equal(task?.assigneeSessionId, realSid);
    const att = bound.attempts.find((a) => a.taskId === task.id && a.writeState === 'written');
    assert.equal(att?.sessionId, realSid);
    assert.equal(att?.conversationId, convId);
  }
  // 統籌、排隊成員與未歸屬任務維持原 pending: 席位且不填 conversationId
  assert.equal(bound.livePlan.leaderSessionId, 'pending:lead');
  assert.equal(bound.tasks.find((t) => t.code === 'T48')?.assigneeSessionId, 'pending:ning');
  assert.equal(bound.attempts.find((a) => a.taskId === 't-48')?.conversationId, null);
  assert.equal(bound.tasks.find((t) => t.code === 'T12')?.assigneeSessionId, 'pending:qiao');
  assert.equal(bound.attempts.find((a) => a.taskId === 't-12')?.conversationId, null);
});

test('describeMissingExecutingMembers 列出少掉的執行成員與其任務節點的 stateReason', () => {
  const flowSnap = {
    members: [
      { memberId: 's-lin', name: '小林', agent: 'codex', cli: 'busy', state: 'executing', executing: ['task:T41'] },
      { memberId: 's-ze', name: '阿泽', agent: 'claude', cli: 'busy', state: 'busy', executing: [] },
    ],
    requirements: [
      {
        id: 'R1',
        nodes: [
          { kind: 'task', taskCode: 'T41', status: 'running', state: 'running', stateReason: null, owner: { memberId: 's-lin' } },
        ],
      },
      {
        id: 'R2',
        nodes: [
          { kind: 'task', taskCode: 'T44', status: 'running', state: 'assigned', stateReason: 'concluded', owner: { memberId: 's-ze' } },
        ],
      },
    ],
    unowned: { nodes: [] },
  };
  const msg = describeMissingExecutingMembers(flowSnap, { 'pending:lin': 's-lin', 'pending:ze': 's-ze' });
  assert.match(msg, /阿泽\(claude,cli=busy,state=busy\)/);
  assert.match(msg, /T44\(state=assigned,stateReason=concluded\)/);
  assert.doesNotMatch(msg, /小林/);
});

test('describeExtraExecutingMembers 列出不在預期名單卻在執行的成員與嘗試種類', () => {
  const flowSnap = {
    members: [
      { memberId: 's-lin', name: '小林', agent: 'codex', cli: 'busy', state: 'executing', executing: ['task:T06'] },
      { memberId: 's-qiao', name: '小乔', agent: 'codex', cli: 'busy', state: 'executing', executing: ['task:T17'] },
      { memberId: 's-ning', name: '阿宁', agent: 'claude', cli: 'stopped', state: 'standby', executing: [] },
    ],
    requirements: [
      {
        id: 'R1',
        nodes: [{ id: 'task:T06', kind: 'task', taskCode: 'T06', evidence: [{ kind: 'attempt', attemptKind: 'assign' }] }],
      },
      {
        id: 'R2',
        nodes: [
          {
            id: 'task:T17',
            kind: 'task',
            taskCode: 'T17',
            evidence: [{ kind: 'attempt', attemptKind: 'resume' }, { kind: 'cli', cli: 'busy', turnTask: true }],
          },
        ],
      },
    ],
    unowned: { nodes: [] },
  };
  const msg = describeExtraExecutingMembers(flowSnap, { 'pending:lin': 's-lin' });
  assert.equal(msg, '小乔(codex,cli=busy,state=executing): T17(attempt=resume)');
  assert.equal(describeExtraExecutingMembers(flowSnap, { 'pending:lin': 's-lin', 'pending:qiao': 's-qiao' }), '');
});

test('stress 情境的等待資源任務不會被後端在驗證途中放行：喚醒門檻定在最大值', () => {
  const data = buildStressScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const limits = data.settings.find((item) => item.key === 'member_limits.v1');
  assert.ok(limits, '應寫入成員上限設定');
  assert.equal(JSON.parse(limits.value).wakeMinAvailable, 1024 * 1024 ** 3);
  const waiting = data.tasks.filter((t) => t.waitReason);
  assert.ok(waiting.length > 0);
  assert.ok(waiting.every((t) => !data.livePlan.executingMembers.includes(t.assigneeSessionId)));
});

test('steps 情境照原型的需求與成員，記下五種階段、四種步驟狀態與各種依賴', () => {
  assert.deepEqual(SCENARIOS, ['prototype', 'stress', 'steps', 'delivery']);
  const proto = buildPrototypeScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const data = buildStepsScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  assert.equal(data.scenario, 'steps');
  assert.equal(data.team.id, 'team-flow-steps');
  const reqView = (list) => list.map((r) => [r.id, r.title, r.status]);
  assert.deepEqual(reqView(data.requirements), reqView(proto.requirements));
  const memberView = (list) => list.map((m) => [m.displayName, m.role, m.agent]);
  assert.deepEqual(memberView(data.members), memberView(proto.members));
  assert.ok(data.members.every((m) => m.sessionId.startsWith('pending:st-')));

  // 任務、審查、嘗試、驗證與看守事故的主鍵是全域的：與原型不重疊，同一個暫存目錄也能同時灌。
  for (const key of ['tasks', 'reviews', 'attempts', 'verifies', 'watchdogIncidents']) {
    const protoIds = new Set(proto[key].map((row) => row.id));
    assert.ok(data[key].every((row) => !protoIds.has(row.id)), `${key} 的 ID 不应与原型重叠`);
  }
  const taskIds = new Set(data.tasks.map((t) => t.id));
  assert.ok(data.reviews.every((rv) => taskIds.has(rv.taskId)));
  assert.ok(data.attempts.every((att) => taskIds.has(att.taskId)));
  assert.ok(data.events.every((ev) => ev.taskId === null || taskIds.has(ev.taskId)));

  // 任務階段：方案到交付都有，有原名，開放需求裡也留一個沒記的。
  const recorded = data.tasks.filter((t) => t.stage);
  assert.deepEqual([...new Set(recorded.map((t) => t.stage))].sort(), ['deliver', 'develop', 'plan', 'review', 'verify']);
  assert.ok(recorded.every((t) => STAGE_ORDER.includes(t.stage)));
  assert.ok(recorded.some((t) => t.stageName === '复现'));
  assert.ok(data.tasks.some((t) => t.requirementId === 'R4' && !t.stage));
  assert.deepEqual(
    Object.fromEntries(recorded.map((t) => [t.code, { stage: t.stage, stageName: t.stageName }])),
    STEPS_EXPECTED.taskStages,
  );

  // 步驟：四種記錄的狀態都有，有接到任務的；與 verify 的預期一致。
  assert.deepEqual([...new Set(data.flowSteps.map((st) => st.state))].sort(), ['cancelled', 'done', 'planned', 'skipped']);
  assert.ok(data.flowSteps.some((st) => st.taskCode));
  assert.deepEqual(
    data.flowSteps.map((st) => [st.id, st.requirementId, st.stage, st.state, st.taskCode]),
    Object.entries(STEPS_EXPECTED.steps).map(([id, want]) => [id, want.requirementId, want.stage, want.status, want.taskCode]),
  );
  assert.ok(data.flowSteps.every((st) => st.createdBy === 'pending:st-lead'));

  // 依賴：同需求、跨需求（需求層級）、一個步驟等兩筆、已移除、之後的核心才會寫的共同等待。
  const deps = new Map(data.dependencies.map((d) => [d.id, d]));
  assert.equal(deps.get('L7').beforeRef, 'requirement:R2');
  assert.equal(deps.get('L7').afterRef, 'requirement:R3');
  assert.equal(data.dependencies.filter((d) => d.afterRef === 'step:S3').length, 2);
  assert.deepEqual(STEPS_EXPECTED.removedDependencies, ['L8']);
  assert.ok(deps.get('L8').removedAt > deps.get('L8').createdAt);
  const future = data.dependencies.filter((d) => d.future);
  assert.deepEqual(future.map((d) => [d.id, d.beforeRef, d.when]), [['L9', 'wait:D1', 'decided']]);
  assert.ok(data.dependencies.every((d) => d.future || d.when !== 'decided'));
  for (const [id, want] of Object.entries(STEPS_EXPECTED.dependencies)) {
    if (want.before) assert.equal(deps.get(id).beforeRef, want.before);
    assert.equal(deps.get(id).afterRef, want.after);
    assert.equal(deps.get(id).when, want.when);
  }
  assert.equal(data.livePlan.leaderSessionId, 'pending:st-lead');
  assert.equal(data.livePlan.executingMembers.length, 3);
});

test('replayPlanCommands 照內核的寫入檢查，拒絕內核不會產生的記錄', () => {
  const requirements = [
    { id: 'R1', status: 'open' },
    { id: 'R2', status: 'open' },
    { id: 'R5', status: 'cancelled' },
  ];
  const tasks = [
    { code: 'T1', requirementId: 'R1', status: 'done', reworkOf: null },
    { code: 'T2', requirementId: 'R1', status: 'running', reworkOf: 'T1' },
    { code: 'T3', requirementId: 'R2', status: 'running', reworkOf: null },
  ];
  const run = (ops) => replayPlanCommands({ leaderSessionId: 'lead', requirements, tasks, ops });
  const ok = run([
    { op: 'assign', at: 1, task: 'T1', stage: 'develop', stageName: '接口' },
    { op: 'stepAdd', at: 2, requirement: 'r1', stage: 'verify', name: '安装测试' },
    { op: 'stepSkip', at: 3, requirement: 'R1', stage: 'review' },
    { op: 'assign', at: 4, task: 'T2', reworkOf: 'T1' },
    { op: 'dependAdd', at: 5, before: 'T1', after: 'S1' },
    { op: 'dependRemove', at: 6, id: 'L1' },
    { op: 'dependAdd', at: 7, before: 'task:T2', after: 'step:S1', when: 'passed' },
  ]);
  // 返工沒給階段時沿用上一輪的階段與原名；已移除的依賴仍佔編號。
  assert.deepEqual(ok.taskStages.get('T2'), { stage: 'develop', stageName: '接口' });
  assert.deepEqual(ok.steps.map((st) => [st.id, st.requirementId, st.state, st.name]), [
    ['S1', 'R1', 'planned', '安装测试'],
    ['S2', 'R1', 'skipped', null],
  ]);
  assert.deepEqual(ok.dependencies.map((d) => [d.id, d.removedAt, d.removedBy]), [
    ['L1', 6, 'lead'],
    ['L2', null, null],
  ]);

  const base = [
    { op: 'stepAdd', at: 1, requirement: 'R1', stage: 'verify', name: '安装测试' },
    { op: 'stepSkip', at: 2, requirement: 'R1', stage: 'review' },
    { op: 'dependAdd', at: 3, before: 'T1', after: 'T3' },
  ];
  const rejects = [
    [{ op: 'stepAdd', at: 9, requirement: 'R5', stage: 'plan', name: '补记' }, /需求 R5 已结束/],
    [{ op: 'stepAdd', at: 9, requirement: 'R9', stage: 'plan', name: '补记' }, /找不到需求 R9/],
    [{ op: 'stepAdd', at: 9, requirement: 'R1', stage: 'plan' }, /请指定步骤名称/],
    [{ op: 'stepAdd', at: 9, requirement: 'R1', stage: 'verify', name: '安装测试' }, /与 S1 重复/],
    [{ op: 'stepAdd', at: 9, requirement: 'R1', stage: 'testing', name: '补记' }, /未知的阶段/],
    [{ op: 'stepAdd', at: 9, requirement: 'R1', stage: 'plan', name: '长'.repeat(81) }, /最多 80 字/],
    [{ op: 'stepSet', at: 9, id: 'S1', state: 'paused' }, /步骤状态只能是/],
    [{ op: 'stepSet', at: 9, id: 'S1', task: 'T3' }, /属于需求 R2/],
    [{ op: 'stepSet', at: 9, id: 'S1' }, /请至少指定/],
    [{ op: 'assign', at: 9, task: 'T2', reworkOf: 'T1', step: 'S2' }, /已标为不适用/],
    [{ op: 'assign', at: 9, task: 'T3', step: 'S1' }, /属于需求 R1/],
    [{ op: 'assign', at: 9, task: 'T2', reworkOf: 'T1', step: 'S1', stage: 'plan' }, /与 --stage 不同/],
    [{ op: 'assign', at: 9, task: 'T3', stageName: '调研' }, /需要配合 --stage/],
    [{ op: 'assign', at: 9, task: 'T2', step: 'S1' }, /返工来源不符/],
    [{ op: 'dependAdd', at: 9, before: 'T1', after: 'S1', when: 'decided' }, /decided 用于共同等待/],
    [{ op: 'dependAdd', at: 9, before: 'wait:D1', after: 'S1' }, /还没有共同等待记录/],
    [{ op: 'dependAdd', at: 9, before: 'T9', after: 'S1' }, /找不到任务 T9/],
    [{ op: 'dependAdd', at: 9, before: 'X1', after: 'S1' }, /无法识别的引用/],
    [{ op: 'dependAdd', at: 9, before: 'T1', after: 'task:T1' }, /不能相同/],
    [{ op: 'dependAdd', at: 9, before: 'T1', after: 'T3', when: 'passed' }, /已有依赖 L1/],
    [{ op: 'dependAdd', at: 9, before: 'T3', after: 'T1' }, /依赖环/],
    // 等自己的工作：返工任務等原任務、任務與步驟等自己所屬的需求。
    [{ op: 'dependAdd', at: 9, before: 'T1', after: 'T2' }, /依赖环/],
    [{ op: 'dependAdd', at: 9, before: 'R1', after: 'T1' }, /依赖环/],
    [{ op: 'dependAdd', at: 9, before: 'R1', after: 'S1' }, /依赖环/],
    [{ op: 'dependRemove', at: 9, id: 'L5' }, /找不到依赖 L5/],
    [{ op: 'futureDependency', at: 9, before: 'T1', after: 'S1', when: 'decided' }, /只有共同等待/],
    [{ op: 'futureDependency', at: 9, before: 'wait:D1', after: 'S1', when: 'done' }, /只有共同等待/],
    [{ op: 'stepAdd', at: 0, requirement: 'R1', stage: 'plan', name: '补记' }, /按顺序递增/],
  ];
  for (const [op, pattern] of rejects) {
    assert.throws(() => run([...base, op]), pattern, `应拒绝：${JSON.stringify(op)}`);
  }
  // 成環要沿著多筆依賴找：T1 → T3 → S1 之後不能再加 S1 → T1。
  assert.throws(
    () => run([...base, { op: 'dependAdd', at: 9, before: 'T3', after: 'S1' }, { op: 'dependAdd', at: 10, before: 'S1', after: 'T1' }]),
    /依赖环/,
  );
  // 接到任務的步驟與那個任務是同一件工作。
  assert.throws(
    () => run([...base, { op: 'stepSet', at: 9, id: 'S1', task: 'T1' }, { op: 'dependAdd', at: 10, before: 'T1', after: 'S1' }]),
    /同一件工作/,
  );
  // 接上步驟也查：S1 等 T2 再接到 T2；S1 等 T1 再接到 T1 的返工 T2（派工帶 --step）。
  assert.throws(
    () => run([...base, { op: 'dependAdd', at: 9, before: 'T2', after: 'S1' }, { op: 'stepSet', at: 10, id: 'S1', task: 'T2' }]),
    /步骤 S1 接到任务 T2 后会形成依赖环/,
  );
  assert.throws(
    () => run([...base, { op: 'dependAdd', at: 9, before: 'T1', after: 'S1' }, { op: 'assign', at: 10, task: 'T2', reworkOf: 'T1', step: 'S1' }]),
    /步骤 S1 接到任务 T2 后会形成依赖环/,
  );
  // 移除後同一對可以再記。
  assert.equal(
    run([...base, { op: 'dependRemove', at: 9, id: 'L1' }, { op: 'dependAdd', at: 10, before: 'T1', after: 'T3', when: 'passed' }])
      .dependencies.length,
    2,
  );
});

test('applySessionBindings 也改綁步驟與依賴的記錄者', () => {
  const raw = buildStepsScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const bound = applySessionBindings(raw, { 'pending:st-lead': { sessionId: 'real-lead', conversationId: 'conv-lead' } });
  assert.ok(bound.flowSteps.every((st) => st.createdBy === 'real-lead'));
  assert.ok(bound.dependencies.every((d) => d.createdBy === 'real-lead'));
  assert.equal(bound.dependencies.find((d) => d.id === 'L8').removedBy, 'real-lead');
  assert.equal(bound.dependencies.find((d) => d.id === 'L1').removedBy, null);
  // 原型沒有這兩類記錄，改綁後也不多出來。
  const proto = applySessionBindings(buildPrototypeScenario({ projectDir: '/var/tmp/p', nowMs: 1 }), {
    'pending:lin': { sessionId: 'real-lin', conversationId: 'conv-lin' },
  });
  assert.ok(!('flowSteps' in proto) && !('dependencies' in proto));
});

test('checkStepsFlow 認得真的後端取的 steps 快照，也列出每一處不符', () => {
  const snap = JSON.parse(fs.readFileSync(STEPS_FIXTURE, 'utf8'));
  const leaderId = snap.members.find((m) => m.role === 'leader').memberId;
  assert.ok(!leaderId.startsWith('pending:'), '快照取自 live 模式：统筹已唤醒为真会话');
  const report = checkStepsFlow(snap, { live: true, leaderId });
  assert.equal(report.stages, 'explicit');
  assert.equal(report.explicitDependencies, true);
  assert.deepEqual(report.dependencies, { L1: true, L2: true, L3: true, L4: true, L5: false, L6: false, L7: false, L9: null, L10: false });
  // 一端是接到任務的步驟：畫在接到的任務上。
  const l10 = snap.dependencies.find((d) => d.id === 'L10');
  assert.deepEqual([l10.before, l10.beforeAnchor, l10.afterAnchor], ['step:S8', 'task:T48', 'step:S9']);

  const broken = structuredClone(snap);
  broken.capabilities.stages = 'derived';
  broken.requirements.find((r) => r.id === 'R1').next = ['step:S3'];
  broken.dependencies.find((d) => d.id === 'L5').satisfied = true;
  broken.gaps = broken.gaps.filter((g) => g.code !== 'unknownReference');
  // 用戶端自己推斷的畫法（畫在步驟上）不對：步驟沒列在任何一欄。
  broken.dependencies.find((d) => d.id === 'L10').beforeAnchor = 'step:S8';
  assert.throws(() => checkStepsFlow(broken, { live: true, leaderId }), (e) => {
    assert.match(e.message, /capabilities\.stages 应为 explicit/);
    assert.match(e.message, /需求 R1 的 next/);
    assert.match(e.message, /依赖 L5/);
    assert.match(e.message, /S3 的两笔依赖应只满足一笔/);
    assert.match(e.message, /gaps 应为/);
    assert.match(e.message, /依赖 L10 画的节点 step:S8 不在任何一栏/);
    return true;
  });
  // 記錄者沒跟著統筹換會話時也要抓得到。
  assert.throws(() => checkStepsFlow(snap, { live: true, leaderId: 'pending:st-lead' }), /createdBy 应为统筹/);
});

test('delivery 情境照原型，加上第 2 輪整合的驗證、交付記錄與需求、批次的變更事件', () => {
  const proto = buildPrototypeScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  const data = buildDeliveryScenario({ projectDir: '/var/tmp/p', nowMs: 1_800_000_000_000 });
  assert.equal(data.scenario, 'delivery');
  assert.equal(data.team.id, 'team-flow-delivery');
  assert.ok(data.verifies.every((v) => v.data.team === 'team-flow-delivery'));
  assert.deepEqual(
    data.requirements.map((r) => r.id),
    [...proto.requirements.map((r) => r.id), 'R6'],
  );
  const b6 = data.batches.find((b) => b.id === 'B6');
  assert.equal(b6.integrationRound, 2);
  assert.deepEqual(
    data.verifies.map((v) => [v.id, v.data.batches]),
    [
      ['vj-42', { B6: 2 }],
      ['vj-dl-41', { B6: 1 }],
    ],
  );
  assert.deepEqual(data.deliveries.map((d) => d.id), DELIVERY_EXPECTED.deliveries);
  const updates = data.events.filter((ev) => ev.kind === 'batch_update' || ev.kind === 'requirement_update');
  assert.deepEqual(
    updates.map((ev) => ev.payload.text),
    [
      '批次 B3「通知去重」：整合中 → 已合入（c3d4e5f）',
      '需求 R6「通知去重」：开放 → 已完成',
      '批次 B4「私有版签名」：整合中 → 已合入（b4c5d6e）',
      '批次 B6「面板布局」：进行中 → 整合中',
    ],
  );
  // 改綁統筹的會話時，交付的記錄者跟著換。
  const bound = applySessionBindings(data, { 'pending:lead': { sessionId: 'real-lead', conversationId: 'conv-lead' } });
  assert.ok(bound.deliveries.every((d) => d.createdBy === 'real-lead'));
});

test('checkDeliveryFlow 認得真的後端取的 delivery 快照，也列出每一處不符', () => {
  const snap = JSON.parse(fs.readFileSync(DELIVERY_FIXTURE, 'utf8'));
  const report = checkDeliveryFlow(snap);
  assert.deepEqual(report, { verifyMatch: 'batchRound', deliveries: ['DL1', 'DL2'], b6: { state: 'failed', round: 2, history: 1 } });

  const broken = structuredClone(snap);
  broken.capabilities.deliveryRecords = false;
  const r4 = broken.requirements.find((r) => r.id === 'R4');
  r4.batches.find((b) => b.id === 'B6').verify.round = 1;
  broken.ended.requirements.find((r) => r.id === 'R6').milestones.delivered.state = 'recorded';
  assert.throws(() => checkDeliveryFlow(broken), (e) => {
    assert.match(e.message, /capabilities\.deliveryRecords 应为 true/);
    assert.match(e.message, /B6 验证应为 failed\/batchRound\/第 2 轮/);
    assert.match(e.message, /R6 交付应为 notRecorded/);
    return true;
  });
});
