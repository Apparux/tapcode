// 把測試後端裡一個 Claude Code 會話的紀錄撐大：在紀錄檔後面接上好幾輪（每輪一句「填充问题 N」、一段很長的回答），
// 打開時只讀得進最後一段，給跳轉點的大綱、往前讀、「全部记录」這類要長對話的驗收用。
// 用法：node app/tool/preview/fill.mjs <會話 ID> [輪數，預設 300]
// 跟 CLI 一樣寫緊湊的 JSON：後端照 `"type":"user"` 找提問，`"type": "user"`（帶空白）會匹配不到。
// 再跑一次會先拿掉上次接上的。
import { readFileSync, writeFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';

const base = process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter';
const { url, token } = JSON.parse(readFileSync(`${base}/backend.json`, 'utf8'));
const [id, count = '300'] = process.argv.slice(2);
if (!id) throw new Error('用法：node fill.mjs <會話 ID> [輪數]');
const sessions = await (await fetch(`${url}/api/v1/sessions`, { headers: { Authorization: `Bearer ${token}` } })).json();
const session = sessions.find((s) => s.id === id);
if (!session?.agentSessionId) throw new Error('找不到這個會話，或它還沒對上 CLI 的紀錄（先送一句話）');
// 假的 CLI 寫在測試後端的 CLAUDE_CONFIG_DIR（backend.mjs 的 claude/）底下，目錄名稱照專案的路徑。
const project = '-' + `${base}/p`.replace(/^\//, '').replace(/[/.]/g, '-');
const path = `${base}/claude/projects/${project}/${session.agentSessionId}.jsonl`;
const lines = readFileSync(path, 'utf8').split('\n').filter((line) => line && !line.includes('填充'));
const last = JSON.parse(lines.at(-1));
let parent = last.uuid;
const start = Date.parse('2026-11-11T16:00:00Z');
for (let i = 1; i <= Number(count); i++) {
  for (const role of ['user', 'assistant']) {
    const uuid = randomUUID();
    const entry = {
      parentUuid: parent,
      isSidechain: false,
      cwd: last.cwd,
      sessionId: last.sessionId,
      version: last.version ?? '2.1.321',
      uuid,
      timestamp: new Date(start + i * 10_000 + (role === 'assistant' ? 5000 : 0)).toISOString(),
      type: role,
      message:
        role === 'user'
          ? { role: 'user', content: `填充问题 ${i}` }
          : {
              role: 'assistant',
              model: 'claude-opus-5-5',
              id: uuid,
              content: [{ type: 'text', text: `填充回答 ${i}：` + '这是一段用来撑大对话记录的说明文字。'.repeat(300) }],
              usage: { input_tokens: 10, output_tokens: 10 },
            },
    };
    lines.push(JSON.stringify(entry));
    parent = uuid;
  }
}
writeFileSync(path, lines.join('\n') + '\n');
console.log(`已接上 ${count} 轮：${path}`);
