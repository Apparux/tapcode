// 預覽用的假 Claude Code（合成內容，不連任何模型）：
// - 開頭寫一輪做完的對話（你的訊息、一步「运行测试」、一段 Markdown 回覆），登記成 idle。
// - 收到一則訊息：寫進紀錄，回「收到：…」。
// - 訊息裡有「安装依赖」：照真的 CLI 的做法呼叫 Tap-Code 掛的 PermissionRequest hook（--settings 裡的命令），
//   等使用者在 App 上允許或拒絕，再照結果回覆。hook 的命令與結果記在 $CLAUDE_CONFIG_DIR/events.log。
// - 訊息裡有「格式示例」：回一份涵蓋各種 Markdown 元素的回覆（MARKDOWN_SAMPLE），量網頁端的回覆排版用。
// - 訊息裡有「公式与图表」：回程式碼、公式與 Mermaid 圖表（PLUGIN_SAMPLE），驗收插件的畫法用。
// - 訊息裡有「写网页」：用 Write 寫一頁 report.html（有頁面報錯），驗收寫出網頁那一步的「标注」與 HTML 檔的標注。
// - 照真的 Claude Code 2.1.321 畫輸入框與提示列：最下面一列是審批模式（「⏸ manual mode on (shift+tab to cycle)」），
//   Shift+Tab 照它的順序輪換（Manual → Accept edits → Plan mode → Auto mode）；換了的模式寫進下一則訊息的紀錄。
// - /model <別名>：對話中途先開「Switch model?」的確認選單（方向鍵、回車、Esc）；/effort <等級>、/fast on|off 直接換。
//   模型、強度、速度照真的那樣交給 Tap-Code 掛的 statusLine 命令（--settings 裡的），選項列照它顯示。
//   收到的命令與按鍵記在 events.log。
// - 訊息裡有「额度」：之後交給 statusLine 命令的資料帶上方案額度（5 小時 37%、本週 12%，跟 app/tool/spec/measure.mjs
//   的 quota-* 情境同一份數字），狀態列的「整体状况」才有額度與它旁邊的「i」可看。額度是整個帳號共用的：測試後端
//   記下之後（約 20 秒內）每個會話的狀態列都有，量狀態列的情境會跟著變；重開測試後端才清掉。
// - 訊息裡有「终端确认」：不經審批 hook，照沒掛 hook 時那樣在終端裡問要不要執行（「Do you want to proceed?」的選單，
//   方向鍵、回車、Esc），紀錄裡先寫那一步的工具呼叫（還沒有結果）。等你的卡片寫出它在做什麼、把選單列成按鈕。
// - 訊息裡有「大量输出」：在終端裡畫約 8 MB 反覆重畫的畫面（框線、顏色、中文、轉圈的狀態列，跟真的 CLI 一樣一直移游標
//   重畫），後端留的回放到上限（8 MB），驗收切到終端與背景補齊用；畫完照常回到輸入框。
// - 訊息裡有「读不到的菜单」：在終端裡開一個沒有編號的選單（「Choose a theme」，方向鍵、回車、Esc），回報在等你；
//   Tap-Code 讀不到這種選單，對話視圖照網頁端露出下半部的小終端（peek），驗收小終端與「切到终端」用。
// - /rewind：照真的 Claude Code 列出這段對話裡你的每一則訊息（由舊到新、沒有編號，游標「❯」從最新的那則開始，方向鍵移動、
//   Esc 關掉），回車後是動作選單（Restore code and conversation、Restore conversation、Restore code、Summarize from here、
//   Never mind；方向鍵、回車，Esc 或 Never mind 回到清單）。恢復對話、從這裡總結的，把那則訊息放回輸入框（真的 CLI 會
//   這樣）；輸入框有字時連按兩下 Esc 清空。只畫畫面、記在 events.log，不改紀錄。驗收收尾列「更多」的「回到这一轮之前」。
// - 工作中又送進來的訊息（⚡ 插入当前回合）：這一步不呼叫工具，照真的 Claude Code 等這一輪結束、改成新的一輪送出
//   （events.log 記 steer）。訊息裡有「慢」的那一輪 60 秒，寫了「N 秒」照它（驗收待插入的氣泡與「插入前这一轮已经结束」）。
// - 訊息裡有「卡在输入框」（或 stuck in input，Mac 的整合測試只打得出英文）：第一下回車沒收到（像真的 CLI 吃掉太快的回車，
//   events.log 記 held-enter），字留在輸入框裡，再按一次回車才送出（驗收「这条消息还在 … 的输入框里，没有送出」與
//   「按回车送出」）。
// - 訊息裡有「先说明再问我」（或 ask with lead，Mac 的整合測試只打得出英文）：提問前先寫一段 Markdown 的說明
//   （LEAD_SAMPLE）：終端照真的那樣畫「● 」開頭、縮排兩格的說明，下面是橫線與第一題的題目；掛著 MessageDisplay hook
//   （--settings 裡的）時照真的 Claude Code 2.1.310 一段一段把原文交給它（後端放在提問的 `lead`），再發提問。回答之後
//   才把說明寫進紀錄（真的 CLI 也是），驗收提問卡上的「提问前的说明」。
// - 訊息裡有「计划审批」（或 plan approval）：照計畫模式交出計畫（ExitPlanMode，PLAN_SAMPLE）等你批准，驗收審批卡片
//   照正文畫的計畫。
// - 啟動參數有 `--fake-trust`：照真的 Claude Code 2.1.308 先問要不要信任這個資料夾（程序登記之前，畫面照
//   server/src/harness/claude/startup.rs 記下的那一份：「No, exit」在上、「Yes, I trust this folder」在下），信任了
//   才寫第一輪、登記程序；選「No, exit」就結束。開法：POST /api/v1/sessions 的 args 給 ["--fake-trust"]。
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { normal, tall, wide } from './png.mjs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { spawn } from 'node:child_process';

const args = process.argv.slice(2);
if (args.includes('--version')) {
  console.log('2.1.321 (Claude Code)');
  process.exit(0);
}
const pick = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const id = pick('--session-id') ?? pick('--resume');
const config = process.env.CLAUDE_CONFIG_DIR;
const cwd = process.cwd();
const directory = join(config, 'projects', cwd.replace(/[^A-Za-z0-9]/g, '-'));
mkdirSync(directory, { recursive: true });
mkdirSync(join(config, 'sessions'), { recursive: true });
const file = join(directory, `${id}.jsonl`);
const log = (event) => appendFileSync(join(config, 'events.log'), `${JSON.stringify(event)}\n`);
let parent = null;
const entry = (fields) => {
  const uuid = randomUUID();
  appendFileSync(file, JSON.stringify({ parentUuid: parent, isSidechain: false, cwd, sessionId: id, version: '2.1.321', uuid, timestamp: new Date().toISOString(), ...fields }) + '\n');
  parent = uuid;
};
// 會話的設定：審批模式、模型、強度、快速模式。
const MODES = ['default', 'acceptEdits', 'plan', 'auto'];
const FOOTER = { default: '⏸ manual mode on', acceptEdits: '⏵⏵ accept edits on', plan: '⏸ plan mode on', auto: '⏵⏵ auto mode on' };
const MODELS = { opus: ['claude-opus-5-5', 'Opus 5.5'], sonnet: ['claude-sonnet-5-5', 'Sonnet 5.5'], haiku: ['claude-haiku-5-5', 'Haiku 5.5'], fable: ['claude-fable-5-2', 'Fable 5.2'] };
const state = { mode: 'default', model: 'opus', effort: 'medium', fast: false };
// 你送出的每一則訊息（/rewind 的清單照它列）。
const prompts = [];
const user = (text) => {
  prompts.push(text);
  entry({ type: 'user', permissionMode: state.mode, message: { role: 'user', content: text } });
};
const reply = (content) => entry({ type: 'assistant', message: { role: 'assistant', model: MODELS[state.model][0], id: randomUUID(), content, usage: { input_tokens: 900, output_tokens: 40 } } });
const registry = (status, extra = {}) =>
  writeFileSync(join(config, 'sessions', `${process.pid}.json`), JSON.stringify({ pid: process.pid, sessionId: id, cwd, startedAt: Date.now(), status, statusUpdatedAt: Date.now(), kind: 'interactive', ...extra }));

// Tap-Code 掛的審批 hook 與 statusLine 命令（--settings 是 JSON 或檔案路徑）。
let hook = null;
let statusCommand = null;
// MessageDisplay hook（提問前的說明；設定裡關掉時沒有）。
let displayCommand = null;
try {
  const raw = pick('--settings');
  const settings = raw ? JSON.parse(raw.trim().startsWith('{') ? raw : readFileSync(raw, 'utf8')) : {};
  hook = settings?.hooks?.PermissionRequest?.[0]?.hooks?.[0]?.command ?? null;
  statusCommand = settings?.statusLine?.command ?? null;
  displayCommand = settings?.hooks?.MessageDisplay?.[0]?.hooks?.[0]?.command ?? null;
} catch {}
// 照真的那樣把模型、強度、速度交給 statusLine 命令（Tap-Code 存起來，選項列照它顯示）。
const statusLine = () => {
  if (!statusCommand) return;
  const child = spawn('sh', ['-c', statusCommand], { stdio: ['pipe', 'ignore', 'ignore'] });
  const limits = state.limits ? { rate_limits: state.limits } : {};
  child.stdin.end(JSON.stringify({ session_id: id, model: { id: MODELS[state.model][0], display_name: MODELS[state.model][1] }, effort: { level: state.effort }, fast_mode: state.fast, version: '2.1.321', ...limits }));
};
log({ event: 'start', hook: !!hook, display: !!displayCommand });

// 開頭那一輪做完的對話，接著登記程序（問要不要信任資料夾時，信任了才做）。
const begin = () => {
  user('跑一下测试，看看哪里有问题');
  const tool = `toolu_${randomUUID().slice(0, 8)}`;
  reply([{ type: 'tool_use', id: tool, name: 'Bash', input: { command: 'npm test', description: '运行测试' } }]);
  entry({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: tool, content: '12 passed, 1 failed' }] }, toolUseResult: { stdout: '12 passed, 1 failed', stderr: '', interrupted: false } });
  reply([{ type: 'text', text: '测试结果：\n\n- **12 项通过**\n- 1 项失败：`login.test.ts`\n\n```ts\nexpect(token).toBeDefined();\n```\n\n需要我修复吗？' }]);
  registry('idle');
};
// 啟動時問要不要信任這個資料夾（`--fake-trust`）：游標在哪一項。
let trusting = args.includes('--fake-trust') ? { cursor: 0 } : null;
const drawTrust = () => {
  const lines = [
    ' Accessing workspace:',
    '',
    ` ${cwd}`,
    '',
    " Claude Code'll be able to read, edit, and execute files here.",
    '',
    ` ${trusting.cursor === 0 ? '❯' : ' '} No, exit`,
    ` ${trusting.cursor === 1 ? '❯' : ' '} Yes, I trust this folder`,
    '',
    ' Enter to confirm · Esc to cancel',
  ];
  process.stdout.write('\x1b[H\x1b[2J' + lines.join('\r\n'));
};
if (!trusting) begin();

// 訊息裡有「问我」：照真的 CLI 的 AskUserQuestion 發一個提問（一題單選、一題多選）。
const QUESTIONS = [
  { question: '用哪个数据库？', header: '数据库', multiSelect: false, options: [{ label: 'SQLite', description: '单文件，部署简单' }, { label: 'Postgres', description: '功能完整，需要另外部署' }] },
  { question: '要哪些功能？', header: '功能', multiSelect: true, options: [{ label: '登录', description: '账号与密码' }, { label: '导出', description: '导出为 CSV' }, { label: '搜索' }] },
];
// 「先说明再问我」提問前寫的說明：粗體、清單、行內程式碼（路徑）、連結、表格、程式碼區塊。app/test/ask_lead_markdown_test.dart
// 的 `lead` 用同一份，改了兩邊一起改。
const LEAD_SAMPLE = `先比较两种做法，再决定用哪个数据库：

- **SQLite**：单文件，改动集中在 \`server/src/db.rs\`
- **Postgres**：功能完整，需要另外部署，见[部署说明](https://example.com/deploy)

| 方案 | 迁移 |
| --- | --- |
| SQLite | 不需要 |
| Postgres | 需要 |

\`\`\`sh
cargo test -p server
\`\`\``;
// 「计划审批」交出的計畫（ExitPlanMode）：app/test/ask_lead_markdown_test.dart 的 `plan` 用同一份。
const PLAN_SAMPLE = `## 修好登录

1. 在 \`src/login.ts\` 检查 **密码** 是否为空
2. 补上测试

\`\`\`ts
if (!password) throw new Error('需要密码');
\`\`\``;
const LEAD_ASK = /先说明再问我|ask with lead/;
const PLAN_ASK = /计划审批|plan approval/;
// 提問時終端上那一塊（見 draw）：說明與第一題的題目。
let leadShown = null;
// 照真的 Claude Code 把說明的原文一段一段交給 MessageDisplay hook（async，一段一個程序），都交完再往下。
const display = (text, prompt) =>
  new Promise((resolve) => {
    if (!displayCommand) return resolve();
    const message = `msg_${randomUUID().slice(0, 8)}`;
    const parts = text.match(/[\s\S]{1,60}/g) ?? [];
    let left = parts.length;
    parts.forEach((delta, index) => {
      const child = spawn('sh', ['-c', displayCommand], { stdio: ['pipe', 'ignore', 'ignore'] });
      child.on('close', () => {
        if (--left === 0) resolve();
      });
      child.stdin.end(JSON.stringify({ session_id: id, transcript_path: file, cwd, hook_event_name: 'MessageDisplay', prompt_id: prompt, turn_id: `turn_${prompt.slice(0, 8)}`, message_id: message, index, final: index === parts.length - 1, delta }));
    });
    log({ event: 'display', parts: parts.length });
  });
const ask = (text) =>
  new Promise(async (resolve) => {
    if (!hook) return resolve('没有挂审批 hook');
    const lead = LEAD_ASK.test(text);
    const plan = !lead && PLAN_ASK.test(text);
    const asking = text.includes('问我') || lead;
    const prompt = randomUUID();
    if (lead) {
      leadShown = { lead: LEAD_SAMPLE, question: QUESTIONS[0].question };
      draw();
      await display(LEAD_SAMPLE, prompt);
    }
    const tool = asking ? { tool_name: 'AskUserQuestion', tool_input: { questions: QUESTIONS } } : plan ? { tool_name: 'ExitPlanMode', tool_input: { plan: PLAN_SAMPLE } } : { tool_name: 'Bash', tool_input: { command: 'npm ci', description: '安装依赖' } };
    registry('waiting', { waitingFor: `approve ${tool.tool_name}` });
    const child = spawn('sh', ['-c', hook], { stdio: ['pipe', 'pipe', 'inherit'] });
    let out = '';
    child.stdout.on('data', (chunk) => (out += chunk));
    child.on('close', () => {
      log({ event: 'decided', out: out.slice(0, 400) });
      let behavior = '';
      let answers = null;
      try {
        const decision = JSON.parse(out)?.hookSpecificOutput?.decision;
        behavior = decision?.behavior ?? '';
        answers = decision?.updatedInput?.answers ?? null;
      } catch {}
      // 回答之後才把提問前的說明寫進紀錄（真的 Claude Code 也是）。
      if (lead) {
        leadShown = null;
        reply([{ type: 'text', text: LEAD_SAMPLE }]);
      }
      if (asking) return resolve(behavior === 'allow' && answers ? `你的回答：${Object.entries(answers).map(([q, a]) => `${q} ${a}`).join('；')}` : `没有回答（${behavior || out.slice(0, 60)}）`);
      if (plan) return resolve(behavior === 'allow' ? '已确认计划，开始修改。' : behavior === 'deny' ? '计划未采用。' : `审批没有结果：${out.slice(0, 80)}`);
      resolve(behavior === 'allow' ? '已允许，依赖安装完成。' : behavior === 'deny' ? '已拒绝，没有安装依赖。' : `审批没有结果：${out.slice(0, 80)}`);
    });
    child.stdin.end(JSON.stringify({ hook_event_name: 'PermissionRequest', session_id: id, transcript_path: file, cwd, permission_mode: 'default', ...(lead ? { prompt_id: prompt } : {}), ...tool }));
  });

// 「格式示例」的回覆：段落、粗體（含「**原因：**接着」這種全形標點結尾的）、斜體、刪除線、行內程式碼與檔案路徑、
// h1–h5、巢狀的清單、兩位數編號的有序清單、引用、程式碼區塊（含要換行的長行）、表格（含靠右的欄與要換行的長格）、
// 分隔線、https:// 與 file:// 連結。app/test/markdown_test.dart 的截圖用同一份，改了兩邊一起改。
const MARKDOWN_SAMPLE = `# 格式示例

这是一段正文：**粗体**、*斜体*、~~删除线~~与行内代码 \`npm test\`。**原因：**接着写原因，全角标点结尾的粗体照样生效。

## 文件与链接

- 入口在 \`web/src/App.tsx\`，后端在 \`server/src/main.rs:42\`。
- \`process.env\` 是代码，不是文件。
- 文档见 https://example.com/docs
- 计划写在 [plan.md](file:///tmp/plan.md)，代码在 [Tap-Code](https://github.com/tapaixx/tapcode)。
  - 第二层的圆点
    - 第三层的圆点

### 发布步骤

1. 拉取最新代码
2. 安装依赖
   - 先清除缓存
   - 再执行 \`npm ci\`
3. 运行测试
4. 构建前端
5. 构建后端
6. 打包
7. 上传
8. 生成说明
9. 通知测试
10. 等待确认
11. 发布正式版
12. 归档

#### 引用

> 引用的文字：这一段是引用，
> 第二行接在后面。

##### 代码

\`\`\`ts
// 登录：去掉名字前后的空格
export function login(name: string) {
  const message = '这一行很长，用来看代码块在手机上怎么换行：超过宽度就折到下一行';
  return name.trim();
}
\`\`\`

| 文件 | 改动 | 说明 |
| --- | ---: | --- |
| \`web/src/App.tsx\` | +12 | 登录页的入口 |
| \`server/src/main.rs\` | -3 | 删除不再使用的路由，顺便整理错误信息与日志的格式 |

---

最后一段：**完成**，详情见 [发布说明](https://example.com/release)。`;

// 「公式与图表」的回覆：插件（代码高亮、图表与公式）畫的東西：幾種語言的程式碼區塊、diff、行內與單獨成段的公式、金額
// （不算公式）、Mermaid 的流程圖與時序圖、寫法有誤的 Mermaid。驗收插件開關與 Dart 版的畫法用。
const PLUGIN_SAMPLE = `## 代码

\`\`\`ts
export function login(name: string): string {
  // 去掉名字前后的空格
  return name.trim();
}
\`\`\`

\`\`\`python
def greet(name: str = "世界") -> str:
    return f"你好，{name}"  # 注释
\`\`\`

\`\`\`diff
- 旧的一行
+ 新的一行
\`\`\`

## 公式

质能方程 $E=mc^2$ 写在句子里；价格是 $5 和 $10，不算公式。单独成段的：

$$
\\int_0^1 x^2\\,dx = \\frac{1}{3}
$$

## 图表

\`\`\`mermaid
graph TD
  A[收到需求] --> B{要改接口吗}
  B -->|是| C[先改后端]
  B -->|否| D[只改页面]
  C --> E[两边一起测试]
  D --> E
\`\`\`

\`\`\`mermaid
sequenceDiagram
  participant 手机
  participant 后端
  手机->>后端: 发送消息
  后端-->>手机: 回复
\`\`\`

写法有误的图表：

\`\`\`mermaid
graph TD
  A[没有结尾 --> B
\`\`\``;

let typed = '';
// 「卡在输入框」：第一下回車沒收到的那一則（同一則再按一次才送出）。
let held = '';
let lastEscape = 0;
let busy = false;
// 開著的選單（「Switch model?」「Do you want to proceed?」）：選項與游標。
let menu = null;
let said = '';
// 畫輸入框、提示列（或選單）：整個畫面重畫。
const draw = () => {
  const rule = '─'.repeat(60);
  const lines = ['Claude Code（预览）', '', said];
  if (menu?.kind === 'picker') {
    // 不帶參數的 /model：照真的 2.1.321 的「Select model」（目前那一項打勾，可以按 s 只用于这个会话）。
    lines.push('▔'.repeat(60), '   Select model', '   Switch between Claude models. Your pick becomes the default for new sessions.', '');
    PICKER.forEach(([alias, label, note], index) => lines.push(` ${index === menu.cursor ? '❯' : ' '} ${index + 1}. ${label}${alias === state.model ? ' ✔' : ''}  ${note}`));
    lines.push('', `   ● ${state.effort[0].toUpperCase()}${state.effort.slice(1)} effort ←/→ to adjust`, '', '   Enter to set as default · s to use this session only · Esc to cancel');
  } else if (menu?.kind === 'proceed') {
    // 沒掛審批 hook 時的權限選單：上面是命令與說明，下面三項（允許、允許並記住、不要並說明）。
    lines.push(rule, ' Bash command', '', ...menu.command.split('\n').map((line) => `   ${line}`), `   ${menu.description}`, '', ' Do you want to proceed?');
    menu.items.forEach((item, index) => lines.push(` ${index === menu.cursor ? '❯' : ' '} ${index + 1}. ${item}`));
    lines.push('', ' Esc to cancel · Tab to amend');
  } else if (menu?.kind === 'rewind') {
    // /rewind 的訊息清單：沒有編號，游標「❯」在那則訊息上，下面一行寫這一輪改了什麼；最新的那則下面多一行「(current)」。
    lines.push('▔'.repeat(60), '   Rewind', '');
    menu.items.forEach((item, index) => {
      lines.push(`   ${index === menu.cursor ? '❯' : ' '} ${item.split('\n')[0].slice(0, 40)}`, '     No code changes');
      if (index === menu.items.length - 1) lines.push('     (current)');
    });
    lines.push('', '   Enter to continue · Esc to exit');
  } else if (menu?.kind === 'rewind-action') {
    lines.push('▔'.repeat(60), '   Rewind', '', `   Restore the code and/or conversation to the point before ${menu.prompt.split('\n')[0].slice(0, 30)}`, '');
    menu.items.forEach((item, index) => lines.push(`   ${index === menu.cursor ? '❯' : ' '} ${index + 1}. ${item}`));
    lines.push('', '   Enter to continue · Esc to go back');
  } else if (menu?.kind === 'theme') {
    // 沒有編號的選單（讀不到，見檔頭）：游標「❯」後面直接是名稱。
    lines.push(rule, ' Choose a theme', ' The theme applies to this terminal only.', '');
    menu.items.forEach((item, index) => lines.push(` ${index === menu.cursor ? '❯' : ' '} ${item}`));
    lines.push('', ' ↑/↓ to select · Enter to confirm · Esc to cancel');
  } else if (leadShown) {
    // 提問前的說明（「● 」開頭、後面縮排兩格），接著提問表單上緣的橫線與第一題的題目（web/src/askLead.ts 照這個讀）。
    const [first, ...rest] = leadShown.lead.split('\n');
    lines.push(`● ${first}`, ...rest.map((line) => (line ? `  ${line}` : '')), '', rule, ` ${leadShown.question}`);
  } else if (menu) {
    lines.push(rule, '  Switch model?', '  Your next response will be slower and use more tokens', '', `  This conversation is cached for the current model. Switching to ${MODELS[menu.target][1]} means the full history gets re-read.`, '');
    menu.items.forEach((item, index) => lines.push(`  ${index === menu.cursor ? '❯' : ' '} ${index + 1}. ${item}`));
  } else {
    lines.push(rule, `❯ ${typed}`, rule, `  ${FOOTER[state.mode]} (shift+tab to cycle)`);
  }
  process.stdout.write('\x1b[H\x1b[2J' + lines.join('\r\n'));
};
// 「Select model」的項目：別名、名稱、說明。
const PICKER = [
  ['opus', 'Default (recommended)', 'Opus 5.5 · Best for everyday, complex tasks'],
  ['sonnet', 'Sonnet', 'Sonnet 5.5 · Efficient for routine tasks'],
  ['haiku', 'Haiku', 'Haiku 5.5 · Fastest for quick answers'],
  ['fable', 'Fable', 'Fable 5.2 · For the hardest, longest tasks'],
];
const command = (text) => {
  log({ event: 'command', text });
  const [name, value] = text.split(/\s+/);
  if (name === '/rewind') {
    menu = { kind: 'rewind', cursor: Math.max(0, prompts.length - 1), items: [...prompts] };
  } else if (name === '/model' && !value) {
    menu = { kind: 'picker', cursor: Math.max(0, PICKER.findIndex(([alias]) => alias === state.model)), items: PICKER };
    registry('waiting', { waitingFor: 'select' });
  } else if (name === '/model' && MODELS[value]) {
    if (value === state.model) said = `Kept model as ${MODELS[value][1]}`;
    else {
      menu = { target: value, cursor: 0, items: [`Yes, switch to ${MODELS[value][1]}`, 'No, go back'] };
      // 選單開著時跟真的一樣回報在等你（App 照它畫等你的卡片、接手選單）。
      registry('waiting', { waitingFor: 'select' });
    }
  } else if (name === '/effort' && value) {
    state.effort = value === 'auto' ? 'medium' : value;
    said = `Set effort level to ${value}`;
    statusLine();
  } else if (name === '/fast') {
    state.fast = value === 'on';
    said = `Fast mode ${state.fast ? 'ON' : 'OFF'}`;
    statusLine();
  } else said = `Unknown command: ${text}`;
  draw();
};
// 訊息裡有「子代理」：照真的 Claude Code 在 <對話>/subagents/ 開三個子代理（agent-<id>.meta.json 與 .jsonl），
// 每秒寫一則工具呼叫（後端照最後寫入的時間算在跑）；第二個 15 秒後交回結果（最後一則只有字，算做完了），
// 其餘的到主對話停下來為止。主對話裡照真的寫法記三個 Agent 工具呼叫（子代理的 meta 帶 toolUseId 對上），
// 第二個做完時交回它的結果，其餘的在主對話停下來時交回。驗收像素寵物的小幫手與對話裡的子代理卡片。
let helpers = null;
const spawnHelpers = () => {
  const folder = join(directory, id, 'subagents');
  mkdirSync(folder, { recursive: true });
  // 每次開的 ID 都不一樣（同一個 ID 會接在上一次做完的那一行後面，又變回在跑）。
  const tag = Date.now().toString(36);
  const ids = ['a', 'b', 'c'].map((letter) => `pet${tag}${letter}`);
  const line = (agent, content) =>
    appendFileSync(join(folder, `agent-${agent}.jsonl`), JSON.stringify({ type: 'assistant', isSidechain: true, timestamp: new Date().toISOString(), message: { content } }) + '\n');
  const calls = ids.map((agent) => `toolu_${agent}`);
  reply(
    ids.map((agent, index) => ({
      type: 'tool_use',
      id: calls[index],
      name: 'Agent',
      input: { description: `查第 ${index + 1} 部分`, prompt: `查第 ${index + 1} 部分的代码`, subagent_type: index === 2 ? 'general-purpose' : 'Explore' },
    })),
  );
  const result = (index, text) =>
    entry({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: calls[index], content: text }] } });
  ids.forEach((agent, index) => {
    writeFileSync(join(folder, `agent-${agent}.meta.json`), JSON.stringify({ agentType: index === 2 ? 'general-purpose' : 'Explore', description: `查第 ${index + 1} 部分`, toolUseId: calls[index] }));
    line(agent, [{ type: 'tool_use', id: `${agent}-0`, name: 'Grep', input: { pattern: 'x' } }]);
  });
  const started = Date.now();
  let tick = 0;
  let done = false;
  const timer = setInterval(() => {
    tick++;
    for (const agent of ids) {
      if (agent === ids[1] && Date.now() - started > 15000) continue;
      line(agent, [{ type: 'tool_use', id: `${agent}-${tick}`, name: 'Read', input: { file_path: 'a.ts' } }]);
    }
    if (!done && Date.now() - started > 15000) {
      done = true;
      line(ids[1], [{ type: 'text', text: '第 2 部分查完了。' }]);
      result(1, '第 2 部分查完了。');
    }
  }, 1000);
  // 主對話停下來（做完、中斷）：還在跑的子代理也收尾（寫一則只有字的，算做完了）；不然後端在 15 分鐘內一直當它們在跑。
  helpers = () => {
    clearInterval(timer);
    ids.forEach((agent, index) => {
      if (agent === ids[1] && done) return;
      line(agent, [{ type: 'text', text: '已停止。' }]);
      result(index, '已停止。');
    });
  };
};

// 訊息裡有「看图」：照真的 Claude Code 讀三張圖（Read 的結果內嵌圖片），一般、很扁、很長各一張，再回一句。
// 驗收對話裡步驟底下的縮圖與看圖。
const looks = async () => {
  for (const [name, image] of [['screenshot.png', normal], ['banner.png', wide], ['long-page.png', tall]]) {
    const call = `toolu_${randomUUID().slice(0, 8)}`;
    reply([{ type: 'tool_use', id: call, name: 'Read', input: { file_path: join(cwd, name) } }]);
    entry({
      type: 'user',
      message: {
        role: 'user',
        content: [{ type: 'tool_result', tool_use_id: call, content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: image().toString('base64') } }] }],
      },
    });
    await new Promise((r) => setTimeout(r, 200));
  }
  return '看了三张图：一张截图、一张横幅、一张长截图。';
};

// 訊息裡有「配图」：在專案裡寫兩張圖（一般、很扁），回覆用 Markdown 引用它們，另引用一張不存在的圖。驗收回覆裡的
// Markdown 圖片（並排的縮圖、讀不到時寫說明文字）。
const pictures = () => {
  writeFileSync(join(cwd, 'shot.png'), normal());
  writeFileSync(join(cwd, 'banner.png'), wide());
  return '配了两张图：\n\n![截图](shot.png) ![横幅](banner.png)\n\n找不到的图：![流程图](missing.png)';
};

// 訊息裡有「画图」：用 Write 寫一張 SVG（透明底的圖表）與一張 PNG（一般的圖），同一張 SVG 再改一次（縮圖只留最後
// 一次）。驗收步驟底下工具寫入的圖片檔（向量圖襯格子底）。
const CHART = (bars) =>
  `<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200" viewBox="0 0 320 200">` +
  bars.map((h, i) => `<rect x="${20 + i * 60}" y="${180 - h}" width="40" height="${h}" rx="4" fill="#5b5bd6"/>`).join('') +
  `<line x1="10" y1="180" x2="310" y2="180" stroke="#333" stroke-width="2"/></svg>`;
const drawings = async () => {
  for (const [name, body] of [
    ['chart.svg', CHART([60, 120, 90, 150, 40])],
    ['photo.png', normal()],
    ['chart.svg', CHART([80, 140, 110, 170, 60])],
  ]) {
    const call = `toolu_${randomUUID().slice(0, 8)}`;
    const file = join(cwd, name);
    writeFileSync(file, body);
    reply([{ type: 'tool_use', id: call, name: 'Write', input: { file_path: file, content: typeof body === 'string' ? body : '(binary)' } }]);
    entry({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content: `File created successfully at: ${file}` }] } });
    await new Promise((r) => setTimeout(r, 200));
  }
  return '画好了：一张柱状图（SVG）与一张示意图（PNG）。';
};

// 訊息裡有「写网页」：用 Write 在專案裡寫一頁 report.html（標題、兩個按鈕、一段字，載入完 console.error 一條、請求一個
// 不存在的檔；報錯的時間不變，量測與截圖照這兩條），回覆裡提到它。驗收對話裡寫出網頁那一步的「预览」「标注」與 HTML 檔的標注（點元素、框一塊、頁面報錯）。
const REPORT_HTML =
  '<!doctype html>\n<html lang="zh-CN">\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
  '<title>周报</title>\n<style>body{margin:0;padding:24px;font:15px/1.6 sans-serif;color:#222}h1{font-size:28px;margin:0 0 12px}' +
  '.actions{display:flex;gap:12px;margin:16px 0}button{font:inherit;padding:8px 16px;border:1px solid #5b5bd6;border-radius:6px;background:#fff;color:#5b5bd6}' +
  'button.primary{background:#5b5bd6;color:#fff}.card{padding:16px;border-radius:8px;background:#f3f3fb}</style>\n' +
  '<h1 class="title">本周进展</h1>\n<p class="lead">完成登录页与设置页的改版，修复三个已知问题。</p>\n' +
  '<div class="actions"><button class="primary" id="save">保存</button><button class="ghost">取消</button></div>\n' +
  '<section class="card"><h2>下周计划</h2><p>接入支付与消息通知。</p></section>\n' +
  '<script>addEventListener("load",function(){setTimeout(function(){console.error("示例报错：图表数据为空");' +
  'fetch("missing.json").catch(function(){});},300);});</script>\n</html>\n';
const writePage = async () => {
  const call = `toolu_${randomUUID().slice(0, 8)}`;
  const file = join(cwd, 'report.html');
  writeFileSync(file, REPORT_HTML);
  reply([{ type: 'tool_use', id: call, name: 'Write', input: { file_path: file, content: REPORT_HTML } }]);
  entry({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content: `File created successfully at: ${file}` }] } });
  await new Promise((r) => setTimeout(r, 200));
  return '写好了一页周报：`report.html`。';
};

// 訊息裡有「额度」：從現在起 statusLine 帶上方案額度（重置時間只算一次：後端照它認是不是同一個時間窗）。
const reportLimits = () => {
  const now = Math.floor(Date.now() / 1000);
  state.limits ??= {
    five_hour: { used_percentage: 37, resets_at: now + 2 * 3600 + 10 * 60 },
    seven_day: { used_percentage: 12, resets_at: now + 3 * 86400 },
  };
  statusLine();
  return '已回报额度：5 小时 37%，本周 12%。';
};

// 訊息裡有「终端确认」：在終端裡問要不要執行（不經 hook），紀錄裡先寫工具呼叫；選了才寫結果、回覆。
const proceed = () =>
  new Promise((resolve) => {
    const command = 'npm ci \\\n  --prefer-offline';
    const call = `toolu_${randomUUID().slice(0, 8)}`;
    reply([{ type: 'tool_use', id: call, name: 'Bash', input: { command, description: '安装依赖' } }]);
    menu = {
      kind: 'proceed',
      command,
      description: '安装依赖',
      cursor: 0,
      items: ['Yes', `Yes, and don't ask again for npm ci commands in ${cwd}`, 'No, and tell Claude what to do differently (esc)'],
      done: (choice) => {
        const ran = choice < 2;
        entry({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: call, content: ran ? 'added 12 packages' : 'The user doesn\'t want to proceed with this tool use.', is_error: !ran }] }, toolUseResult: ran ? { stdout: 'added 12 packages', stderr: '', interrupted: false } : 'Error: rejected' });
        resolve(ran ? `已在终端里允许（第 ${choice + 1} 项），依赖安装完成。` : '已在终端里拒绝，没有安装依赖。');
      },
    };
    registry('waiting', { waitingFor: 'approve Bash' });
    draw();
  });

// 訊息裡有「读不到的菜单」：在終端裡開沒有編號的選單，選了（或 Esc）才回覆。
const theme = () =>
  new Promise((resolve) => {
    menu = {
      kind: 'theme',
      cursor: 0,
      items: ['Dark mode', 'Light mode', 'Light mode (high contrast)'],
      done: (choice) => resolve(choice === null ? '已取消选择主题。' : `已在终端里选择：${['Dark mode', 'Light mode', 'Light mode (high contrast)'][choice]}`),
    };
    registry('waiting', { waitingFor: 'select' });
    draw();
  });

// 訊息裡有「慢」：工作一分鐘（驗收中斷鍵），按 Esc 就停下來。
let interrupt = null;
const slow = (text) =>
  new Promise((resolve) => {
    const timer = setTimeout(() => resolve(`做完了：${text}`), Number(text.match(/(\d+)\s*秒/)?.[1] ?? 60) * 1000);
    interrupt = () => {
      clearTimeout(timer);
      resolve('已中断。');
    };
  });
// 訊息裡有「开发服务器」：在自己的程序樹裡開一個 http.server（連接埠照訊息裡四、五位的數字，沒有就 5199），驗收狀態列
// 「更多」與頂欄「预览开发服务器」的連接埠（後端只算會話自己程序樹裡在聽的）。CLI 結束時一起收掉。
let devServer = null;
const startDevServer = (text) => {
  const port = Number(text.match(/\b(\d{4,5})\b/)?.[1] ?? 5199);
  devServer?.kill();
  devServer = spawn('python3', ['-m', 'http.server', String(port), '--bind', '127.0.0.1'], { stdio: 'ignore' });
  log({ event: 'dev-server', port });
  return `已启动开发服务器 :${port}`;
};
process.on('exit', () => devServer?.kill());

// 約 8 MB 反覆重畫的畫面（「大量输出」）：一次寫 256 KB、讓出事件迴圈，後端照常一框一框收。
const flood = async () => {
  let written = 0;
  let round = 0;
  while (written < 8 * 1024 * 1024) {
    let chunk = '';
    while (chunk.length < 256 * 1024) {
      chunk += '\x1b[H\x1b[2J\x1b[38;5;208m╭──────────────────────────────────────────────╮\x1b[0m\r\n';
      for (let line = 0; line < 30; line++) {
        chunk += `\x1b[38;2;120;120;130m│\x1b[0m \x1b[1m● 第 ${round} 轮\x1b[22m 读取 src/login.ts 第 ${line * 7} 行，\x1b[32m+${line % 9}\x1b[0m \x1b[31m-${line % 5}\x1b[0m ${'x'.repeat(line % 40)}\r\n`;
      }
      for (let spin = 0; spin < 20; spin++) {
        chunk += `\x1b[2K\x1b[1G\x1b[36m✻ Thinking… (${spin} s · esc to interrupt)\x1b[0m\x1b[1A\x1b[2K\x1b[1G\x1b[2m> \x1b[0m\x1b[1B`;
      }
      chunk += '\r\n';
      round++;
    }
    process.stdout.write(chunk);
    written += Buffer.byteLength(chunk);
    await new Promise((r) => setTimeout(r, 5));
  }
  draw();
  return `已输出约 ${Math.round(written / 1048576)} MB 的终端内容（${round} 屏）`;
};

// 工作中送進來的訊息：這一輪結束後照順序改成新的一輪送出。
const later = [];
const submit = async (text) => {
  if (!text) return;
  if (busy) {
    log({ event: 'steer', text });
    later.push(text);
    return;
  }
  if (text.startsWith('/')) return command(text);
  busy = true;
  log({ event: 'submit', text });
  user(text);
  registry('busy');
  const answer =
    text.includes('额度')
      ? reportLimits()
      : text.includes('大量输出')
      ? await flood()
      : text.includes('终端确认')
      ? await proceed()
      : text.includes('读不到的菜单')
      ? await theme()
      : text.includes('开发服务器')
      ? startDevServer(text)
      : text.includes('安装依赖') || text.includes('问我') || LEAD_ASK.test(text) || PLAN_ASK.test(text)
      ? await ask(text)
      : text.includes('配图')
        ? pictures()
        : text.includes('画图')
        ? await drawings()
        : text.includes('写网页')
        ? await writePage()
        : text.includes('看图')
        ? await looks()
        : text.includes('慢') || text.includes('子代理')
        ? await (text.includes('子代理') && spawnHelpers(), slow(text))
        : await new Promise((r) =>
            setTimeout(
              () => r(text.includes('格式示例') ? MARKDOWN_SAMPLE : text.includes('公式与图表') ? PLUGIN_SAMPLE : `收到：${text}`),
              500,
            ),
          );
  interrupt = null;
  helpers?.();
  helpers = null;
  reply([{ type: 'text', text: answer }]);
  registry('idle');
  busy = false;
  if (later.length) void submit(later.shift());
};
process.stdout.write('\x1b[?2004h');
if (trusting) drawTrust();
else {
  draw();
  statusLine();
}
process.stdin.setRawMode?.(true);
process.stdin.setEncoding('utf8');
process.stdin.on('data', (data) => {
  // 問要不要信任資料夾：方向鍵移游標，回車選；Esc 跟「No, exit」一樣結束。
  if (trusting) {
    log({ event: 'trust-key', key: JSON.stringify(data) });
    if (data === '\x1b[A' || data === '\x1bOA') trusting.cursor = 0;
    else if (data === '\x1b[B' || data === '\x1bOB') trusting.cursor = 1;
    else if (data === '\r' && trusting.cursor === 1) {
      log({ event: 'trusted' });
      trusting = null;
      begin();
      draw();
      statusLine();
      return;
    } else if (data === '\r' || data === '\x1b') process.exit(0);
    drawTrust();
    return;
  }
  // Shift+Tab：照順序換審批模式。
  if (data === '\x1b[Z' && !menu) {
    state.mode = MODES[(MODES.indexOf(state.mode) + 1) % MODES.length];
    log({ event: 'mode', mode: state.mode });
    draw();
    return;
  }
  if (menu) {
    log({ event: 'menu-key', key: JSON.stringify(data) });
    if (data === '\x1b[A' || data === '\x1bOA') menu.cursor = Math.max(0, menu.cursor - 1);
    else if (data === '\x1b[B' || data === '\x1bOB') menu.cursor = Math.min(menu.items.length - 1, menu.cursor + 1);
    else if ((data === '\r' || data === 's') && menu.kind === 'picker') {
      state.model = PICKER[menu.cursor][0];
      said = `Set model to ${MODELS[state.model][1]}${data === 's' ? ' for this session' : ''}`;
      log({ event: 'picked', model: state.model, sessionOnly: data === 's' });
      statusLine();
      menu = null;
      registry('idle');
    } else if (menu.kind === 'rewind' && (data === '\r' || data === '\x1b')) {
      menu =
        data === '\x1b'
          ? null
          : {
              kind: 'rewind-action',
              prompt: menu.items[menu.cursor],
              list: menu,
              cursor: 0,
              items: ['Restore code and conversation', 'Restore conversation', 'Restore code', 'Summarize from here', 'Never mind'],
            };
    } else if (menu.kind === 'rewind-action' && (data === '\r' || data === '\x1b')) {
      const action = data === '\x1b' ? 'Never mind' : menu.items[menu.cursor];
      log({ event: 'rewind', prompt: menu.prompt, action });
      if (action === 'Never mind') menu = menu.list;
      else {
        // 恢復對話、從這裡總結的：原本的提問放回輸入框。
        if (/conversation|summarize from/i.test(action)) typed = menu.prompt;
        said = `Rewound: ${action}`;
        menu = null;
      }
    } else if ((data === '\r' || data === '\x1b') && menu.kind === 'theme') {
      const { done } = menu;
      const choice = data === '\x1b' ? null : menu.cursor;
      log({ event: 'theme', choice: choice === null ? null : choice + 1 });
      menu = null;
      registry('busy');
      done(choice);
    } else if ((data === '\r' || data === '\x1b') && menu.kind === 'proceed') {
      const { done } = menu;
      const choice = data === '\x1b' ? 2 : menu.cursor;
      log({ event: 'proceed', choice: choice + 1 });
      menu = null;
      registry('busy');
      done(choice);
    } else if (data === '\r') {
      if (menu.cursor === 0) {
        state.model = menu.target;
        said = `Set model to ${MODELS[state.model][1]}`;
        statusLine();
      } else said = 'Kept model';
      menu = null;
      registry('idle');
    } else if (data === '\x1b') {
      menu = null;
      registry('idle');
    }
    draw();
    return;
  }
  let text = data.replace(/\x1b\[20[01]~/g, '').replace(/\x1b\[[0-9;?]*[A-Za-z~]/g, '');
  for (const char of text) {
    if (char === '\r' && /卡在输入框|stuck in input/.test(typed) && held !== typed) {
      held = typed;
      log({ event: 'held-enter', text: typed });
    } else if (char === '\r') {
      const line = typed.trim();
      typed = '';
      void submit(line);
    } else if (char === '\x1b') {
      log({ event: 'escape' });
      interrupt?.();
      // 輸入框有字時連按兩下 Esc 清空（真的 Claude Code 也是）。
      if (typed && Date.now() - lastEscape < 600) typed = '';
      lastEscape = Date.now();
    } else if (char === '\x7f') typed = typed.slice(0, -1);
    else if (char >= ' ' || char === '\n') typed += char;
  }
  draw();
});
process.on('SIGHUP', () => process.exit(0));
process.on('SIGTERM', () => process.exit(0));
