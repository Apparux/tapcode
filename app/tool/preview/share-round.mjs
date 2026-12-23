// 在測試後端一個 Claude Code 會話的紀錄後面接上一輪完整的工作，量「复制为图片」（web/src/ShareImageMenu.tsx、
// chatImage.ts）的網頁端規格用：提問附一張圖、思考、讀檔、改檔（+2 −1）、中途說的話、跑測試、讀一張截圖、最後的
// Markdown 回答、一輪結束（用時 1m 23s，花費照每則回覆的用量算）。內容跟 Flutter 的截圖測試
// （app/test/share_image_test.dart 的 shareRound）同一份，改了兩邊一起改。
// 用法：node app/tool/preview/share-round.mjs <會話 ID>（再跑一次會先拿掉上次接上的）。
// 跟 CLI 一樣寫緊湊的 JSON（見 fill.mjs）。
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { normal } from './png.mjs';

const base = process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter';
const { url, token } = JSON.parse(readFileSync(`${base}/backend.json`, 'utf8'));
const [id] = process.argv.slice(2);
if (!id) throw new Error('用法：node share-round.mjs <會話 ID>');
const sessions = await (await fetch(`${url}/api/v1/sessions`, { headers: { Authorization: `Bearer ${token}` } })).json();
const session = sessions.find((s) => s.id === id);
if (!session?.agentSessionId) throw new Error('找不到這個會話，或它還沒對上 CLI 的紀錄');
const project = '-' + `${base}/p`.replace(/^\//, '').replace(/[/.]/g, '-');
const path = `${base}/claude/projects/${project}/${session.agentSessionId}.jsonl`;
// 接上的每一行的 uuid 都以 PREFIX 開頭（再跑一次時照它拿掉上次接上的）；工具呼叫與回覆的 ID 帶 MARK。
const MARK = 'share-round';
const PREFIX = '5a4e0000-0000-4000-8000-';
const lines = readFileSync(path, 'utf8').split('\n').filter((line) => line && !line.includes(PREFIX));
const last = JSON.parse(lines.at(-1));
let parent = last.uuid;
let at = Date.parse(last.timestamp) + 60_000;
let serial = 0;
const add = (fields, step = 2000) => {
  serial += 1;
  const uuid = `${PREFIX}${String(serial).padStart(12, '0')}`;
  at += step;
  lines.push(JSON.stringify({ parentUuid: parent, isSidechain: false, cwd: last.cwd, sessionId: last.sessionId, version: '2.1.321', uuid, timestamp: new Date(at).toISOString(), ...fields }));
  parent = uuid;
};
const usage = { input_tokens: 1500, output_tokens: 200 };
const assistant = (content) => add({ type: 'assistant', message: { role: 'assistant', model: 'claude-opus-5-5', id: `msg-${MARK}-${serial}`, content, usage } });
const result = (call, content, extra = {}) =>
  add({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content }] }, ...extra });
const image = () => ({ type: 'image', source: { type: 'base64', media_type: 'image/png', data: normal().toString('base64') } });
const file = join(last.cwd, 'src/login.ts');

add({ type: 'user', message: { role: 'user', content: [{ type: 'text', text: '修好登录的测试，再截图看看页面' }, image()] } }, 0);
assistant([{ type: 'thinking', thinking: '先看失败的那一项：login.test.ts 断言返回了 token，但 login() 只返回名字。改成同时返回 token，再跑一次测试。', signature: MARK }]);
assistant([{ type: 'tool_use', id: `${MARK}-read`, name: 'Read', input: { file_path: file } }]);
result(`${MARK}-read`, 'export function login(name: string, password: string) {\n  if (!password) throw new Error("需要密码");\n  return name.trim();\n}\n');
assistant([{ type: 'tool_use', id: `${MARK}-edit`, name: 'Edit', input: { file_path: file, old_string: '  return name.trim();', new_string: '  const id = name.trim();\n  return { name: id, token: token() };' } }]);
result(`${MARK}-edit`, `The file ${file} has been updated.`, {
  toolUseResult: {
    filePath: file,
    oldString: '  return name.trim();',
    newString: '  const id = name.trim();\n  return { name: id, token: token() };',
    structuredPatch: [{ oldStart: 1, oldLines: 4, newStart: 1, newLines: 5, lines: [' export function login(name: string, password: string) {', '   if (!password) throw new Error("需要密码");', '-  return name.trim();', '+  const id = name.trim();', '+  return { name: id, token: token() };', ' }'] }],
  },
});
assistant([{ type: 'text', text: '改好了，再跑一次测试确认。' }]);
assistant([{ type: 'tool_use', id: `${MARK}-test`, name: 'Bash', input: { command: 'npm test', description: '运行测试' } }]);
result(`${MARK}-test`, '13 passed', { toolUseResult: { stdout: '13 passed', stderr: '', interrupted: false } });
assistant([{ type: 'tool_use', id: `${MARK}-shot`, name: 'Read', input: { file_path: join(last.cwd, 'screenshot.png') } }]);
result(`${MARK}-shot`, [image()]);
assistant([{ type: 'text', text: '修好了：\n\n- `login()` 现在同时返回名字与 token\n- 13 项测试全部通过\n\n```ts\nreturn { name: id, token: token() };\n```\n\n截图里的登录页显示正常。' }]);
add({ type: 'system', subtype: 'turn_duration', durationMs: 83_400, messageCount: 14 }, 1000);
writeFileSync(path, lines.join('\n') + '\n');
console.log(`已接上一轮：${path}`);
