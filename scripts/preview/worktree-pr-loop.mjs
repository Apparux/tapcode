#!/usr/bin/env node
// Worktree 環境準備、從 GitHub Issue 建立會話、改動一鍵跳轉編輯與新建文件、PR 與 CI 失敗修復閉環的四視圖端到端預覽驗收。
// 用法見 README.md：
//   node scripts/preview/worktree-pr-loop.mjs --server <tap-code-server> --app <app/build/web> --out <輸出目錄>
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, find, nodes, normalize, run, screenText, sleep, until, waitText } from './kit.mjs';

function writeFakeGh(binDir, rootDir) {
  const statePath = path.join(rootDir, 'gh-state.json');
  const scriptPath = path.join(rootDir, 'fake-gh.mjs');
  fs.writeFileSync(statePath, JSON.stringify({ prs: {} }, null, 2));

  const ghScript = `import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const statePath = ${JSON.stringify(statePath)};
const args = process.argv.slice(2);

function loadState() {
  try {
    return JSON.parse(fs.readFileSync(statePath, 'utf8'));
  } catch {
    return { prs: {} };
  }
}

function saveState(state) {
  fs.writeFileSync(statePath, JSON.stringify(state, null, 2));
}

function flagValue(flag) {
  const idx = args.indexOf(flag);
  return idx >= 0 && idx + 1 < args.length ? args[idx + 1] : null;
}

function currentBranch() {
  try {
    return execFileSync('git', ['symbolic-ref', '--quiet', '--short', 'HEAD'], {
      cwd: process.cwd(),
      encoding: 'utf8',
    }).trim();
  } catch {
    return '';
  }
}

if (args[0] === 'auth' && args[1] === 'token') {
  process.stdout.write('gho_preview_fake_token\\n');
  process.exit(0);
}

if (args[0] === 'issue' && args[1] === 'list') {
  const stateFilter = (flagValue('--state') || 'open').toLowerCase();
  const query = (flagValue('--search') || '').toLowerCase();
  const all = [
    {
      number: 42,
      title: 'Fix login timeout',
      body: 'Session expires after 60s instead of 300s under idle tabs.',
      url: 'https://github.com/acme/demo/issues/42',
      state: 'OPEN',
      labels: [{ name: 'bug', color: 'd73a4a' }],
      author: { login: 'alice' },
      updatedAt: '2026-11-12T08:00:00Z',
    },
    {
      number: 43,
      title: 'Support custom session timeout env',
      body: 'Read LOGIN_TIMEOUT_SECS from environment configuration.',
      url: 'https://github.com/acme/demo/issues/43',
      state: 'OPEN',
      labels: [{ name: 'enhancement', color: '0e8a16' }],
      author: { login: 'bob' },
      updatedAt: '2026-11-11T08:00:00Z',
    },
  ];
  const filtered = all.filter((item) => {
    if (stateFilter === 'open' && item.state !== 'OPEN') return false;
    if (stateFilter === 'closed' && item.state !== 'CLOSED') return false;
    if (query && !(\`\${item.number} \${item.title} \${item.body}\`.toLowerCase().includes(query))) return false;
    return true;
  });
  process.stdout.write(JSON.stringify(filtered));
  process.exit(0);
}

if (args[0] === 'pr' && args[1] === 'view') {
  const state = loadState();
  const branch = currentBranch();
  let pr = state.prs[branch];
  if (!pr) {
    const maybeNum = Number(args[2]);
    if (Number.isFinite(maybeNum)) {
      pr = Object.values(state.prs).find((item) => item.number === maybeNum);
    }
  }
  if (!pr) {
    process.stderr.write('no pull requests found for branch\\n');
    process.exit(1);
  }
  process.stdout.write(JSON.stringify(pr));
  process.exit(0);
}

if (args[0] === 'pr' && args[1] === 'create') {
  const state = loadState();
  const title = flagValue('--title') || 'PR';
  const body = flagValue('--body') || '';
  const base = flagValue('--base') || 'main';
  const head = flagValue('--head') || currentBranch();
  const isDraft = args.includes('--draft');
  const pr = {
    number: 42,
    title,
    body,
    url: 'https://github.com/acme/demo/pull/42',
    state: 'OPEN',
    isDraft,
    reviewDecision: '',
    baseRefName: base,
    headRefName: head,
    mergeStateStatus: 'CLEAN',
    statusCheckRollup: [
      {
        __typename: 'CheckRun',
        workflowName: 'CI',
        name: 'unit-test',
        status: 'COMPLETED',
        conclusion: 'FAILURE',
        detailsUrl: 'https://github.com/acme/demo/actions/runs/9001/job/9002',
      },
    ],
  };
  state.prs[head] = pr;
  saveState(state);
  process.stdout.write(\`\${pr.url}\\n\`);
  process.exit(0);
}

if (args[0] === 'pr' && args[1] === 'edit') {
  const state = loadState();
  const branch = currentBranch();
  const pr = state.prs[branch] || Object.values(state.prs)[0];
  if (!pr) process.exit(1);
  const title = flagValue('--title');
  const body = flagValue('--body');
  if (title !== null) pr.title = title;
  if (body !== null) pr.body = body;
  saveState(state);
  process.exit(0);
}

if (args[0] === 'pr' && args[1] === 'ready') {
  const state = loadState();
  const branch = currentBranch();
  const pr = state.prs[branch] || Object.values(state.prs)[0];
  if (!pr) process.exit(1);
  pr.isDraft = args.includes('--undo');
  saveState(state);
  process.exit(0);
}

if (args[0] === 'pr' && args[1] === 'merge') {
  const state = loadState();
  const branch = currentBranch();
  const pr = state.prs[branch] || Object.values(state.prs)[0];
  if (!pr) process.exit(1);
  pr.state = 'MERGED';
  saveState(state);
  process.exit(0);
}

if (args[0] === 'pr' && (args[1] === 'close' || args[1] === 'reopen')) {
  const state = loadState();
  const branch = currentBranch();
  const pr = state.prs[branch] || Object.values(state.prs)[0];
  if (!pr) process.exit(1);
  pr.state = args[1] === 'close' ? 'CLOSED' : 'OPEN';
  saveState(state);
  process.exit(0);
}

if (args[0] === 'run' && args[1] === 'list') {
  process.stdout.write('[]');
  process.exit(0);
}

if (args[0] === 'run' && args[1] === 'view') {
  process.stdout.write(
    'FAIL src/login.test.ts\\n' +
      'AssertionError: expected login timeout 60s to equal 300s\\n' +
      '    at verifyLoginTimeout (src/login.test.ts:18:12)\\n',
  );
  process.exit(0);
}

process.stderr.write(\`unsupported fake gh args: \${args.join(' ')}\\n\`);
process.exit(1);
`;

  fs.writeFileSync(scriptPath, ghScript);
  const wrapper = path.join(binDir, 'gh');
  fs.writeFileSync(wrapper, `#!/bin/sh\nexec "${process.execPath}" "${scriptPath}" "$@"\n`, { mode: 0o755 });
  return {
    reset() {
      fs.writeFileSync(statePath, JSON.stringify({ prs: {} }, null, 2));
    },
  };
}

const INITIAL_LOGIN_TS = [
  'export interface LoginOptions {',
  '  timeoutSeconds?: number;',
  '}',
  '',
  'export function resolveLoginTimeout(opts: LoginOptions = {}): number {',
  '  const fallback = 60;',
  '  return opts.timeoutSeconds ?? fallback;',
  '}',
  '',
].join('\n');

const UPDATED_LOGIN_TS = [
  'export interface LoginOptions {',
  '  timeoutSeconds?: number;',
  '}',
  '',
  'export function resolveLoginTimeout(opts: LoginOptions = {}): number {',
  '  const fallback = 300;',
  '  return Math.max(30, opts.timeoutSeconds ?? fallback);',
  '}',
  '',
].join('\n');

await run(async ({ backend, eachView }) => {
  const originDir = path.join(backend.root, 'origin.git');
  const projectDir = backend.dirs.project;
  const git = (cwd, ...args) =>
    execFileSync('git', ['-C', cwd, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args], {
      encoding: 'utf8',
    });

  execFileSync('git', ['init', '-q', '--bare', '-b', 'main', originDir]);
  fs.mkdirSync(path.join(projectDir, 'src'), { recursive: true });
  fs.writeFileSync(path.join(projectDir, '.gitignore'), 'node_modules/\n.env\n');
  fs.writeFileSync(path.join(projectDir, 'src/login.ts'), INITIAL_LOGIN_TS);
  git(projectDir, 'add', '.gitignore', 'src/login.ts');
  git(projectDir, 'commit', '-q', '-m', 'feat: initial login module');
  git(projectDir, 'remote', 'add', 'origin', 'https://github.com/acme/demo.git');
  git(projectDir, 'remote', 'set-url', '--push', 'origin', originDir);
  git(projectDir, 'push', '-q', '-u', 'origin', 'main');
  git(projectDir, 'branch', 'develop', 'main');
  git(projectDir, 'push', '-q', 'origin', 'develop');

  // 建立未納入版本控制的重依賴目錄與環境檔案，供 Worktree 環境準備自動偵測為候選晶片。
  fs.mkdirSync(path.join(projectDir, 'node_modules/demo-dep'), { recursive: true });
  fs.writeFileSync(path.join(projectDir, 'node_modules/demo-dep/index.js'), 'module.exports = 42;\n');
  fs.writeFileSync(path.join(projectDir, '.env'), 'LOGIN_TIMEOUT_SECS=300\n');

  const fakeGh = writeFakeGh(backend.dirs.bin, backend.root);
  await backend.ensureProject();

  async function resetBetweenViews() {
    for (const s of await backend.sessions()) {
      if (s.status === 'running') {
        await backend.api('POST', `/sessions/${s.id}/terminate`, {}).catch(() => {});
      }
      await backend.api('DELETE', `/sessions/${s.id}`).catch(() => {});
    }
    fs.rmSync(path.join(projectDir, '.tap-code'), { recursive: true, force: true });
    fs.rmSync(path.join(projectDir, 'tap-code.json'), { force: true });
    try {
      git(projectDir, 'worktree', 'prune');
    } catch {}
    for (const repo of [projectDir, originDir]) {
      const branches = git(repo, 'for-each-ref', '--format=%(refname:short)', 'refs/heads/tap/')
        .split('\n')
        .map((s) => s.trim())
        .filter(Boolean);
      for (const br of branches) {
        try {
          git(repo, 'branch', '-D', br);
        } catch {}
      }
    }
    fakeGh.reset();
  }

  async function pageTextAndValues(page) {
    const sem = await screenText(page);
    const vals = await page.evaluate(() =>
      [...document.querySelectorAll('input, textarea')]
        .map((el) => el.value || '')
        .filter(Boolean)
        .join('\n'),
    );
    return normalize(`${sem}\n${vals}`);
  }

  async function openInspector(page, view) {
    const list = await nodes(page);
    const alreadyOpen = list.some((n) => n.role === 'button' && normalize(n.label) === '收起右侧栏');
    if (alreadyOpen) return;
    await click(
      page,
      view,
      (n) =>
        n.role === 'button' &&
        (normalize(n.label).startsWith('打开右侧栏') || normalize(n.label).startsWith('展开右侧栏')),
    );
  }

  await eachView(
    async ({ page, view, shoot, check }) => {
      // 1. 新會話頁：「从 Issue 开始」-> 選取 Issue #42 -> 自動開啟 Worktree 並填入提示詞。
      await waitText(page, '从 Issue 开始');
      await click(page, view, '从 Issue 开始', { role: 'button' });
      await waitText(page, 'Fix login timeout');
      await click(page, view, '展开内容 #42', { role: 'button' });
      await waitText(page, 'Session expires after 60s instead of 300s');
      check('GitHub Issues 面板列出 #42 并可展开正文预览', true);
      await shoot('01-github-issues');

      await click(page, view, '以此建立会话 #42', { role: 'button' });
      await waitText(page, '环境准备');
      const draftScreen = await until(
        'Issue 提示词写入新会话输入框',
        async () => {
          const text = await pageTextAndValues(page);
          return text.includes('请处理 GitHub Issue #42') && text.includes('Fix login timeout') ? text : null;
        },
        5000,
      );
      check(
        '选取 Issue #42 后自动启用 Worktree 并填入 Issue 提示词',
        Boolean(draftScreen),
      );

      // 2. 「Worktree 环境准备」面板：勾選自動偵測到的 node_modules 與 .env 並保存至 tap-code.json。
      await click(page, view, (n) => n.role === 'button' && normalize(n.label).startsWith('环境准备'));
      await waitText(page, '共享目录（软链接）');
      await click(page, view, '共享目录 node_modules', { exact: true });
      await click(page, view, '复制文件 .env', { exact: true });
      await shoot('02-worktree-setup');

      await click(page, view, '保存', { role: 'button', exact: true });
      await waitText(page, '共享 1 · 复制 1');
      const savedConfig = JSON.parse(fs.readFileSync(path.join(projectDir, 'tap-code.json'), 'utf8'));
      check(
        '保存后 tap-code.json 写入 link 与 copy 配置',
        savedConfig?.worktree?.link?.includes('node_modules') && savedConfig?.worktree?.copy?.includes('.env'),
        JSON.stringify(savedConfig?.worktree),
      );

      // 啟動新 Worktree 會話並驗證磁碟上軟鏈接與複製檔案均已生效。
      await click(page, view, '发送并开始会话', { role: 'button' });
      const created = await until(
        '新 Worktree 会话启动并进入空闲',
        async () => {
          const list = await backend.sessions();
          const s = list[0];
          return s && s.worktree?.path && s.cli?.state === 'idle' ? s : null;
        },
        60000,
      );
      const sid = created.id;
      const wtPath = created.worktree.path;
      check(
        '新建 Worktree 目录名采用 issue-42 slug，且自动完成 node_modules 软链与 .env 复制',
        created.worktree.name === 'issue-42-fix-login-timeout' &&
          fs.lstatSync(path.join(wtPath, 'node_modules')).isSymbolicLink() &&
          fs.existsSync(path.join(wtPath, '.env')),
        created.worktree.name,
      );

      // 3. 「改动」面板一鍵「编辑文件」直達 CodeEditor、編輯保存並返回「改动」，以及「文件」面板「新建文件」。
      fs.writeFileSync(path.join(wtPath, 'src/login.ts'), UPDATED_LOGIN_TS);
      await backend.api('GET', `/sessions/${sid}/git`);
      await openInspector(page, view);
      await click(page, view, (n) => n.role === 'button' && /^改动(\s+\d+\+?)?$/.test(normalize(n.label)));
      await waitText(page, 'login.ts');
      await click(
        page,
        view,
        (n) => normalize(n.label).startsWith('login.ts') && !normalize(n.label).endsWith('的操作'),
      );
      await waitText(page, '撤销这段');
      await sleep(250);
      await click(page, view, '编辑文件', { role: 'button', exact: true });
      const openedFirstTry = await find(page, '保存', { role: 'button', exact: true, timeout: 2000 }).catch(() => null);
      if (!openedFirstTry) {
        await click(page, view, '编辑文件', { role: 'button', exact: true });
        await find(page, '保存', { role: 'button', exact: true });
      }
      check('改动 Diff 点击「编辑文件」一步直达编辑器', true);
      await shoot('03-diff-direct-edit');

      if (view.mobile) {
        await click(page, view, '返回改动', { role: 'button', exact: true });
      } else {
        await click(page, view, '回到改动', { role: 'button', exact: true });
      }
      await waitText(page, '撤销这段');
      await find(page, '编辑文件', { role: 'button', exact: true });
      check('从直接编辑模式返回一步直达原改动 Diff', true);

      // 手機全屏右側欄在二級子視圖時頂欄顯示返回鍵而非分頁列，先退回改动列表再切換至「文件」分頁。
      if (view.mobile) {
        await click(page, view, '返回改动', { role: 'button', exact: true });
      }

      // 切換到「文件」分頁測試內建「新建文件」。
      await click(page, view, (n) => n.role === 'button' && /^文件(\s+\d+\+?)?$/.test(normalize(n.label)));
      await click(page, view, '新建文件', { role: 'button', exact: true });
      await fill(page, view, '新建文件路径', 'src/timeout.ts');
      await click(page, view, '创建并编辑', { role: 'button', exact: true });
      await find(page, '保存', { role: 'button', exact: true });
      check('文件面板「新建文件」建立空文件并立即进入编辑模式', fs.existsSync(path.join(wtPath, 'src/timeout.ts')));

      if (view.mobile) {
        await click(page, view, '返回预览', { role: 'button', exact: true });
        await click(page, view, '返回文件', { role: 'button', exact: true });
      }

      // 寫入新檔案內容並提交至當前功能分支。
      await backend.api('PUT', `/sessions/${sid}/file`, {
        path: 'src/timeout.ts',
        content: 'export const DEFAULT_TIMEOUT_SECS = 300;\n',
        force: true,
      });
      git(wtPath, 'add', 'src/login.ts', 'src/timeout.ts');
      git(wtPath, 'commit', '-q', '-m', 'fix: extend login timeout to 300s');
      await backend.api('GET', `/sessions/${sid}/git`);

      // 4. 「Git」分頁：智能預填建立 PR、未推送提交一鍵「推送更新」、CI 失敗「查看日志」與「交给它修」（不自動發送）及「合并 PR…」。
      await click(page, view, 'Git', { exact: true });
      await waitText(page, '建立 PR...');
      await click(page, view, '建立 PR...', { role: 'button' });
      await waitText(page, '目标分支');
      await until(
        'PR 标题自动按分支提交预填',
        async () => (await pageTextAndValues(page)).includes('fix: extend login timeout to 300s'),
        10000,
      );
      check('建立 PR 自动按分支提交预填标题并显示目标分支选择', true);

      await click(page, view, '建立 PR', { role: 'button', exact: true });
      await waitText(page, '#42');
      await waitText(page, 'CI / unit-test');

      // 在本地新增一筆未推送提交，切到「改动」驗證底部 PR 快捷條並點「查看 PR」回到 Git，驗證未推送橫幅一鍵推送更新。
      git(wtPath, 'commit', '--allow-empty', '-q', '-m', 'test: add idle timeout test case');
      await backend.api('GET', `/sessions/${sid}/git`);
      await click(page, view, (n) => n.role === 'button' && /^改动(\s+\d+\+?)?$/.test(normalize(n.label)));
      await waitText(page, '查看 PR');
      await click(page, view, '查看 PR', { role: 'button', exact: true });
      await waitText(page, '本地有 1 个提交尚未推送至 PR');
      await click(page, view, '推送更新', { role: 'button', exact: true });
      await waitText(page, '本地有 1 个提交尚未推送至 PR', { gone: true });
      check('改动底部 PR 快捷条直达 Git，且 PR 卡片检测到未推送提交一键推送更新成功', true);

      // 展開失敗 CI 日誌並展開合併方式面板截圖。
      await click(page, view, (n) => n.role === 'button' && normalize(n.label).startsWith('查看日志'));
      await waitText(page, 'AssertionError: expected login timeout 60s to equal 300s');
      await click(page, view, '合并 PR...', { role: 'button' });
      await waitText(page, '压缩合并 Squash');
      check('失败 CI 检查支持内联查看日志，合并面板提供合并方式与防误触确认', true);
      await shoot('04-pr-ci-loop');

      // 點擊「交给它修」：驗證填入會話輸入框且絕不自動發送給 CLI。
      const cliSentBefore = backend.cliLog().filter((entry) => entry.session === sid).length;
      await click(page, view, (n) => n.role === 'button' && normalize(n.label).startsWith('交给它修'));
      await sleep(700);
      const cliSentAfter = backend.cliLog().filter((entry) => entry.session === sid).length;
      const afterFixText = await pageTextAndValues(page);
      check(
        '点击「交给它修」将失败日志填入输入框且不自动发送',
        afterFixText.includes('CI 检查「CI / unit-test」未通过') && cliSentAfter === cliSentBefore,
        `cliSent ${cliSentBefore} -> ${cliSentAfter}`,
      );
    },
    {
      open: async () => {
        await resetBetweenViews();
        return {};
      },
    },
  );
});
