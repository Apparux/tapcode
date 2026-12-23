// 終端改大小（reflow）的參考答案：用獨立參考實作 xterm.js 6.0 在 Chromium 裡跑幾個情境（寫入
// 輸出、改大小），把每次改大小之後整份緩衝的每一列（自動折行的列前面寫「+」）與游標（欄、從緩衝頂端算的列）寫進
// app/test/fixtures/reflow_cases.json；app/test/terminal_reflow_test.dart 拿 App 的終端（lib/state/session_terminal.dart）照同樣
// 的步驟跑一次、逐列比對。
//
// 用法（在 repo 根目錄，不用測試後端）：scripts/limit.sh -- node app/tool/spec/reflow-cases.mjs
import { createRequire } from 'node:module';
import { writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const require = createRequire(join(repo, 'package.json'));
const { chromium } = require('playwright');
const xterm = require.resolve('@xterm/xterm/lib/xterm.js');

// bash 改大小時重畫提示符（readline 的 _rl_redisplay_after_sigwinch）：回到行首、清掉提示符原本佔的幾列，再寫一次。
// 原本佔兩列（PTY 窄）時多一個 ESC[A；模擬終端會話窄寬切換回放（23 框：一開始、6 次窄、11 次寬、5 次窄）。
const prompt = 'user@tap-host-0123456789abcdef:/srv/web-app/packages/frontend/src# ';
const shellHistory = () => {
  const title = '\x1b]0;user@tap-host: /srv/web-app\x07';
  let out = `\x1b[?2004h${title}${prompt}`;
  const redraw = (rows) => `\r\x1b[K${rows > 1 ? '\r\x1b[A\x1b[K' : ''}\r${title}${prompt}`;
  for (let i = 0; i < 6; i++) out += redraw(2);
  for (let i = 0; i < 11; i++) out += redraw(1);
  for (let i = 0; i < 5; i++) out += redraw(2);
  return out;
};
const lines = (count, width, tail = '') =>
  Array.from({ length: count }, (_, i) => `${`line ${i + 1}: `}${'abcdefghij'.repeat(10)}`.slice(0, width)).join('\r\n') + tail;
// 改大小之後 bash 重畫提示符（readline 的 _rl_redisplay_after_sigwinch）：照它記著的上一次的排法清掉提示符（上一次佔兩列時
// 先往上一列一起清掉），再照新的寬度寫一次。測試後端錄製的 bash 寬窄來回位元組序列：窄改寬多一個
// ESC[A，寬改窄沒有。
const redrawFrom = (previousCols) => {
  const title = '\x1b]0;user@tap-host: /srv/web-app\x07';
  return `\r\x1b[K${prompt.length > previousCols ? '\r\x1b[A\x1b[K' : ''}\r${title}${prompt}`;
};
// 照順序改大小再解析（後端記下改大小以後的回放，server/src/replay.rs 的 Resize）：寫一段、改大小、bash 照新的大小重畫，
// 寬窄來回幾次；最後一步是 size（跟最後一次一樣大），記下最後的畫面。App 的串流照同樣的順序收到時要跟這個一樣
// （app/test/stream_resize_test.dart）；照最後的大小整段解析的話，窄改寬時的 ESC[A 會清掉提示符上面那一行。
const orderedShell = () => {
  const title = '\x1b]0;user@tap-host: /srv/web-app\x07';
  const steps = [{ write: `${lines(4, 50, '\r\n')}\x1b[?2004h${title}${prompt}` }];
  let cols = 60;
  const resize = (next, rows) => {
    steps.push({ resize: [next, rows] }, { write: redrawFrom(cols) });
    cols = next;
  };
  resize(144, 30);
  resize(60, 20);
  steps.push({ write: `echo narrow\r\nnarrow\r\n${title}${prompt}` });
  resize(144, 30);
  steps.push({ write: `ls\r\n${lines(3, 120, '\r\n')}${title}${prompt}` });
  resize(52, 20);
  resize(100, 24);
  steps.push({ resize: [100, 24] });
  return steps;
};

// 每個情境：起始的欄列數，接著一串步驟（寫入一段輸出或改大小）；每次改大小之後與最後各記一次緩衝。
const cases = [
  // 與網頁端對齊：先照這台塞得下的欄數（手機 60）解析回放，再改成 PTY 的大小。
  { name: 'shell-history-fit-first', cols: 60, rows: 40, steps: [{ write: shellHistory() }, { resize: [144, 52] }] },
  // App 以前的順序：照預設的 120 欄解析，再改成 PTY 的大小。
  { name: 'shell-history-wide', cols: 120, rows: 40, steps: [{ write: shellHistory() }, { resize: [144, 52] }] },
  // 照順序改大小再解析：提示符照當時的寬度重畫，不多清、不多留。
  { name: 'shell-resized-in-order', cols: 60, rows: 12, steps: orderedShell() },
  // 游標上方有自動折行的長行（有捲回的歷史）：變寬時接回、變窄時再折。
  {
    name: 'wrapped-output',
    cols: 40,
    rows: 10,
    steps: [{ write: lines(30, 70, '\r\n$ ') }, { resize: [80, 10] }, { resize: [30, 10] }, { resize: [100, 12] }],
  },
  // 寬字元落在最後一欄（xterm.js 換到下一列、最後一欄留空）：改大小時不拆開寬字元。
  {
    name: 'wide-chars',
    cols: 21,
    rows: 6,
    steps: [
      { write: 'a一二三四五六七八九十甲乙丙丁戊己庚辛壬癸子丑寅卯\r\n中文寬字：你好，世界！终端里的汉字对齐测试。\r\n$ ' },
      { resize: [15, 6] },
      { resize: [40, 6] },
      { resize: [22, 6] },
    ],
  },
  // 清畫面之後游標在上面（下面是空列）、有捲回的歷史：變高時在下面加空列，不往上露出歷史。
  {
    name: 'cursor-mid',
    cols: 40,
    rows: 10,
    steps: [{ write: `${lines(30, 30)}\r\n\x1b[2J\x1b[H$ ls` }, { resize: [40, 15] }, { resize: [40, 8] }, { resize: [60, 8] }],
  },
  // 游標所在的那一行自己折了好幾列（打到一半的長命令）：xterm.js 不動它（shell 會自己重畫）。
  {
    name: 'cursor-on-wrapped',
    cols: 40,
    rows: 10,
    steps: [
      { write: `${lines(3, 70)}\r\n$ ${'x'.repeat(100)}` },
      { resize: [120, 10] },
      { resize: [30, 10] },
      { resize: [50, 10] },
    ],
  },
  // 沒有捲回的歷史：變寬時接回的列從下面補空列、游標跟著往上；變窄時多出來的列把游標往下推。
  {
    name: 'no-scrollback',
    cols: 40,
    rows: 10,
    steps: [{ write: `${lines(3, 70)}\r\n$ ` }, { resize: [80, 10] }, { resize: [20, 10] }, { resize: [25, 14] }],
  },
  // 在全螢幕畫面裡改大小：主畫面在背後照樣重排，切回來看得到。
  {
    name: 'alt-screen',
    cols: 40,
    rows: 8,
    steps: [
      { write: `${lines(12, 60)}\r\n$ vim\x1b[?1049h\x1b[H\x1b[2Jfull screen` },
      { resize: [70, 10] },
      { resize: [30, 6] },
      { write: '\x1b[?1049l\r\n$ ' },
      { resize: [50, 9] },
    ],
  },
  // 只改列數：有捲回的歷史、游標在最下面。
  {
    name: 'rows-only',
    cols: 30,
    rows: 10,
    steps: [{ write: lines(25, 45, '\r\n$ ') }, { resize: [30, 4] }, { resize: [30, 16] }, { resize: [30, 7] }],
  },
  // 亂數組成的輸出（長短不一的行、中文、空行）與一連串改大小，每個種子固定。
  ...[7, 42, 2026].map((seed) => fuzz(seed)),
];

/** 固定種子的亂數情境。 */
function fuzz(seed) {
  let state = seed;
  const random = () => {
    state = (state * 1103515245 + 12345) % 2147483648;
    return state / 2147483648;
  };
  const pick = (items) => items[Math.floor(random() * items.length)];
  const words = ['alpha', 'beta', '中文', '寬字元測試', 'x', 'npm run build', '你好世界', 'error:', '└─', 'ok'];
  let text = '';
  for (let line = 0; line < 40; line++) {
    const length = Math.floor(random() * 12);
    text += Array.from({ length }, () => pick(words)).join(' ');
    text += random() < 0.15 ? '\r\n\r\n' : '\r\n';
  }
  text += '$ ' + 'y'.repeat(Math.floor(random() * 50));
  const steps = [{ write: text }];
  for (let step = 0; step < 8; step++) {
    steps.push({ resize: [10 + Math.floor(random() * 90), 4 + Math.floor(random() * 20)] });
    if (random() < 0.4) steps.push({ write: `\r\n${pick(words).repeat(1 + Math.floor(random() * 8))}\r\n$ ` });
  }
  return { name: `fuzz-${seed}`, cols: 40, rows: 12, steps };
}

const browser = await chromium.launch({ args: ['--no-sandbox'] });
try {
  const page = await browser.newPage();
  await page.setContent('<html><body><div id="t" style="width:800px;height:600px"></div></body></html>');
  await page.addScriptTag({ path: xterm });
  const results = [];
  for (const item of cases) {
    const dumps = await page.evaluate(async (item) => {
      const host = document.getElementById('t');
      host.innerHTML = '';
      const term = new window.Terminal({ cols: item.cols, rows: item.rows, scrollback: 5000 });
      term.open(host);
      const snapshot = () => {
        const buffer = term.buffer.active;
        const out = [];
        for (let y = 0; y < buffer.length; y++) {
          const line = buffer.getLine(y);
          out.push(`${line.isWrapped ? '+' : ' '}${line.translateToString(true)}`);
        }
        return { lines: out, cursor: [buffer.cursorX, buffer.baseY + buffer.cursorY] };
      };
      const dumps = [];
      for (const step of item.steps) {
        if (step.write !== undefined) await new Promise((resolve) => term.write(step.write, resolve));
        else {
          term.resize(step.resize[0], step.resize[1]);
          dumps.push(snapshot());
        }
      }
      term.dispose();
      return dumps;
    }, item);
    results.push({ ...item, dumps });
  }
  const out = join(repo, 'app/test/fixtures/reflow_cases.json');
  writeFileSync(out, JSON.stringify(results, null, 1) + '\n');
  console.log(`寫進 ${out}：${results.map((r) => `${r.name}（${r.dumps.length}）`).join('、')}`);
} finally {
  await browser.close();
}
