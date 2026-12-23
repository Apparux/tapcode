// 在測試後端一個 Claude Code 會話的紀錄後面接上一輪連續執行的三條命令，量對話裡命令組（web/src/Conversation.tsx 的
// CommandGroup、StepDetail）的網頁端規格用：三條各帶 CLI 寫的說明（检查代码风格、运行单元测试、构建前端），第二條失敗、
// 輸出 14 行（超過 10 行，結果收起、有「展开」）。內容跟 Flutter 的元件測試（app/test/conversation_test.dart 的
// commandRound）同一份，改了兩邊一起改。
// 用法：node app/tool/preview/commands-round.mjs <會話 ID> <done|live|finish>
// - done：接上整輪做完的（三條都有結果、最後的回答、一輪結束）。
// - live：接上做到第三條還在跑的（沒有結果）：紀錄裡有還沒結果的工具，頁面算這一輪還在進行，最新的一組命令展開。
// - finish：把 live 接上的那一輪做完（第三條的結果、回答、一輪結束），最新的那一組跟著收起。
// 只往後接、不改前面的行（後端照檔尾接著讀）；要重來就另開一個會話。跟 CLI 一樣寫緊湊的 JSON（見 fill.mjs）。
import { appendFileSync, readFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';

const base = process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter';
const { url, token } = JSON.parse(readFileSync(`${base}/backend.json`, 'utf8'));
const [id, mode] = process.argv.slice(2);
if (!id || !['done', 'live', 'finish'].includes(mode)) throw new Error('用法：node commands-round.mjs <會話 ID> <done|live|finish>');
const sessions = await (await fetch(`${url}/api/v1/sessions`, { headers: { Authorization: `Bearer ${token}` } })).json();
const session = sessions.find((s) => s.id === id);
if (!session?.agentSessionId) throw new Error('找不到這個會話，或它還沒對上 CLI 的紀錄');
const project = '-' + `${base}/p`.replace(/^\//, '').replace(/[/.]/g, '-');
const path = `${base}/claude/projects/${project}/${session.agentSessionId}.jsonl`;
const lines = readFileSync(path, 'utf8').split('\n').filter(Boolean);
const last = JSON.parse(lines.at(-1));
// 工具呼叫的 ID 帶 MARK：finish 照它找 live 留下、還沒有結果的那一條。
const MARK = 'cmdround';
let parent = last.uuid;
// 時間接在最後一行之後；live 的那一輪從二十秒前開始（工作中的膠囊寫得出用時）。
let at = Math.max(Date.parse(last.timestamp) + 1000, Date.now() - 20_000);
const add = (fields, step = 1500) => {
  const uuid = randomUUID();
  at += step;
  appendFileSync(path, JSON.stringify({ parentUuid: parent, isSidechain: false, cwd: last.cwd, sessionId: last.sessionId, version: '2.1.321', uuid, timestamp: new Date(at).toISOString(), ...fields }) + '\n');
  parent = uuid;
};
const usage = { input_tokens: 1500, output_tokens: 120 };
const assistant = (content) => add({ type: 'assistant', message: { role: 'assistant', model: 'claude-opus-5-5', id: `msg-${randomUUID()}`, content, usage } });
const run = (call, command, description) => assistant([{ type: 'tool_use', id: call, name: 'Bash', input: { command, description } }]);
const ok = (call, stdout) =>
  add({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content: stdout }] }, toolUseResult: { stdout, stderr: '', interrupted: false } });
// 命令失敗：Claude Code 寫 is_error，內容是「Exit code 1」接著輸出。
const failed = (call, output) =>
  add({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content: `Exit code 1\n${output}`, is_error: true }] }, toolUseResult: `Error: Exit code 1\n${output}` });

const LINT = '> web-app@0.1.0 lint\n> eslint src\n\n✔ 0 problems';
const TEST = [
  '> web-app@0.1.0 test',
  '> vitest run',
  '',
  ' FAIL  src/login.test.ts > login > returns a token',
  'AssertionError: expected undefined to be defined',
  ' ❯ src/login.test.ts:8:26',
  "      7|     const result = login('ann', 'secret');",
  '      8|     expect(result.token).toBeDefined();',
  '       |                          ^',
  '      9|   });',
  '',
  ' Test Files  1 failed | 2 passed (3)',
  '      Tests  1 failed | 12 passed (13)',
].join('\n');
const BUILD = '> web-app@0.1.0 build\n> vite build\n\n✓ 42 modules transformed.\n✓ built in 1.24s';
const ANSWER = '检查完了：\n\n- 代码风格没有问题\n- 单元测试 1 项失败：`login.test.ts` 断言返回 token\n- 前端构建成功\n\n需要我修复这项测试吗？';

const tag = Date.now().toString(36);
const call = (name) => `${MARK}-${tag}-${name}`;
const close = (build) => {
  ok(build, BUILD);
  assistant([{ type: 'text', text: ANSWER }]);
  add({ type: 'system', subtype: 'turn_duration', durationMs: 9_400, messageCount: 9 }, 500);
};
if (mode === 'finish') {
  // live 接上、還沒有結果的那一條（最後一個帶 MARK 的工具呼叫，後面沒有它的結果）。
  const calls = lines.flatMap((line) => [...line.matchAll(new RegExp(`"id":"(${MARK}-[a-z0-9]+-build)"`, 'g'))].map((m) => m[1]));
  const open = calls.at(-1);
  if (!open || lines.some((line) => line.includes(`"tool_use_id":"${open}"`))) throw new Error('沒有還在跑的那一條：先跑 live');
  close(open);
} else {
  add({ type: 'user', message: { role: 'user', content: '检查一下代码，再构建前端' } }, 0);
  run(call('lint'), 'npm run lint', '检查代码风格');
  ok(call('lint'), LINT);
  run(call('test'), 'npm test', '运行单元测试');
  failed(call('test'), TEST);
  run(call('build'), 'npm run build', '构建前端');
  if (mode === 'done') close(call('build'));
}
console.log(`已接上（${mode}）：${path}`);
