// scripts/preview/weave-seed.mjs 的單元測試：數量、名稱與每一段起訖（純資料，不啟動後端）。
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  buildWeaveDay,
  eveningTimezone,
  startWeaveBackend,
  summarizeTimeline,
  timelineProblems,
  WEAVE_EXPECTED,
  WEAVE_EXTRA_PROJECTS,
  WEAVE_QUESTION,
} from './weave-seed.mjs';

const MIN = 60_000;
const NOW = Date.UTC(2030, 4, 6, 12, 40);
const { data, conversations } = buildWeaveDay({ nowMs: NOW });
const attemptsOf = (task) => data.attempts.filter((a) => a.taskId === task.id);
const conclusionOf = (attempt) => data.watchdogWork.find((w) => w.attemptId === attempt.id)?.concludedAt ?? null;
const eventsOf = (kind) => data.events.filter((e) => e.kind === kind);

/// 照 server/src/teams/timeline.rs 的規則，把資料物件換成接口會給的時間線（只取核對數量用得到的欄位）。
function timelineOf(day) {
  const tasks = new Map(day.tasks.map((t) => [t.id, t]));
  const report = new Set(['task_done', 'task_progress', 'member_update']);
  return {
    asOf: NOW,
    members: day.members.map((m) => ({ role: m.role, agent: m.agent, left: false })),
    segments: day.attempts.map((a) => {
      const task = tasks.get(a.taskId);
      const end = conclusionOf(a);
      return {
        taskId: task.id, sessionId: a.sessionId, reworkOf: task.reworkOf, taskStatus: task.status,
        start: a.confirmedAt, end, open: end === null && task.status === 'running',
      };
    }),
    links: day.events.flatMap((e) => {
      if (e.kind === 'dispatch') return [{ kind: 'dispatch' }];
      if (e.kind === 'user_msg') return [{ kind: 'user' }];
      return report.has(e.kind) ? [{ kind: 'report' }] : [];
    }),
    waits: [],
    verifies: day.verifies.map((v) => ({ status: v.status })),
    marks: day.batches.flatMap((b) => [
      { kind: 'batchStarted', ref: b.id, at: b.startedAt },
      ...(b.status === 'merged' ? [{ kind: 'batchMerged', ref: b.id, at: b.endedAt }] : []),
    ]),
  };
}

test('數量符合展示所需', () => {
  const summary = summarizeTimeline(timelineOf(data));
  assert.deepEqual(timelineProblems(summary), []);
  assert.equal(data.tasks.length, 26);
  assert.equal(data.batches.length, 4);
  assert.equal(data.members.length, 7);
  assert.ok(summary.longestMinutes === 180 && summary.shortestMinutes === 6);
  assert.ok(data.livePlan.executingMembers.length === WEAVE_EXPECTED.open);
  assert.equal(new Set(data.livePlan.executingMembers).size, 3);
});

test('少一次派工、少一筆回報或數量不對時會列出來', () => {
  const timeline = timelineOf(data);
  const without = (kind) => {
    const links = [...timeline.links];
    links.splice(links.findIndex((l) => l.kind === kind), 1);
    return timelineProblems(summarizeTimeline({ ...timeline, links }));
  };
  assert.match(without('dispatch').join(), /派工/);
  assert.match(without('user').join(), /userMessages/);
  const noReports = { ...timeline, links: timeline.links.filter((l) => l.kind !== 'report') };
  assert.match(timelineProblems(summarizeTimeline(noReports)).join(), /回报/);
  assert.match(timelineProblems(summarizeTimeline({ ...timeline, segments: timeline.segments.slice(1) })).join(), /rounds/);
});

test('任務名稱是 4 到 14 個字的書面語、不重複', () => {
  const titles = data.tasks.map((t) => t.title);
  assert.equal(new Set(titles).size, titles.length);
  for (const title of titles) {
    const length = [...title].length;
    assert.ok(length >= 4 && length <= 14, `${title}（${length} 字）`);
    assert.doesNotMatch(title, /[了吧呢啦]|一下/);
  }
  const sessions = WEAVE_EXTRA_PROJECTS.flatMap((p) => p.sessions);
  const names = [...data.members.map((m) => m.displayName), ...sessions.map((s) => s.name), ...titles];
  assert.equal(new Set(names).size, names.length);
  assert.equal(new Set(data.tasks.map((t) => t.code)).size, data.tasks.length);
});

test('另有兩個專案共五個會話，四種狀態都有', () => {
  const sessions = WEAVE_EXTRA_PROJECTS.flatMap((p) => p.sessions);
  assert.equal(WEAVE_EXTRA_PROJECTS.length, 2);
  assert.equal(sessions.length, 5);
  assert.deepEqual([...new Set(sessions.map((s) => s.state))].sort(), ['approval', 'busy', 'ended', 'idle']);
  for (const session of sessions) {
    session.turns.forEach((turn, index) => {
      const open = turn.to === null;
      assert.ok(open || turn.from > turn.to, session.name);
      assert.equal(open, session.state === 'busy' && index === session.turns.length - 1, session.name);
      assert.ok(open ? turn.narration : turn.reply, session.name);
      if (index) assert.ok(session.turns[index - 1].to > turn.from, session.name);
    });
  }
});

test('每一段的起訖合理：先後相接、同一位成員不重疊、不在未來', () => {
  for (const task of data.tasks) {
    const rounds = attemptsOf(task);
    assert.ok(rounds.length > 0, task.title);
    rounds.forEach((round, index) => {
      const end = conclusionOf(round);
      const last = index === rounds.length - 1;
      assert.ok(round.queuedAt <= round.writtenAt && round.writtenAt <= round.confirmedAt, task.title);
      assert.ok(round.confirmedAt < NOW, task.title);
      assert.equal(end === null, last && task.status === 'running', task.title);
      if (end !== null) assert.ok(end > round.confirmedAt && end < NOW, task.title);
      if (!last) assert.ok(end < rounds[index + 1].queuedAt, task.title);
      if (last) assert.equal(task.finishedAt, end, task.title);
    });
    const batch = data.batches.find((b) => b.id === task.batchId);
    assert.equal(task.requirementId, batch.requirementId, task.title);
    assert.ok(task.createdAt >= batch.startedAt, `${task.title} 早于批次`);
    if (batch.endedAt) assert.ok(task.finishedAt !== null && task.finishedAt <= batch.endedAt, `${task.title} 晚于合入`);
  }
  for (const member of data.members) {
    const spans = data.attempts
      .filter((a) => a.sessionId === member.sessionId)
      .map((a) => [a.confirmedAt, conclusionOf(a) ?? NOW])
      .sort((a, b) => a[0] - b[0]);
    spans.slice(1).forEach(([start], index) => assert.ok(start > spans[index][1], `${member.displayName} 的任务重叠`));
  }
});

test('返工接在原任務之後、由同一位成員負責，並且有要求返工的審查', () => {
  const reworks = data.tasks.filter((t) => t.reworkOf);
  assert.equal(reworks.length, 2);
  for (const task of reworks) {
    const origin = data.tasks.find((t) => t.code === task.reworkOf);
    assert.equal(origin.assigneeSessionId, task.assigneeSessionId);
    const review = data.reviews.find((r) => r.taskId === origin.id);
    assert.equal(review.verdict, 'rework');
    assert.ok(origin.finishedAt < review.createdAt && review.createdAt < task.createdAt, task.title);
  }
  for (const review of data.reviews) {
    assert.ok(review.createdAt > data.tasks.find((t) => t.id === review.taskId).finishedAt, review.id);
  }
});

test('批次與驗證：起訖合理，合入前最後一次驗證是通過', () => {
  for (const { data: job } of data.verifies) {
    assert.ok(job.queuedAt < job.startedAt && job.startedAt < job.finishedAt && job.finishedAt < NOW, job.id);
  }
  for (const batch of data.batches.filter((b) => b.status === 'merged')) {
    assert.ok(batch.startedAt < batch.integratingAt && batch.integratingAt < batch.endedAt, batch.title);
    const before = data.verifies.filter((v) => v.finished > batch.startedAt && v.finished < batch.endedAt);
    assert.equal(before.at(-1).status, 'passed', batch.title);
  }
});

test('紀錄照時間先後排列，使用者的六句話都有統籌的回覆', () => {
  data.events.slice(1).forEach((event, index) => assert.ok(event.createdAt >= data.events[index].createdAt));
  assert.ok(data.events.every((e) => e.createdAt < NOW && e.createdAt > NOW - 24 * 60 * MIN));
  assert.equal(eventsOf('task_cancelled').length, 1);
  assert.equal(eventsOf('user_msg').length, 6);
  assert.deepEqual(conversations.leader.map((t) => t.ask), eventsOf('user_msg').map((e) => e.payload.text));
  assert.ok(conversations.leader.every((t) => t.reply && t.end < NOW));
});

test('提問的成員在最右一欄，且手上有還在做的任務', () => {
  assert.ok(data.livePlan.executingMembers.includes(data.members.at(-1).sessionId));
  assert.ok(WEAVE_QUESTION.options.length >= 2);
});

test('全部文字都是虛構內容，不含這個專案自己的詞', () => {
  const text = JSON.stringify([data.members.map((m) => m.displayName), data.tasks, data.requirements, data.batches, conversations, WEAVE_QUESTION, WEAVE_EXTRA_PROJECTS]);
  assert.doesNotMatch(text, /tap[- ]?code|织布|织线|执行内核|保管|Flutter|Windows|正式环境|远程/i);
});

test('eveningTimezone 讓現在落在晚上八點', () => {
  for (let hour = 0; hour < 24; hour++) {
    const now = Date.UTC(2030, 0, 2, hour, 25);
    const shown = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit', timeZone: eveningTimezone(now) }).format(now);
    assert.equal(shown, '20:25');
  }
});

test('暫存目錄不在暫存根目錄底下時拒絕，也不留下任何目錄', async () => {
  const saved = process.env.PREVIEW_TMP;
  const here = import.meta.dirname;
  const before = fs.readdirSync(here);
  try {
    process.env.PREVIEW_TMP = here;
    await assert.rejects(startWeaveBackend({}), /拒绝灌入/);
    assert.deepEqual(fs.readdirSync(here), before);
    // 找不到後端時收掉已建立的暫存目錄。
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'weave-seed-test-'));
    process.env.PREVIEW_TMP = tmp;
    await assert.rejects(startWeaveBackend({ server: path.join(tmp, 'missing') }), /找不到/);
    assert.deepEqual(fs.readdirSync(tmp), []);
    fs.rmdirSync(tmp);
  } finally {
    if (saved === undefined) delete process.env.PREVIEW_TMP;
    else process.env.PREVIEW_TMP = saved;
  }
});
