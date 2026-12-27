// 網頁預覽的共用工具（用法見同目錄的 README.md）：測試後端與假的 CLI 的啟動與收尾、登入、打開設定、
// 團隊頁與團隊設定、依讀屏標籤找元件與點擊、等待文字、四種畫面（電腦／手機 × 淺色／深色）一次截圖與報告。
//
// 各項任務的預覽腳本引用它，只寫自己頁面的步驟與檢查：
//   import { run } from '<repo>/scripts/preview/kit.mjs';
//   await run(async ({ backend, report, eachView }) => {
//     await eachView(async ({ page, view, shoot, check }) => { … });
//   });
//
// 收尾一定做：先經接口結束會話，再結束測試後端，最後照資料目錄與這次的標記結束保管程序與假的 CLI，未指定 --keep
// 時刪除暫存目錄；中斷（Ctrl+C、SIGTERM、SIGHUP、啟動失敗或未捕捉的錯誤）也一樣並寫出標明中斷的報告。
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { devCommand } from './dev-web.mjs';
import { startDevProxy } from './dev-web-proxy.mjs';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const REPO = path.resolve(HERE, '../..');

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/// 四種畫面：電腦 1280×860、手機 390×844，淺色與深色。檔名照 id。
export const VIEWS = [
  { id: 'desktop-light', width: 1280, height: 860, dark: false, mobile: false },
  { id: 'desktop-dark', width: 1280, height: 860, dark: true, mobile: false },
  { id: 'phone-light', width: 390, height: 844, dark: false, mobile: true },
  { id: 'phone-dark', width: 390, height: 844, dark: true, mobile: true },
];

/// 條件成立前一直等（每 step 毫秒問一次），逾時丟出寫明在等什麼的錯誤。
export async function until(what, fn, timeout = 30000, step = 250) {
  const start = Date.now();
  for (;;) {
    const value = await fn();
    if (value) return value;
    if (Date.now() - start > timeout) throw new Error(`等待逾時：${what}`);
    await sleep(step);
  }
}

/// 讀屏標籤比對前的整理：全形英數與標點換成半形（NFKC），「…」與「...」視為相同，連續空白縮成一個、去掉前後空白。
export function normalize(text) {
  return String(text ?? '')
    .normalize('NFKC')
    .replace(/…/g, '...')
    .replace(/[　\s]+/g, ' ')
    .trim();
}

/// 載入 Playwright（優先從目前模組解析，找不到時退回 /var/tmp/preview-kit）。
export function loadPlaywright() {
  const require = createRequire(import.meta.url);
  try {
    return require('playwright');
  } catch {
    return createRequire('/var/tmp/preview-kit/package.json')('playwright');
  }
}

/// 命令列與環境變數：--server（tap-code-server 執行檔）、--app（Flutter 網頁版建置）、--bridge（標注腳本，可省）、
/// --out（截圖與報告）、--views（只跑其中幾種，逗號分隔的 id）、--keep（保留暫存目錄，除錯用）。
export function options(argv = process.argv.slice(2)) {
  const value = (name, env) => {
    const at = argv.indexOf(`--${name}`);
    return at >= 0 ? argv[at + 1] : process.env[env];
  };
  const out = path.resolve(value('out', 'PREVIEW_OUT') || path.join(process.cwd(), 'preview-out'));
  const views = (value('views', 'PREVIEW_VIEWS') || '').split(',').filter(Boolean);
  return {
    server: value('server', 'PREVIEW_SERVER') || path.join(REPO, 'server/target/debug/tap-code-server'),
    app: value('app', 'PREVIEW_APP') || path.join(REPO, 'app/build/web'),
    devWeb: value('dev-web', 'PREVIEW_DEV_WEB'),
    bridge: value('bridge', 'PREVIEW_BRIDGE') || path.join(REPO, 'bridge/dist'),
    out,
    views: views.length ? VIEWS.filter((view) => views.includes(view.id)) : VIEWS,
    keep: argv.includes('--keep') || process.env.PREVIEW_KEEP === '1',
  };
}

// ---- 測試後端與收尾 ----

const cleanups = new Set();
const interruptHandlers = new Set();
let exiting = false;

const SIGNAL_NUMBERS = { SIGHUP: 1, SIGINT: 2, SIGTERM: 15 };

function cleanupNow() {
  for (const fn of [...cleanups]) {
    try {
      fn();
    } catch {}
  }
  cleanups.clear();
}

for (const signal of Object.keys(SIGNAL_NUMBERS)) {
  process.on(signal, () => {
    if (exiting) return;
    exiting = true;
    console.error(`收到 ${signal}，收掉測試後端、假的 CLI 並寫出中斷報告`);
    for (const handler of [...interruptHandlers]) {
      try {
        handler(signal);
      } catch {}
    }
    cleanupNow();
    process.exit(128 + SIGNAL_NUMBERS[signal]);
  });
}
process.on('exit', cleanupNow);

/// 跳脫 ERE 正規表示式特殊字元，讓含 `+`、`(`、`[` 等字元的路徑能精確比對。
export function escapeRegex(text) {
  return String(text).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/// 產生供 pkill -f／pgrep -f 使用的精確樣式：首字加字元類防止比中自己，其餘跳脫特殊字元，結尾加空白、路徑分隔或行尾邊界。
export function guardedPattern(literal) {
  if (!literal) throw new Error('比對樣式不得為空');
  const first = literal[0];
  const escapedFirst = first === ']' || first === '\\' || first === '^' ? `\\${first}` : first;
  return `[${escapedFirst}]${escapeRegex(literal.slice(1))}([[:space:]/]|$)`;
}

/// 照精確樣式結束程序（pkill -f）。
function pkill(literal) {
  spawnSync('pkill', ['-f', '--', guardedPattern(literal)], { stdio: 'ignore' });
}

/// 還留著的程序（命令列含這個精確樣式的）：收尾後檢查用；pgrep 發生語法或其他錯誤（結束碼非 0/1）時直接回報錯誤。
export function leftovers(literal) {
  const pattern = guardedPattern(literal);
  const result = spawnSync('pgrep', ['-af', '--', pattern], { encoding: 'utf8' });
  if (result.error) throw new Error(`pgrep 執行失敗：${result.error.message}`);
  if (result.status !== 0 && result.status !== 1) {
    throw new Error(`pgrep 檢查殘留程序失敗（結束碼 ${result.status}）：${(result.stderr || '').trim()}`);
  }
  return (result.stdout || '').split('\n').filter(Boolean);
}

/// 啟動測試後端：暫存目錄（realpath）放資料目錄、`--listen 127.0.0.1:0`、`--app-dir`、`--bridge-dir`（有建好才給），
/// 讀出實際的埠並建立登入憑據。PATH 前面放假的 `claude`、`codex`、`agy`；環境拿掉這個會話自己的 `TAP_CODE*`、
/// `CLAUDE*`、`ANTHROPIC*` 等變數。預設 `TAP_CODE_HOLD=0`；要測保管程序時給 `hold: true`。
export async function startBackend({
  server,
  app,
  bridge,
  hold = false,
  root,
  keep = false,
  startupTimeout = 30000,
  env: extraEnv = {},
} = {}) {
  if (!fs.existsSync(server)) throw new Error(`找不到 tap-code-server：${server}`);
  if (!fs.existsSync(path.join(app, 'index.html'))) throw new Error(`找不到 Flutter 網頁版建置：${app}`);
  const ownsRoot = !root;
  const rawBase = root
    ? (fs.mkdirSync(root, { recursive: true }), root)
    : fs.mkdtempSync(path.join(process.env.PREVIEW_TMP || '/var/tmp', 'preview-run-'));
  const base = fs.realpathSync(rawBase);
  const dirs = Object.fromEntries(
    ['data', 'bin', 'home', 'claude', 'codex', 'project'].map((name) => [name, path.join(base, name)]),
  );
  const mark = `--preview-root=${base}`;
  const dataPattern = dirs.data;

  let child = null;
  let cleaned = false;
  let stopped = false;

  function killProcesses() {
    if (child) {
      try {
        child.stdout?.destroy();
        child.stderr?.destroy();
      } catch {}
      try {
        child.kill('SIGTERM');
      } catch {}
      try {
        child.unref();
      } catch {}
    }
    try {
      pkill(dataPattern);
    } catch {}
    try {
      pkill(mark);
    } catch {}
  }

  function removeDir() {
    // 只刪除工具自己以 mkdtemp 建立的暫存目錄；呼叫端顯式傳入的 root 一律不刪，避免誤刪既有檔案。
    if (keep || !ownsRoot) return;
    try {
      fs.rmSync(base, { recursive: true, force: true });
    } catch {}
  }

  function cleanupAll() {
    if (cleaned) return;
    cleaned = true;
    killProcesses();
    removeDir();
  }

  // 建立目錄後立刻登記收尾：啟動任一步失敗或收到訊號時都能收掉後端、假 CLI 並刪掉暫存目錄。
  cleanups.add(cleanupAll);

  try {
    for (const dir of Object.values(dirs)) fs.mkdirSync(dir, { recursive: true });
    for (const kind of ['claude', 'codex', 'agy']) {
      const wrapper = path.join(dirs.bin, kind);
      // 用 exec：程序編號要跟執行內核開的那一個相同（Claude Code 的程序登記與 Codex rollout 開檔照編號對應會話）。
      // 命令列最後帶這次的標記，收尾時照它精確結束。
      fs.writeFileSync(
        wrapper,
        `#!/bin/sh\nFAKE_CLI_KIND=${kind} exec "${process.execPath}" "${path.join(HERE, 'fake-cli.mjs')}" "$@" ${mark}\n`,
        { mode: 0o755 },
      );
    }

    const env = {};
    for (const [key, val] of Object.entries(process.env)) {
      if (/^(TAP_CODE|CLAUDE|ANTHROPIC|DISABLE_TELEMETRY|GEMINI|GOOGLE|OPENAI|CODEX|NODE_PATH|FAKE_CLI|GIT_)/.test(key)) {
        continue;
      }
      env[key] = val;
    }
    const git = (...args) =>
      execFileSync(
        'git',
        ['-C', dirs.project, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args],
        { stdio: 'ignore', env },
      );
    if (!fs.existsSync(path.join(dirs.project, '.git'))) {
      fs.writeFileSync(path.join(dirs.project, 'README.md'), '# demo\n');
      git('init', '-q', '-b', 'main');
      git('add', '.');
      git('commit', '-q', '-m', 'init');
    }

    Object.assign(env, {
      PATH: `${dirs.bin}:${path.dirname(process.execPath)}:/usr/bin:/bin`,
      HOME: dirs.home,
      XDG_CONFIG_HOME: path.join(dirs.home, '.config'),
      CLAUDE_CONFIG_DIR: dirs.claude,
      CODEX_HOME: dirs.codex,
      FAKE_CLI_LOG: path.join(base, 'cli.log'),
      TAP_CODE_HOLD: hold ? '1' : '0',
    });
    // 呼叫端指定的設定（例如縮短核心池背景檢查的週期）：上面濾掉了外層的 TAP_CODE*，這裡明確給的才帶上。
    Object.assign(env, extraEnv);

    const { token } = JSON.parse(
      execFileSync(server, ['--data-dir', dirs.data, 'token', 'create', '--label', 'preview'], {
        encoding: 'utf8',
        env,
      }),
    );
    const args = ['--data-dir', dirs.data, 'serve', '--listen', '127.0.0.1:0', '--app-dir', app];
    if (bridge && fs.existsSync(bridge)) args.push('--bridge-dir', bridge);
    child = spawn(server, args, { env, stdio: ['ignore', 'pipe', 'pipe'] });

    let output = '';
    const port = await new Promise((resolve, reject) => {
      let settled = false;
      const done = (fn, value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        child.stdout?.off('data', read);
        child.stderr?.off('data', read);
        child.off('exit', onExit);
        child.off('error', onError);
        fn(value);
      };
      const timer = setTimeout(() => {
        try {
          child.stdout?.destroy();
          child.stderr?.destroy();
          child.kill('SIGTERM');
        } catch {}
        done(reject, new Error(`測試後端啟動逾時（${startupTimeout} 毫秒）：\n${output.slice(-2000)}`));
      }, startupTimeout);
      const read = (chunk) => {
        output += chunk.toString();
        const match = output.match(/http:\/\/127\.0\.0\.1:(\d+)/);
        if (match) done(resolve, Number(match[1]));
      };
      const onExit = (code, sig) => {
        done(reject, new Error(`測試後端提前結束（${code ?? sig}）：\n${output.slice(-2000)}`));
      };
      const onError = (err) => {
        done(reject, new Error(`測試後端啟動失敗：${err.message}`));
      };
      child.stdout.on('data', read);
      child.stderr.on('data', read);
      child.on('exit', onExit);
      child.on('error', onError);
    });
    const url = `http://127.0.0.1:${port}`;

    async function api(method, apiPath, body) {
      const res = await fetch(`${url}/api/v1${apiPath}`, {
        method,
        headers: {
          Authorization: `Bearer ${token}`,
          ...(body === undefined ? {} : { 'Content-Type': 'application/json' }),
        },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
      const text = await res.text();
      if (!res.ok) throw new Error(`${method} ${apiPath} → ${res.status}：${text.slice(0, 300)}`);
      return text ? JSON.parse(text) : null;
    }

    // 會話這一刻的狀態（cli、activity、approval）只在清單裡有；GET /sessions/{id} 只有存著的資料。
    const sessions = async () => {
      const list = await api('GET', '/sessions');
      return Array.isArray(list) ? list : list.sessions || [];
    };
    const live = async (id) => (await sessions()).find((item) => item.id === id);

    let project = null;
    async function ensureProject() {
      project ??= await api('POST', '/projects', { name: 'demo', path: dirs.project });
      return project;
    }

    const backend = {
      url,
      port,
      token,
      root: base,
      dirs,
      api,
      sessions,
      live,
      ensureProject,
      /// 送到假 CLI 的每一則訊息（`{kind, session, text}`）。
      cliLog() {
        try {
          return fs
            .readFileSync(env.FAKE_CLI_LOG, 'utf8')
            .split('\n')
            .filter(Boolean)
            .map((line) => JSON.parse(line));
        } catch {
          return [];
        }
      },
      /// 開一個會話（假的 CLI），等它空閒。
      async startSession({ agent = 'claude', args = [] } = {}) {
        const { id } = await ensureProject();
        const session = await api('POST', '/sessions', { projectId: id, agent, args });
        if (agent === 'claude' || agent === 'codex') {
          await until(`會話 ${session.id} 空閒`, async () => (await live(session.id))?.cli?.state === 'idle', 60000);
        }
        return session;
      },
      /// 建一個團隊並叫醒統籌；傳回 `{ team, teamId, leaderId }`。成員預設用假的 Claude Code。
      async createTeam({ name = '预览团队', members = ['前端开发'] } = {}) {
        const { id } = await ensureProject();
        const team = await api('POST', '/teams', {
          projectId: id,
          name,
          autoWorktree: false,
          notifyLeader: false,
          idleSleepMinutes: 0,
          members: [
            { displayName: '统筹', agent: 'claude', role: 'leader', useWorktree: false },
            ...members.map((displayName) => ({ displayName, agent: 'claude', useWorktree: false })),
          ],
        });
        const teamId = team.id ?? team.team?.id;
        const leader = team.members.find((member) => member.role === 'leader');
        const woke = await api('POST', `/teams/${teamId}/members/${encodeURIComponent(leader.sessionId)}/wake`, {});
        const leaderId = woke.sessionId ?? leader.sessionId;
        await until('統籌空閒', async () => (await live(leaderId))?.cli?.state === 'idle', 60000);
        return { team, teamId, leaderId };
      },
      /// 收尾：經接口結束還在跑的會話，結束後端，再照資料目錄與標記結束保管程序與假的 CLI。可以呼叫多次。
      async stop() {
        if (stopped) return;
        stopped = true;
        for (const session of await sessions().catch(() => [])) {
          if (session.status === 'running') await api('POST', `/sessions/${session.id}/terminate`, {}).catch(() => {});
        }
        try {
          child.kill('SIGTERM');
        } catch {}
        await Promise.race([new Promise((resolve) => child.once('exit', resolve)), sleep(5000)]);
        if (child.exitCode === null && child.signalCode === null) {
          try {
            child.kill('SIGKILL');
          } catch {}
          await Promise.race([new Promise((resolve) => child.once('exit', resolve)), sleep(1000)]);
        }
        killProcesses();
      },
      /// 刪除暫存目錄並移除收尾登記（`run()` 檢查完殘留後呼叫）。
      cleanup() {
        removeDir();
        cleanups.delete(cleanupAll);
      },
      /// 收尾後還留著的程序（應該是空的）。
      leftovers: () => [...new Set([...leftovers(dataPattern), ...leftovers(mark)])],
    };
    return backend;
  } catch (error) {
    cleanupAll();
    cleanups.delete(cleanupAll);
    throw error;
  }
}

// ---- 瀏覽器與讀屏 ----

/// Flutter 網頁版的讀屏樹預設是關的：點「flt-semantics-placeholder」打開，直到出現語意節點。
export async function enableSemantics(page) {
  for (let i = 0; i < 30; i++) {
    if ((await page.locator('flt-semantics').count()) > 3) return;
    await page.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click());
    await page.waitForTimeout(300);
  }
}

/// 畫面上的讀屏節點：名稱（aria-label，沒有時是節點裡的字）、提示（aria-description，開關列的說明在這裡）、
/// 輸入框的占位字、角色、是否停用、位置。畫面外太遠的列 Flutter 不放進讀屏樹，要捲過去才找得到。
export async function nodes(page) {
  return page.evaluate(() => {
    const out = [];
    for (const el of document.querySelectorAll('flt-semantics, input, textarea')) {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) continue;
      const name = (el.getAttribute('aria-label') || '').trim();
      out.push({
        label: name || (el.tagName === 'FLT-SEMANTICS' ? (el.textContent || '').trim() : ''),
        description: el.getAttribute('aria-description') || '',
        placeholder: el.getAttribute('placeholder') || '',
        role: el.getAttribute('role') || el.tagName.toLowerCase(),
        disabled: el.getAttribute('aria-disabled') === 'true',
        leaf: !el.querySelector('flt-semantics'),
        x: r.left + r.width / 2,
        y: r.top + r.height / 2,
        left: r.left,
        right: r.right,
        top: r.top,
        bottom: r.bottom,
        area: r.width * r.height,
      });
    }
    return out;
  });
}

/// 目前的讀屏標籤清單（逾時時印出，方便看實際的標籤長什麼樣）。
export async function labelList(page, limit = 120) {
  const seen = new Set();
  for (const node of await nodes(page)) {
    const text = [node.label, node.description, node.placeholder].filter(Boolean).join(' ｜ ');
    if (text && node.leaf) seen.add(`${node.role}: ${text.slice(0, 100)}`);
  }
  return [...seen].slice(0, limit);
}

/// 去掉同一個元件因外層容器與內層葉節點重複命中的候選（保留包含較精準的內層）。
function dedupeNested(candidates) {
  if (candidates.length <= 1) return candidates;
  const leaves = candidates.filter((node) => node.leaf);
  const pool = leaves.length > 0 ? leaves : candidates;
  const sorted = [...pool].sort((a, b) => a.area - b.area);
  const kept = [];
  for (const cand of sorted) {
    // 若已保留更小的子節點且完全落在此候選矩形內、文字相同，視為同一個控制項的外層包裝。
    const wrapsKept = kept.some(
      (inner) =>
        normalize(inner.label) === normalize(cand.label) &&
        inner.left >= cand.left - 2 &&
        inner.right <= cand.right + 2 &&
        inner.top >= cand.top - 2 &&
        inner.bottom <= cand.bottom + 2,
    );
    if (!wrapsKept) kept.push(cand);
  }
  return kept.sort((a, b) => (Math.abs(a.y - b.y) > 4 ? a.y - b.y : a.x - b.x));
}

/// 依目標評分回傳最佳分數與全部同分候選：
/// 0 = 完全相同（或函式／RegExp）；1 = 開頭相同；2 = 包含；3 = 提示或占位字包含（僅 loose: true）。
export function pickMatches(list, target, { role, exact = false, loose = false } = {}) {
  const want = typeof target === 'string' ? normalize(target) : null;
  let bestScore = Infinity;
  let matches = [];
  for (const node of list) {
    if (role && node.role !== role) continue;
    const label = normalize(node.label);
    let score = null;
    if (typeof target === 'function') score = target(node) ? 0 : null;
    else if (target instanceof RegExp) score = target.test(label) ? 0 : null;
    else if (label === want) score = 0;
    else if (!exact && label.startsWith(want)) score = 1;
    else if (!exact && label.includes(want)) score = 2;
    else if (
      !exact &&
      loose &&
      (normalize(node.description).includes(want) || normalize(node.placeholder).includes(want))
    ) {
      score = 3;
    }
    if (score === null) continue;
    if (score < bestScore) {
      bestScore = score;
      matches = [node];
    } else if (score === bestScore) {
      matches.push(node);
    }
  }
  if (!matches.length) return null;
  return { score: bestScore, matches: dedupeNested(matches) };
}

function formatCandidates(matches) {
  return matches
    .map(
      (node, index) =>
        `  [${index}] ${node.role}: ${node.label || node.placeholder || node.description} @ (${Math.round(node.x)}, ${Math.round(node.y)})`,
    )
    .join('\n');
}

function resolveCandidate(result, target, { nth } = {}) {
  if (!result) return null;
  const { matches } = result;
  if (nth !== undefined) {
    if (nth < 0 || nth >= matches.length) {
      throw new Error(`「${String(target)}」指定 nth=${nth} 超出範圍（共 ${matches.length} 個候選）：\n${formatCandidates(matches)}`);
    }
    return matches[nth];
  }
  if (matches.length > 1) {
    throw new Error(
      `「${String(target)}」比中 ${matches.length} 個同分候選，請改用更精確的標籤、{ exact: true } 或指定 { nth }：\n${formatCandidates(matches)}`,
    );
  }
  return matches[0];
}

/// 設定的「共享文件夹」裡，別台共享的 [name] 那一列（整列就是同步詳情的入口）；不給 [name] 時是任何一列。
export const replicaRow = (name) => (node) =>
  node.role === 'button' &&
  node.label.endsWith('点击查看同步状态') &&
  (name === undefined || node.label.includes(`的共享文件夹 ${name}，`));

/// 找一個節點：先等完全相符（score=0），在 exactWait 毫秒內未出現才退回開頭相符或包含；
/// 同分有兩個以上候選時報錯並列出候選（除非指定 nth）；逾時丟出錯誤並附上目前的讀屏標籤清單。
export async function find(page, target, { timeout = 10000, exactWait, nth, ...match } = {}) {
  const start = Date.now();
  const preferExact = typeof target === 'string' && !match.exact;
  const waitExactUntil = start + (exactWait ?? Math.min(timeout, 1200));
  let fallback = null;
  for (;;) {
    const result = pickMatches(await nodes(page), target, match);
    if (result) {
      if (result.score === 0 || !preferExact) {
        return resolveCandidate(result, target, { nth });
      }
      fallback = result;
      if (Date.now() >= waitExactUntil) {
        return resolveCandidate(result, target, { nth });
      }
    }
    if (Date.now() - start > timeout) {
      if (fallback) return resolveCandidate(fallback, target, { nth });
      const list = await labelList(page);
      throw new Error(`找不到「${String(target)}」（${timeout} 毫秒）。目前的讀屏標籤：\n  ${list.join('\n  ')}`);
    }
    await sleep(250);
  }
}

/// 判斷節點是否完整位於視窗可見範圍內（不再要求離上緣 56px，讓頂端列按鈕直接可見不需捲動）。
export function isInViewport(node, view) {
  return (
    node.top >= 0 &&
    node.bottom <= view.height &&
    node.left >= 0 &&
    node.right <= view.width &&
    node.x >= 0 &&
    node.x <= view.width &&
    node.y >= 0 &&
    node.y <= view.height
  );
}

/// 捲到看得見：若節點已在視窗內則直接回傳不捲動；否則在畫面中央轉滾輪將其帶入視窗。
/// 捲完後仍不在視窗內就丟出錯誤，避免照畫面外座標誤點。
export async function reveal(page, view, target, { steps = 16, nth, ...match } = {}) {
  let direction = 1;
  let lastNode = null;
  for (let i = 0; i <= steps; i++) {
    const result = pickMatches(await nodes(page), target, match);
    const node = result ? resolveCandidate(result, target, { nth }) : null;
    if (node) {
      lastNode = node;
      if (isInViewport(node, view)) return node;
    }
    if (i === steps) break;
    if (node) direction = node.top < 0 ? -1 : 1;
    else if (i === Math.floor(steps / 2)) direction = -direction;
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, direction * 320);
    await page.waitForTimeout(300);
  }
  if (lastNode) {
    throw new Error(
      `捲動 ${steps} 次後「${String(target)}」仍在視窗外（位置 top=${Math.round(lastNode.top)}, bottom=${Math.round(lastNode.bottom)}, 視窗 ${view.width}×${view.height}），已中止點擊`,
    );
  }
  const list = await labelList(page);
  throw new Error(`捲動 ${steps} 次後仍找不到「${String(target)}」。目前的讀屏標籤：\n  ${list.join('\n  ')}`);
}

/// 點一個節點：先等它出現、必要時捲到看得見，停用的不點（丟出錯誤）。`offsetY` 點在節點下方（例如欄名下面的輸入框）。
export async function click(page, view, target, { timeout = 10000, offsetY = 0, allowDisabled = false, ...match } = {}) {
  await find(page, target, { timeout, ...match });
  const node = await reveal(page, view, target, match);
  if (node.disabled && !allowDisabled) throw new Error(`「${String(target)}」是停用的，沒有點`);
  const clickY = node.y + offsetY;
  if (clickY < 0 || clickY > view.height) {
    throw new Error(`「${String(target)}」點擊目標 y=${Math.round(clickY)} 超出視窗高度 ${view.height}，已中止點擊`);
  }
  await page.mouse.click(node.x, clickY);
  await page.waitForTimeout(350);
  return node;
}

/// 點文字欄並輸入：照欄名或占位字找輸入框（找不到輸入框時點欄名下方），先清空再逐字輸入；`enter` 時最後按回車。
export async function fill(page, view, label, text, { enter = false, clear = true } = {}) {
  const want = normalize(label);
  const isField = (node) =>
    ['input', 'textarea', 'textbox'].includes(node.role) && normalize(`${node.label} ${node.placeholder}`).includes(want);
  if ((await nodes(page)).some(isField)) await click(page, view, isField);
  else await click(page, view, label, { offsetY: 40 });
  if (clear) {
    await page.keyboard.press('Control+A');
    await page.keyboard.press('Backspace');
  }
  await page.keyboard.type(text, { delay: 20 });
  if (enter) await page.keyboard.press('Enter');
  await page.waitForTimeout(300);
}

/// 整頁的字（名稱與提示），已整理過全形標點與空白。
export async function screenText(page) {
  return (await nodes(page)).map((node) => normalize(`${node.label} ${node.description}`)).join('\n');
}

/// 等一段字出現（`gone` 時等它消失）；逾時丟出錯誤並附上目前的讀屏標籤清單。
export async function waitText(page, text, { timeout = 15000, gone = false } = {}) {
  const want = normalize(text);
  const start = Date.now();
  for (;;) {
    const present = (await screenText(page)).includes(want);
    if (present !== gone) return;
    if (Date.now() - start > timeout) {
      const list = await labelList(page);
      throw new Error(`等待逾時：「${text}」${gone ? '消失' : '出現'}（${timeout} 毫秒）。目前的讀屏標籤：\n  ${list.join('\n  ')}`);
    }
    await sleep(250);
  }
}

/// 整頁說明句的集合：畫面外的列不在讀屏樹裡，邊捲邊收集最底層節點的字與每個節點的提示，同一句只算一次。
/// 數「某句話出現在幾條說明裡」時用它。
export async function collectTexts(page, view, { steps = 20 } = {}) {
  const seen = new Set();
  let last = -1;
  let scrolled = 0;
  for (let i = 0; i < steps; i++) {
    for (const node of await nodes(page)) {
      if (node.description) seen.add(normalize(node.description));
      if (node.leaf && node.label) seen.add(normalize(node.label));
    }
    if (seen.size === last && i > 2) break;
    last = seen.size;
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, 400);
    scrolled++;
    await page.waitForTimeout(300);
  }
  // 捲回原處，接下來的點擊與截圖從頁面頂端開始。
  for (let i = 0; i < scrolled; i++) {
    await page.mouse.wheel(0, -400);
    await page.waitForTimeout(120);
  }
  await page.waitForTimeout(300);
  return [...seen];
}

/// 打開頁面並登入：新的瀏覽器分頁（照畫面設定大小、深淺色、觸控），擋掉外部字型，填憑據按「连接」；給了 `hash`
/// 時再前往（例如 `#/s/<會話>`）。會話頁上輸入權在別處時按「切换到这台」與「确认切换」（`takeInput`）。
export async function openApp(browser, backend, view, { hash, takeInput = true } = {}) {
  const context = await browser.newContext({
    viewport: { width: view.width, height: view.height },
    colorScheme: view.dark ? 'dark' : 'light',
    hasTouch: view.mobile,
    isMobile: view.mobile,
    // 螢幕倍率：預設 2；量 1.25、1.5 這類非整數倍率的畫面時在 view 帶 scale。
    deviceScaleFactor: view.scale ?? 2,
    timezoneId: 'Asia/Shanghai',
  });
  await context.addInitScript(
    ({ dark }) => {
      if (!localStorage.getItem('tap-code.app.prefs.json')) {
        localStorage.setItem('tap-code.app.prefs.json', JSON.stringify({ themeVariant: dark ? 'dark' : 'light' }));
      }
    },
    { dark: view.dark },
  );
  const page = await context.newPage();
  await page.route(/https?:\/\/[^/]*(gstatic|googleapis|google)\.com\//, (route) => route.abort());
  await page.goto(`${backend.url}/`);
  await page.waitForSelector('flutter-view', { timeout: 30000 });
  await enableSemantics(page);
  // 等待登入欄或已登入主畫面任一出現，避免讀屏樹剛開啟尚未畫完登入頁就略過。
  const readyState = await until(
    '登入頁或主畫面載入',
    async () => {
      const list = await nodes(page);
      if (list.some((node) => normalize(node.label).includes('访问凭据') && ['input', 'textbox'].includes(node.role))) {
        return 'login';
      }
      if (
        list.some((node) => ['新会话', '设置', '更多操作', '会话'].includes(normalize(node.label))) ||
        list.some((node) => normalize(node.label).includes('新会话'))
      ) {
        return 'app';
      }
      return null;
    },
    15000,
    250,
  );
  if (readyState === 'login') {
    await fill(page, view, '访问凭据', backend.token);
    await click(page, view, '连接', { role: 'button', exact: true });
    await waitText(page, '访问凭据', { gone: true, timeout: 20000 });
  }
  if (hash) {
    await page.goto(`${backend.url}/${hash}`);
    // 讀屏模式下剛登入就到有自動焦點的輸入框，打的字只進瀏覽器的欄位、App 收不到；只換 hash 不會重新載入，這裡重新整理一次。
    if (readyState === 'login') await page.reload();
    await page.waitForSelector('flutter-view', { timeout: 30000 });
    await page.waitForTimeout(1200);
    await enableSemantics(page);
    if (takeInput) await takeInputHere(page, view);
  }
  return page;
}

/// 從空白頁打開帶 `#` 的網址，跟沒有開著頁面時點通知一樣。已登入的頁面直接換 `#` 再重新載入的話，連結會在重新載入前就被處理掉。
export async function openFresh(page, backend, view, hash) {
  await page.goto('about:blank');
  await page.goto(`${backend.url}/${hash}`);
  await page.waitForSelector('flutter-view', { timeout: 30000 });
  await page.waitForTimeout(1200);
  await enableSemantics(page);
  await takeInputHere(page, view);
}

/// 輸入權在別的裝置上時（新的分頁算另一台）：按「切换到这台」，有確認對話框時按「确认切换」。
export async function takeInputHere(page, view) {
  const button = await find(page, '切换到这台', { timeout: 2500, role: 'button', exact: true }).catch(() => null);
  if (!button) return false;
  await click(page, view, '切换到这台', { role: 'button', exact: true });
  const confirm = await find(page, '确认切换', { timeout: 3000, role: 'button', exact: true }).catch(() => null);
  if (confirm) await click(page, view, '确认切换', { role: 'button', exact: true });
  await page.waitForTimeout(800);
  return true;
}

/// 手機上側欄收著時點左上角按鈕展開側欄。
export async function ensureSidebarOpen(page, view) {
  if (!view.mobile) return;
  if (pickMatches(await nodes(page), '设置', { role: 'button', exact: true })) return;
  const corner = (await nodes(page))
    .filter((node) => node.role === 'button' && node.x < 70 && node.y < 80)
    .sort((a, b) => a.x + a.y - (b.x + b.y))[0];
  if (corner) {
    await page.mouse.click(corner.x, corner.y);
    await page.waitForTimeout(700);
  }
}

/// 打開設定（`category` 是左欄或首頁的分類名，例如「外观」「Agent」「执行机器」）。手機上側欄收著時先點左上角打開。
export async function openSettings(page, view, category) {
  await ensureSidebarOpen(page, view);
  await click(page, view, '设置', { role: 'button', exact: true });
  await page.waitForTimeout(600);
  if (category) {
    await click(page, view, category);
    await page.waitForTimeout(600);
  }
}

/// 打開團隊頁或切換團隊分頁：給了 `teamName` 時先從側欄點開該團隊（手機會先展開側欄）；
/// 接著切到 `tab`（預設 `'面板'`，可傳 `'对话'`、`'团队动态'` 或 `null` 保持現有分頁）。
export async function openTeamPage(page, view, { teamName, tab = '面板' } = {}) {
  if (teamName) {
    await ensureSidebarOpen(page, view);
    await click(page, view, teamName);
    await page.waitForTimeout(800);
  }
  if (tab) {
    await click(page, view, tab, { exact: true });
    await page.waitForTimeout(600);
    if (tab === '面板') await waitText(page, '概览', { timeout: 15000 });
  }
}

/// 在統籌會話頁打開「团队设置与归档」（「更多操作」→「团队设置与归档…」）。
export async function openTeamSettings(page, view) {
  await click(page, view, '更多操作', { role: 'button', exact: true });
  await click(page, view, '团队设置与归档');
  await waitText(page, '团队配置');
}

// ---- 報告與截圖 ----

/// 通過與失敗的報告：`check(view, name, ok, detail)`；`write()` 寫 report.json 與 report.md。
export class Report {
  constructor(dir) {
    this.dir = dir;
    this.checks = [];
    this.shots = [];
  }

  check(view, name, ok, detail = '') {
    const entry = { view: view?.id ?? view ?? '', name, ok: !!ok, detail: String(detail ?? '') };
    this.checks.push(entry);
    console.log(`[${entry.ok ? '通過' : '失敗'}] ${entry.view} ${name}${entry.detail ? ` — ${entry.detail}` : ''}`);
    return entry.ok;
  }

  get failed() {
    return this.checks.filter((entry) => !entry.ok).length;
  }

  write() {
    fs.mkdirSync(this.dir, { recursive: true });
    fs.writeFileSync(path.join(this.dir, 'report.json'), JSON.stringify({ checks: this.checks, shots: this.shots }, null, 1));
    const lines = [
      '# 預覽報告',
      '',
      `檢查 ${this.checks.length} 項，通過 ${this.checks.length - this.failed} 項，失敗 ${this.failed} 項。`,
      '',
      ...this.checks.map(
        (entry) => `- ${entry.ok ? '通過' : '失敗'}　${entry.view}　${entry.name}${entry.detail ? `：${entry.detail}` : ''}`,
      ),
      '',
      '截圖：',
      ...this.shots.map((shot) => `- ${path.basename(shot)}`),
      '',
    ];
    fs.writeFileSync(path.join(this.dir, 'report.md'), lines.join('\n'));
  }
}

/// 截圖：`<名稱>-<畫面 id>.png`，存在報告的目錄。
export async function shoot(page, report, view, name) {
  await page.waitForTimeout(400);
  const file = path.join(report.dir, `${name}-${view.id}.png`);
  fs.mkdirSync(report.dir, { recursive: true });
  await page.screenshot({ path: file });
  report.shots.push(file);
  return file;
}

/// 跑一次預覽：讀參數、啟動測試後端與瀏覽器，交給 `main`；不論成敗或中斷都收掉瀏覽器與測試後端、
/// 確認沒有留下程序、刪除暫存目錄並寫出報告。
export async function run(main, { hold = false, startupTimeout, env } = {}) {
  const opts = options();
  const report = new Report(opts.out);
  const { chromium } = loadPlaywright();
  let backend = null;
  let browser = null;
  let proxy = null;

  const onInterrupt = (signal) => {
    report.check('', '中斷', false, `收到 ${signal}，提早結束預覽`);
    try {
      report.write();
    } catch {}
    try {
      browser?.process?.()?.kill('SIGTERM');
    } catch {}
    proxy?.close();
  };
  interruptHandlers.add(onInterrupt);

  try {
    const dev = opts.devWeb ? await devCommand(opts.devWeb, 'status') : null;
    backend = await startBackend({
      server: opts.server,
      app: dev?.staticDir ?? opts.app,
      bridge: opts.bridge,
      hold,
      keep: opts.keep,
      startupTimeout,
      env,
    });
    if (dev) {
      proxy = await startDevProxy({ flutter: dev.url, backend: backend.url });
      backend.url = proxy.url;
      await until('Flutter debug 網頁伺服器就緒', async () => {
        try {
          const res = await fetch(`${proxy.url}/`, { signal: AbortSignal.timeout(2000) });
          await res.body?.cancel();
          return res.ok;
        } catch {
          return false;
        }
      }, 240_000);
    }
    browser = await chromium.launch();
    const eachView = async (fn, { open = {} } = {}) => {
      for (const view of opts.views) {
        const setup = typeof open === 'function' ? await open(view) : open;
        let page = null;
        try {
          page = await openApp(browser, backend, view, setup);
          await fn({
            page,
            view,
            shoot: (name) => shoot(page, report, view, name),
            check: (name, ok, detail) => report.check(view, name, ok, detail),
          });
        } catch (error) {
          report.check(view, '流程', false, String(error?.message ?? error).slice(0, 2000));
          if (page) await shoot(page, report, view, 'error').catch(() => {});
        } finally {
          await page?.context().close().catch(() => {});
        }
      }
    };
    await main({ backend, browser, report, opts, eachView });
  } catch (error) {
    report.check('', '執行', false, String(error?.stack ?? error).slice(0, 2000));
  } finally {
    interruptHandlers.delete(onInterrupt);
    await browser?.close().catch(() => {});
    proxy?.close();
    if (backend) {
      await backend.stop().catch(() => {});
      await sleep(500);
      try {
        const left = backend.leftovers();
        report.check('', '收尾：測試後端、保管程序與假的 CLI 都已結束', left.length === 0, left.join('；'));
      } catch (error) {
        report.check('', '收尾：測試後端、保管程序與假的 CLI 都已結束', false, String(error?.message ?? error));
      }
      backend.cleanup();
    }
    report.write();
    console.log(`檢查 ${report.checks.length} 項，失敗 ${report.failed} 項；報告在 ${report.dir}`);
  }
  process.exitCode = report.failed ? 1 : 0;
  return report;
}

export { REPO };
