#!/usr/bin/env node
// 預覽用的假 CLI（不連任何模型）：`kit.mjs` 在測試後端的 PATH 裡放 `claude`、`codex`、`agy` 三個包裝，照包裝傳的
// `FAKE_CLI_KIND` 扮成哪一種。三種都回應 `--version`（印出版本就結束）：執行內核開會話前照版本決定掛哪些 hook，
// 不回應的會讓開會話多等 5 秒、也不掛 hook。
//
// 收到的訊息決定接下來的狀態（訊息裡含這幾個字即可）：
// - 「一直工作」：開始一條不會結束的工作，停在工作中（之後送來的訊息排進佇列）。
// - 「等你」：要求執行一條命令，經審批 hook 或狀態信號交給頁面，停在等你；批准或拒絕後做完這一輪。
// - 「提问卡」或「FAKE_ASK_QUESTION:<JSON>」（Claude Code）：經 PermissionRequest hook 送出 AskUserQuestion 提問卡，停在等你直到頁面作答。
// - 其他：回一句「已处理：…」後做完這一輪（空閒）。
// 每則收到的訊息照原樣記在 `$FAKE_CLI_LOG`（JSON 一行一筆，含 kind 與會話），預覽腳本照它核對送到 CLI 的內容。
//
// - Claude Code：寫對話紀錄與程序登記（`$CLAUDE_CONFIG_DIR`），執行內核照它判斷忙閒、畫對話；經 PermissionRequest hook 送審批。
// - Codex：在 `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl` 寫 rollout 紀錄（保持檔案開啟供執行內核綁定），
//   並透過 OSC 7501 狀態信號（idle／working／blocked／done）與 `-c hooks.PermissionRequest` 審批 hook 回報三種狀態。
// - agy：經 `--settings` 的 statusLine 回報狀態（`agent_state`、`tool_confirmation_pending`）。
import { appendFileSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';

const kind = process.env.FAKE_CLI_KIND || 'claude';
const args = process.argv.slice(2);
const VERSIONS = { claude: '2.1.321 (Claude Code)', codex: 'codex-cli 0.170.0', agy: '1.5.26' };
if (args.includes('--version') || args.includes('-v') || args.includes('-V')) {
  console.log(VERSIONS[kind] ?? '1.0.0');
  process.exit(0);
}

const flag = (name) => {
  let found;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === name && i + 1 < args.length) found = args[++i];
    else if (args[i].startsWith(`${name}=`)) found = args[i].slice(name.length + 1);
  }
  return found;
};
const settings = (() => {
  const raw = flag('--settings');
  if (!raw) return {};
  try {
    return JSON.parse(raw);
  } catch {
    try {
      return existsSync(raw) ? JSON.parse(readFileSync(raw, 'utf8')) : {};
    } catch {
      return {};
    }
  }
})();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const log = (text) => {
  if (!process.env.FAKE_CLI_LOG) return;
  appendFileSync(process.env.FAKE_CLI_LOG, `${JSON.stringify({ kind, session: process.env.TAP_CODE_SESSION ?? null, text })}\n`);
};

const cwd = process.cwd();

// ---- Claude Code：對話紀錄與程序登記 ----
const id = flag('--session-id') ?? flag('--resume') ?? randomUUID();
const claudeHook = settings.hooks?.PermissionRequest?.[0]?.hooks?.[0]?.command;
const config = process.env.CLAUDE_CONFIG_DIR;
let file = null;
let parent = null;
if (kind === 'claude' && config) {
  const directory = join(config, 'projects', cwd.replace(/[^A-Za-z0-9]/g, '-'));
  mkdirSync(directory, { recursive: true });
  mkdirSync(join(config, 'sessions'), { recursive: true });
  file = join(directory, `${id}.jsonl`);
}
const startedAt = Date.now();
const entry = (fields) => {
  if (!file) return;
  const uuid = randomUUID();
  const line = { parentUuid: parent, isSidechain: false, cwd, sessionId: id, uuid, timestamp: new Date().toISOString() };
  appendFileSync(file, `${JSON.stringify({ ...line, ...fields })}\n`);
  parent = uuid;
};
const registry = (status) => {
  if (!file) return;
  writeFileSync(
    join(config, 'sessions', `${process.pid}.json`),
    JSON.stringify({ pid: process.pid, sessionId: id, cwd, startedAt, status, statusUpdatedAt: Date.now() }),
  );
};
const usage = { input_tokens: 1200, output_tokens: 300, cache_read_input_tokens: 24000 };
const user = (content) => entry({ type: 'user', message: { role: 'user', content } });
const assistant = (content, { id: msgId = randomUUID(), stopReason = 'end_turn' } = {}) =>
  entry({
    type: 'assistant',
    message: { role: 'assistant', model: 'claude-opus-5-5', id: msgId, stop_reason: stopReason, content, usage },
  });
const say = (text, opts) => assistant([{ type: 'text', text }], opts);
const endTurn = () => {
  entry({ type: 'system', subtype: 'turn_duration', durationMs: 2000, messageCount: 2 });
  registry('idle');
};

// ---- Codex：rollout 紀錄、OSC 7501 狀態與 PermissionRequest hook ----
const codexHome = process.env.CODEX_HOME;
function codexResumeId() {
  const idx = args.indexOf('resume');
  if (idx < 0) return null;
  for (let i = idx + 1; i < args.length; i++) {
    if (args[i].startsWith('-')) {
      if (args[i] === '-c' || args[i] === '--config' || args[i] === '-m' || args[i] === '--model') i++;
      continue;
    }
    return args[i];
  }
  return null;
}
function findExistingCodexRollout(rootDir, threadId) {
  if (!rootDir || !existsSync(rootDir)) return null;
  const suffix = `-${threadId}.jsonl`;
  const stack = [rootDir];
  while (stack.length > 0) {
    const dir = stack.pop();
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, entry.name);
      if (entry.isDirectory()) stack.push(full);
      else if (entry.isFile() && entry.name.endsWith(suffix)) return full;
    }
  }
  return null;
}
const codexResumed = kind === 'codex' ? codexResumeId() : null;
const codexThreadId = codexResumed ?? randomUUID();
let codexRollout = null;
let codexRolloutFd = null;
let codexTurnSeq = 0;

function extractCodexHook() {
  for (let i = 0; i < args.length; i++) {
    const raw = args[i] === '-c' || args[i] === '--config' ? args[i + 1] : args[i].startsWith('--config=') ? args[i].slice(9) : null;
    if (!raw || !raw.startsWith('hooks.PermissionRequest=')) continue;
    const match = raw.match(/command="((?:\\.|[^"])*)"/);
    if (match) return match[1].replace(/\\"/g, '"');
  }
  return null;
}
const codexHook = kind === 'codex' ? extractCodexHook() : null;

function codexWrite(type, payload) {
  if (!codexRollout) return;
  appendFileSync(codexRollout, `${JSON.stringify({ timestamp: new Date().toISOString(), type, payload })}\n`);
}

function codexSignal(state, extra = '') {
  if (kind !== 'codex') return;
  process.stdout.write(`\x1b]7501;state=${state}${extra}:app=codex\x07`);
}

function ensureCodexRollout() {
  if (kind !== 'codex' || !codexHome || codexRollout) return;
  const existing = findExistingCodexRollout(join(codexHome, 'sessions'), codexThreadId);
  if (existing) {
    codexRollout = existing;
    codexRolloutFd = openSync(codexRollout, 'a');
    return;
  }
  const now = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  const dir = join(codexHome, 'sessions', String(now.getUTCFullYear()), pad(now.getUTCMonth() + 1), pad(now.getUTCDate()));
  mkdirSync(dir, { recursive: true });
  const stamp = `${now.getUTCFullYear()}-${pad(now.getUTCMonth() + 1)}-${pad(now.getUTCDate())}T${pad(now.getUTCHours())}-${pad(now.getUTCMinutes())}-${pad(now.getUTCSeconds())}`;
  codexRollout = join(dir, `rollout-${stamp}-${codexThreadId}.jsonl`);
  // 與真實 Codex 相同：第一輪開始時才建立並保持開啟 rollout，第一輪前執行內核依無 rollout 判定為空閒。
  codexRolloutFd = openSync(codexRollout, 'a');
  codexWrite('session_meta', { id: codexThreadId, cwd, originator: 'codex_cli_rs', cli_version: '0.170.0' });
}
if (codexResumed && codexHome) {
  const existing = findExistingCodexRollout(join(codexHome, 'sessions'), codexThreadId);
  if (existing) {
    codexRollout = existing;
    codexRolloutFd = openSync(codexRollout, 'a');
  }
}

// ---- agy：statusLine 與對話紀錄 ----
const conversation = flag('--conversation') ?? flag('--resume') ?? flag('-r') ?? randomUUID();
let agyStep = 0;
let agyTranscript = null;
function ensureAgyTranscript() {
  if (kind !== 'agy' || agyTranscript || !process.env.HOME) return;
  const dir = join(process.env.HOME, '.gemini', 'antigravity-cli', 'brain', conversation, '.system_generated', 'logs');
  mkdirSync(dir, { recursive: true });
  agyTranscript = join(dir, 'transcript_full.jsonl');
  if (existsSync(agyTranscript)) {
    try {
      const existing = readFileSync(agyTranscript, 'utf8').split('\n').filter(Boolean).length;
      if (existing > agyStep) agyStep = existing;
    } catch {}
  }
}
function agyWrite(fields) {
  ensureAgyTranscript();
  if (!agyTranscript) return;
  appendFileSync(
    agyTranscript,
    `${JSON.stringify({ step_index: agyStep++, status: 'DONE', created_at: new Date().toISOString(), ...fields })}\n`,
  );
}
let agyLastState = null;
let agyLastExtra = {};
const agyModelArg = flag('--model');
const agyEffortArg = flag('--effort');
function resolveAgyModel() {
  if (!agyModelArg) return { id: 'demo', display_name: 'Demo' };
  const match = agyModelArg.match(/^(.*)\s+\((Minimal|Low|Medium|High|Max)\)$/i);
  const effort = (agyEffortArg ?? (match ? match[2] : '')).trim().toLowerCase() || undefined;
  return {
    id: agyModelArg,
    display_name: agyModelArg,
    ...(effort ? { effort } : {}),
  };
}
const status = (agentState, extra = {}) => {
  agyLastState = agentState;
  agyLastExtra = extra;
  const command = settings.statusLine?.command;
  if (kind !== 'agy' || !command) return;
  const child = spawn('sh', ['-c', command], { stdio: ['pipe', 'ignore', 'ignore'] });
  child.stdin.on('error', () => {});
  child.stdin.end(
    JSON.stringify({
      product: 'antigravity',
      conversation_id: conversation,
      agent_state: agentState,
      model: resolveAgyModel(),
      ...extra,
    }),
  );
};

// Claude 背景子代理（照 server/src/harness/claude/subagents.rs 測試格式建立 subagents/agent-<id>.{meta.json,jsonl}）。
function claudeSubagentDir() {
  if (!file) return null;
  const dir = join(file.replace(/\.jsonl$/, ''), 'subagents');
  mkdirSync(dir, { recursive: true });
  return dir;
}
function writeSubagentLines(subDir, agentId, lines) {
  const target = join(subDir, `agent-${agentId}.jsonl`);
  for (const row of lines) appendFileSync(target, `${JSON.stringify(row)}\n`);
}

// 審批：Claude Code／Codex 經 PermissionRequest hook 交給頁面，等 hook 回來（頁面批准或拒絕）才做完這一輪。
function runPermissionHook(command, payload, done) {
  if (!command) return false;
  const child = spawn('sh', ['-c', command], { stdio: ['pipe', 'pipe', 'inherit'] });
  let out = '';
  child.stdout.on('data', (chunk) => (out += chunk));
  child.stdin.on('error', () => {});
  child.stdin.end(JSON.stringify(payload));
  child.on('exit', () => done(out));
  return true;
}

async function handle(text) {
  log(text);
  // 情境的關鍵字只看使用者的話：團隊說明的長文裡也有「等你」這類字。
  const cue = text.split('以下是用户的消息：').at(-1);
  const slow = cue.includes('慢写');
  if (kind === 'claude') {
    const cmdLine = text.split('\n').find((line) => line.includes('FAKE_TEAM_CMD:'));
    if (cmdLine) {
      const raw = cmdLine.slice(cmdLine.indexOf('FAKE_TEAM_CMD:') + 'FAKE_TEAM_CMD:'.length).trim();
      user(text);
      registry('busy');
      try {
        const cmdArgs = JSON.parse(raw);
        const bin = process.env.TAP_CODE_SERVER;
        const dataDir = process.env.TAP_CODE_DATA_DIR;
        if (bin && Array.isArray(cmdArgs)) {
          // 給一串命令（陣列的陣列）時在同一輪裡依序執行。
          for (const one of Array.isArray(cmdArgs[0]) ? cmdArgs : [cmdArgs]) {
            const full = [...(dataDir ? ['--data-dir', dataDir] : []), 'team', ...one];
            execFileSync(bin, full, { stdio: 'pipe', encoding: 'utf8' });
          }
        }
        say('已执行团队命令。');
      } catch (err) {
        log(`FAKE_TEAM_CMD_ERR:${err.stderr || err.message}`);
        say(`命令执行失败：${err.message}`);
      }
      endTurn();
      return;
    }
    if (cue.includes('开多背景子代理')) {
      user(text);
      registry('busy');
      const subDir = claudeSubagentDir();
      const nowIso = new Date().toISOString();
      const earlierIso = new Date(Date.now() - 12000).toISOString();
      const specs = [
        { id: 'm1', type: 'Explore', desc: '排查子代理列表', tool: { name: 'Grep', input: { pattern: 'subagents' } } },
        { id: 'm2', type: 'Bash', desc: '核对发送队列状态', tool: { name: 'Bash', input: { command: 'cargo test', description: '运行队列测试' } } },
        { id: 'm3', type: 'Plan', desc: '整理统筹前言边界', tool: { name: 'Read', input: { file_path: 'app/lib/logic/steer.dart' } } },
        { id: 'm4', type: 'Test', desc: '检查手机滚动高度', tool: { name: 'Grep', input: { pattern: 'DispatchDock' } } },
      ];
      if (subDir) {
        for (const spec of specs) {
          writeSubagentLines(subDir, spec.id, [
            { type: 'user', isSidechain: true, timestamp: earlierIso, message: { role: 'user', content: spec.desc } },
            {
              type: 'assistant',
              isSidechain: true,
              timestamp: nowIso,
              message: { content: [{ type: 'tool_use', id: `st_${spec.id}`, ...spec.tool }] },
            },
          ]);
          writeFileSync(
            join(subDir, `agent-${spec.id}.meta.json`),
            JSON.stringify({ agentType: spec.type, description: spec.desc, toolUseId: `toolu_${spec.id}`, requestShape: 'background' }),
          );
        }
      }
      assistant(
        specs.map((spec) => ({
          type: 'tool_use',
          id: `toolu_${spec.id}`,
          name: 'Agent',
          input: { description: spec.desc, subagent_type: spec.type, run_in_background: true },
        })),
      );
      user(specs.map((spec) => ({ type: 'tool_result', tool_use_id: `toolu_${spec.id}`, content: 'Async agent launched successfully.' })));
      say('已启动四个后台子代理。');
      endTurn();
      return;
    }
    if (cue.includes('开背景子代理')) {
      user(text);
      registry('busy');
      const subDir = claudeSubagentDir();
      const nowIso = new Date().toISOString();
      const earlierIso = new Date(Date.now() - 8000).toISOString();
      if (subDir) {
        writeSubagentLines(subDir, 'bg1', [
          { type: 'user', isSidechain: true, timestamp: earlierIso, message: { role: 'user', content: '排查子代理列表' } },
          {
            type: 'assistant',
            isSidechain: true,
            timestamp: nowIso,
            message: { content: [{ type: 'tool_use', id: 'st1', name: 'Grep', input: { pattern: 'subagents' } }] },
          },
        ]);
        writeFileSync(
          join(subDir, 'agent-bg1.meta.json'),
          JSON.stringify({ agentType: 'Explore', description: '排查子代理列表', toolUseId: 'toolu_bg1', requestShape: 'background' }),
        );
        writeSubagentLines(subDir, 'bg2', [
          { type: 'user', isSidechain: true, timestamp: earlierIso, message: { role: 'user', content: '核对发送队列状态' } },
          {
            type: 'assistant',
            isSidechain: true,
            timestamp: nowIso,
            message: { content: [{ type: 'tool_use', id: 'st2', name: 'Bash', input: { command: 'cargo test', description: '运行队列测试' } }] },
          },
        ]);
        writeFileSync(
          join(subDir, 'agent-bg2.meta.json'),
          JSON.stringify({ agentType: 'Plan', description: '核对发送队列状态', toolUseId: 'toolu_bg2', requestShape: 'background' }),
        );
      }
      assistant([
        { type: 'tool_use', id: 'toolu_bg1', name: 'Agent', input: { description: '排查子代理列表', subagent_type: 'Explore', run_in_background: true } },
        { type: 'tool_use', id: 'toolu_bg2', name: 'Agent', input: { description: '核对发送队列状态', subagent_type: 'Plan', run_in_background: true } },
      ]);
      user([
        { type: 'tool_result', tool_use_id: 'toolu_bg1', content: 'Async agent launched successfully.' },
        { type: 'tool_result', tool_use_id: 'toolu_bg2', content: 'Async agent launched successfully.' },
      ]);
      say('已启动两个后台子代理。');
      endTurn();
      return;
    }
    if (cue.includes('完成子代理')) {
      const subDir = claudeSubagentDir();
      if (subDir) {
        const nowIso = new Date().toISOString();
        writeSubagentLines(subDir, 'bg1', [
          { type: 'user', isSidechain: true, timestamp: nowIso, message: { content: [{ type: 'tool_result', tool_use_id: 'st1', content: 'app/lib/logic/subagents.dart' }] } },
          { type: 'assistant', isSidechain: true, timestamp: nowIso, message: { content: [{ type: 'tool_use', id: 'st1_end', name: 'SubagentHandback', input: { message: '已确认子代理列表资料与右侧栏同步。' } }] } },
          { type: 'user', isSidechain: true, toolEndsTurn: true, timestamp: nowIso, message: { content: [{ type: 'tool_result', tool_use_id: 'st1_end', content: 'ok' }] } },
        ]);
      }
      return;
    }
    if (cue.includes('结束工作')) {
      user([{ type: 'tool_result', tool_use_id: 'forever', content: 'done' }]);
      user(text);
      say('当前工作已完成。');
      endTurn();
      return;
    }
    if (cue.includes('FAKE_INIT_SESSION')) {
      user(text);
      endTurn();
      return;
    }
    if (slow) await sleep(2200);
    user(text);
    registry('busy');
    if (cue.includes('一直工作')) {
      // 照真實 Claude Code 的格式（testdata/2.1.321.jsonl L2-L3、2.1.347.jsonl L20-L21）：同一則訊息的每個區塊
      // 各寫一行、共用 message.id，stop_reason 都是 tool_use。先寫一句旁白，再寫 tool_use；後端不把工具前的旁白
      // 當成這一輪的結論。
      const msgId = `msg_${randomUUID().slice(0, 12)}`;
      say('开始执行长时间命令。', { id: msgId, stopReason: 'tool_use' });
      assistant([{ type: 'tool_use', id: 'forever', name: 'Bash', input: { command: 'sleep 3600', description: '长时间运行' } }], {
        id: msgId,
        stopReason: 'tool_use',
      });
      return;
    }
    if (cue.includes('背景通知')) {
      // 一輪做完之後才到背景命令的通知（照 2.1.347 的寫法：turn_duration 之後一則 <task-notification> 的 user），
      // CLI 被叫醒接著做一步、再回覆一次。訊息裡帶「背景通知 N」時，通知在回覆之後 N 秒才到（預設 2 秒）。
      const delay = Number(/背景通知\s*(\d+)/.exec(text)?.[1] ?? 2) * 1000;
      assistant([{ type: 'tool_use', id: 'bg_start', name: 'Bash', input: { command: 'npm test', description: '在背景运行测试', run_in_background: true } }], {
        stopReason: 'tool_use',
      });
      user([{ type: 'tool_result', tool_use_id: 'bg_start', content: 'Command running in background with ID: b1. Output is being written to: /tmp/b1.output' }]);
      say('第一次回复：测试已在背景运行，完成后会收到通知。');
      endTurn();
      await sleep(delay);
      registry('busy');
      user(
        '<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>bg_start</tool-use-id>\n<status>completed</status>\n<summary>Background command "在背景运行测试" completed (exit code 0)</summary>\n</task-notification>',
      );
      assistant([{ type: 'tool_use', id: 'bg_read', name: 'Read', input: { file_path: '/tmp/b1.output' } }], { stopReason: 'tool_use' });
      user([{ type: 'tool_result', tool_use_id: 'bg_read', content: '12 passed' }]);
      say('第二次回复：背景测试已全部通过。');
      endTurn();
      return;
    }
    const askLine = text.split('\n').find((line) => line.includes('FAKE_ASK_QUESTION:'));
    if (askLine || cue.includes('提问卡')) {
      let input = {
        questions: [
          {
            header: '支持范围',
            question: '需要支持 Windows 10 吗？',
            multiSelect: false,
            options: [
              { label: 'Windows 10 和 11', description: '同时支持两个系统版本，安装测试覆盖两者' },
              { label: '仅 Windows 11', description: '仅支持 Windows 11，减少兼容测试范围' },
            ],
          },
        ],
      };
      if (askLine) {
        try {
          const parsed = JSON.parse(askLine.slice(askLine.indexOf('FAKE_ASK_QUESTION:') + 'FAKE_ASK_QUESTION:'.length).trim());
          if (Array.isArray(parsed?.questions) && parsed.questions.length > 0) input = parsed;
        } catch {}
      }
      const askMsgId = `msg_${randomUUID().slice(0, 12)}`;
      say('请确认方案选项。', { id: askMsgId, stopReason: 'tool_use' });
      assistant([{ type: 'tool_use', id: 'askq', name: 'AskUserQuestion', input }], { id: askMsgId, stopReason: 'tool_use' });
      registry('waiting');
      runPermissionHook(
        claudeHook,
        {
          session_id: id,
          transcript_path: file,
          cwd,
          permission_mode: 'default',
          hook_event_name: 'PermissionRequest',
          tool_name: 'AskUserQuestion',
          tool_input: input,
        },
        (out) => {
          registry('busy');
          user([{ type: 'tool_result', tool_use_id: 'askq', content: out || 'answered' }]);
          say('已收到决定，继续推进。');
          endTurn();
        },
      );
      return;
    }
    if (cue.includes('等你')) {
      const cmdMatch = /FAKE_BASH_COMMAND:([^\r\n]+)/.exec(text);
      const customCmd = cmdMatch ? cmdMatch[1].trim() : '';
      const input = {
        command: customCmd || 'scripts/release.sh --dry-run',
        description: customCmd ? '执行完整回归与产物审计命令' : '执行发布脚本（试运行）',
      };
      const waitMsgId = `msg_${randomUUID().slice(0, 12)}`;
      say('需要执行发布脚本。', { id: waitMsgId, stopReason: 'tool_use' });
      assistant([{ type: 'tool_use', id: 'ask', name: 'Bash', input }], { id: waitMsgId, stopReason: 'tool_use' });
      registry('waiting');
      runPermissionHook(
        claudeHook,
        {
          session_id: id,
          transcript_path: file,
          cwd,
          permission_mode: 'default',
          hook_event_name: 'PermissionRequest',
          tool_name: 'Bash',
          tool_input: input,
        },
        (out) => {
          registry('busy');
          user([{ type: 'tool_result', tool_use_id: 'ask', content: out ? 'done' : 'denied' }]);
          say('已执行。');
          endTurn();
        },
      );
      return;
    }
    const writeLine = text.split('\n').find((line) => line.includes('FAKE_WRITE_FILE:'));
    if (writeLine) {
      const name = writeLine.slice(writeLine.indexOf('FAKE_WRITE_FILE:') + 'FAKE_WRITE_FILE:'.length).trim();
      if (name && !name.includes('/') && !name.includes('\\')) {
        writeFileSync(join(cwd, name), `edited by fake claude at ${Date.now()}\n`);
      }
      await sleep(1800);
      say(`已修改 ${name || '文件'}。`);
      endTurn();
      return;
    }
    await sleep(500);
    say(`已处理：${text.slice(0, 40)}`);
    endTurn();
    return;
  }

  if (kind === 'codex') {
    if (cue.includes('FAKE_INIT_SESSION')) {
      ensureCodexRollout();
      const turnId = `turn-${++codexTurnSeq}`;
      codexWrite('event_msg', { type: 'task_started', turn_id: turnId });
      codexWrite('event_msg', { type: 'user_message', message: text });
      codexWrite('response_item', {
        type: 'message',
        role: 'user',
        content: [{ type: 'input_text', text }],
      });
      codexWrite('event_msg', { type: 'task_complete', turn_id: turnId });
      codexSignal('done');
      return;
    }
    ensureCodexRollout();
    if (slow) await sleep(2200);
    const turnId = `turn-${++codexTurnSeq}`;
    codexWrite('event_msg', { type: 'task_started', turn_id: turnId });
    codexWrite('event_msg', { type: 'user_message', message: text });
    codexWrite('response_item', {
      type: 'message',
      role: 'user',
      content: [{ type: 'input_text', text }],
    });
    codexSignal('working');
    if (cue.includes('一直工作')) {
      process.stdout.write('\r\n• Working (sleep 3600)\r\n');
      return;
    }
    if (cue.includes('额度用完')) {
      // 照真實 rollout 的 token_count：主要時間窗用到 100%，三小時後重設；這一輪停在這裡，沒有結論。
      codexWrite('event_msg', {
        type: 'token_count',
        rate_limits: {
          limit_id: 'codex',
          primary: { used_percent: 100, window_minutes: 300, resets_at: Math.floor(Date.now() / 1000) + 3 * 3600 },
        },
      });
      codexWrite('event_msg', { type: 'task_complete', turn_id: turnId });
      codexSignal('done');
      return;
    }
    if (cue.includes('等你')) {
      const cmdMatch = /FAKE_BASH_COMMAND:([^\r\n]+)/.exec(text);
      const customCmd = cmdMatch ? cmdMatch[1].trim() : '';
      const input = {
        command: customCmd || 'scripts/release.sh --dry-run',
        description: customCmd ? '执行完整回归与产物审计命令' : '执行发布脚本（试运行）',
      };
      codexSignal('blocked', ':kind=permission');
      process.stdout.write('\r\nApprove running scripts/release.sh --dry-run?\r\n');
      runPermissionHook(
        codexHook,
        {
          session_id: codexThreadId,
          transcript_path: codexRollout,
          turn_id: turnId,
          cwd,
          hook_event_name: 'PermissionRequest',
          tool_name: 'Bash',
          tool_input: input,
        },
        (out) => {
          codexSignal('working');
          const reply = out.includes('allow') ? '已执行。' : '已按决定取消。';
          codexWrite('response_item', {
            type: 'message',
            role: 'assistant',
            content: [{ type: 'output_text', text: reply }],
          });
          codexWrite('event_msg', { type: 'task_complete', turn_id: turnId });
          process.stdout.write(`\r\n${reply}\r\n› `);
          codexSignal('done');
        },
      );
      return;
    }
    await sleep(500);
    const reply = `已处理：${text.slice(0, 40)}`;
    codexWrite('response_item', {
      type: 'message',
      role: 'assistant',
      content: [{ type: 'output_text', text: reply }],
    });
    codexWrite('event_msg', { type: 'agent_message', message: reply });
    codexWrite('event_msg', { type: 'task_complete', turn_id: turnId });
    process.stdout.write(`\r\n${reply}\r\n› `);
    codexSignal('done');
    return;
  }

  if (kind === 'agy') {
    if (cue.includes('FAKE_INIT_SESSION')) {
      agyWrite({ source: 'USER_EXPLICIT', type: 'USER_INPUT', content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>` });
      status('idle');
      return;
    }
    if (cue.includes('一直工作')) {
      agyWrite({ source: 'USER_EXPLICIT', type: 'USER_INPUT', content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>` });
      status('tool_use');
      process.stdout.write('\r\n● Running sleep 3600\r\n');
      return;
    }
    if (cue.includes('等你')) {
      status('tool_use', { tool_confirmation_pending: true });
      process.stdout.write('\r\nRun this command?\r\n> 1. Yes\r\n  2. No\r\n');
      return;
    }
    if (slow) await sleep(2200);
    agyWrite({ source: 'USER_EXPLICIT', type: 'USER_INPUT', content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>` });
    status('tool_use');
    await sleep(400);
    const reply = `已处理：${text.slice(0, 40)}`;
    agyWrite({ source: 'MODEL', type: 'PLANNER_RESPONSE', model: agyModelArg || 'demo', content: reply });
    process.stdout.write(`\r\n${reply}\r\n> `);
    status('idle');
    return;
  }
  process.stdout.write(`\r\n已处理：${text.slice(0, 40)}\r\n> `);
}

// 若 $CLAUDE_CONFIG_DIR/trust-once 存在（供預覽腳本模擬首次啟動資料夾信任畫面），先顯示信任畫面、等回車後再就緒。
let waitingTrust = false;
const trustMarker = kind === 'claude' && config ? join(config, 'trust-once') : null;
if (trustMarker && existsSync(trustMarker)) {
  try {
    unlinkSync(trustMarker);
  } catch {}
  waitingTrust = true;
  process.stdout.write(
    `Accessing workspace: ${cwd}\r\n\u276f Yes, I trust this folder\r\n  No, exit\r\nEnter to confirm \u00b7 Esc to cancel\r\n`,
  );
} else {
  registry('idle');
  status('idle');
  if (kind === 'agy') {
    // 啟動瞬間 statusLine 可能早於後端記下 created_at；補送一次確保被視為本次會話的最新狀態。
    setTimeout(() => {
      if (agyLastState) status(agyLastState, agyLastExtra);
    }, 500);
  }
  process.stdout.write(
    kind === 'agy' ? 'Antigravity CLI\r\n? for shortcuts\r\n> ' : kind === 'codex' ? 'OpenAI Codex\r\n› ' : 'Claude Code ready\r\n❯ ',
  );
  codexSignal('idle');
}

// 送進終端的字：括號貼上的記號拿掉；停 0.8 秒沒有新字才算一則（跟真的 CLI 一樣等回車後處理）。
let buffer = '';
let timer = null;
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  if (waitingTrust) {
    if (chunk.includes('\r') || chunk.includes('\n')) {
      waitingTrust = false;
      registry('idle');
      process.stdout.write('\r\nClaude Code ready\r\n\u276f ');
    }
    return;
  }
  buffer += chunk;
  clearTimeout(timer);
  timer = setTimeout(() => {
    let text = buffer.replace(/\x1b\[20[01]~/g, '').trim();
    // Claude Code 2.1.347 收到貼上時悄悄刪掉看不見的字元（零寬空格、方向控制、軟連字號、BOM…），紀錄裡的文字與送出時不同。
    if (kind === 'claude') text = text.replace(/[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFEFF]/g, '');
    buffer = '';
    if (text) handle(text);
  }, 800);
});
// 保留 codexRolloutFd 的參考避免被 GC 關閉（僅在進程結束時由作業系統關閉）。
void codexRolloutFd;
setInterval(() => {}, 60_000);
