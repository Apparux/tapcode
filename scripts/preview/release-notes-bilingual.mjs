#!/usr/bin/env node
// 預覽：「软件更新」頁的更新日志按簡體中文與英文對照顯示，接真的測試後端與 scripts/release-notes.sh 產生的說明。
// - 暫存 git 倉裡做幾個提交（兩個寫 Release-Note-zh／en、一個只寫中文、一個不寫），以 release-notes.sh 產生
//   core-pre-0.0.5 的 Release 說明（私有倉格式，含「下载哪个」與「### 更新记录 / Changelog」）；
// - 本機的假 GitHub API（TAP_CODE_UPDATE_API）提供這一版，假的部署版面（TAP_CODE_RELEASE_DIR）裝著 pre-0.0.4；
// - 測試後端檢查更新後，頁面的更新日志每條中文下面接英文，不寫 trailer 的提交不列。
// 用法見 README.md：node scripts/preview/release-notes-bilingual.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { execFileSync } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { REPO, click, fill, find, openSettings, reveal, run, screenText, until, waitText } from './kit.mjs';

const root = realpathSync(mkdtempSync('/var/tmp/preview-notes-'));
const ENGLISH = 'Shared folders can now update a replica to the latest version in one click';

// 1. 暫存 git 倉與 release-notes.sh 產生的說明。
const src = join(root, 'src');
mkdirSync(join(src, 'server'), { recursive: true });
const git = (...args) =>
  execFileSync('git', ['-c', 'user.name=preview', '-c', 'user.email=preview@example.org', ...args], {
    cwd: src,
    encoding: 'utf8',
  }).trim();
let serial = 0;
const commit = (message) => {
  writeFileSync(join(src, 'server/main.rs'), `// ${++serial}\n`);
  git('add', 'server/main.rs');
  git('commit', '-q', '-m', message);
  return git('rev-parse', 'HEAD');
};
git('init', '-q', '-b', 'main');
const since = commit('init');
commit('後端只調整測試，不寫更新記錄');
commit('終端偶爾重複一行\n\nRelease-Note-zh: 修复终端偶尔重复显示一行');
commit(
  '推送被拒時改在會話中合併\n\nRelease-Note-zh: 推送被拒时改为在会话中合并\nRelease-Note-en: Rejected pushes are now resolved by merging in the session',
);
commit(`共享文件夾的副本一鍵更新\n\nRelease-Note-zh: 共享文件夹的副本页可一键更新到最新\nRelease-Note-en: ${ENGLISH}`);
const body = execFileSync('bash', [join(REPO, 'scripts/release-notes.sh'), 'HEAD'], {
  cwd: src,
  encoding: 'utf8',
  env: {
    PATH: process.env.PATH,
    HOME: process.env.HOME,
    LANG: process.env.LANG ?? 'C.UTF-8',
    TAP_CODE_RELEASE_SRC: src,
    TAP_CODE_RELEASE_LINE: 'core',
    TAP_CODE_RELEASE_VERSION: 'pre-0.0.5',
    TAP_CODE_RELEASE_PLATFORMS: 'linux-x64,macos-arm64,windows-x64',
    TAP_CODE_SINCE_COMMIT: since,
  },
});
writeFileSync(join(root, 'release-body.md'), body);

// 2. 假的部署版面：<root>/tap-code/releases/pre-0.0.4（後端執行檔只要是檔案、有網頁版）與連到它的 current。
const install = join(root, 'tap-code');
const installed = join(install, 'releases/pre-0.0.4');
mkdirSync(join(installed, 'app-web'), { recursive: true });
writeFileSync(join(installed, 'tap-code-server'), '');
writeFileSync(join(installed, 'app-web/index.html'), '<html></html>\n');
const releaseInfo = (version) =>
  JSON.stringify({ version, channel: 'preview', serverVersion: '253', webVersion: version, webBuild: '437' });
writeFileSync(join(installed, 'release.json'), `${releaseInfo('pre-0.0.4')}\n`);
symlinkSync('releases/pre-0.0.4', join(install, 'current'));

// 3. 假的 GitHub API：只有 core-pre-0.0.5 一版（版本資訊、Linux 包與校驗碼），說明是上面產生的那一份。
const files = new Map([
  [1, `${releaseInfo('pre-0.0.5')}\n`],
  [2, 'bundle'],
  [3, '0000  tap-code-core-pre-0.0.5-linux-x64.tar.gz\n'],
]);
let api = '';
const asset = (id, name) => ({ id, name, size: files.get(id).length, url: `${api}/assets/${id}` });
const github = createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  if (url.pathname === '/repos/o/r/releases') {
    const list =
      url.searchParams.get('page') === '1'
        ? [
            {
              tag_name: 'core-pre-0.0.5',
              draft: false,
              prerelease: true,
              body,
              published_at: '2026-12-19T08:00:00Z',
              assets: [
                asset(1, 'tap-code-core-pre-0.0.5-release.json'),
                asset(2, 'tap-code-core-pre-0.0.5-linux-x64.tar.gz'),
                asset(3, 'tap-code-core-pre-0.0.5-linux-x64.tar.gz.sha256'),
              ],
            },
          ]
        : [];
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(list));
    return;
  }
  const id = Number(url.pathname.match(/^\/assets\/(\d+)$/)?.[1]);
  if (files.has(id)) {
    res.writeHead(200, { 'Content-Type': 'application/octet-stream' });
    res.end(files.get(id));
    return;
  }
  res.writeHead(404, { 'Content-Type': 'application/json' });
  res.end('{"message":"Not Found"}');
});
await new Promise((resolve) => github.listen(0, '127.0.0.1', resolve));
api = `http://127.0.0.1:${github.address().port}`;

try {
  await run(
    async ({ backend, eachView, report }) => {
      report.check('', 'release-notes.sh 的說明：段標題雙語、英文縮排續行、不列沒寫 trailer 的提交',
        body.includes('### 更新记录 / Changelog') &&
          body.includes(`- 共享文件夹的副本页可一键更新到最新\n  ${ENGLISH}\n`) &&
          body.includes('- 修复终端偶尔重复显示一行\n') &&
          !body.includes('後端只調整測試'),
        body.slice(body.indexOf('### 更新记录')),
      );
      await backend.api('POST', '/system/update/check');
      const status = await until(
        '測試後端讀到 core-pre-0.0.5 的說明',
        async () => {
          const value = await backend.api('GET', '/system/update');
          return value?.latest?.version === 'pre-0.0.5' ? value : null;
        },
        20000,
      );
      report.check(
        '',
        '測試後端的 releaseNotes 保留英文的縮排續行',
        status.latest.releaseNotes.includes(`\n  ${ENGLISH}`),
        status.latest.releaseNotes,
      );
      await eachView(async ({ page, view, shoot, check }) => {
        if (!view.mobile) {
          await openSettings(page, view);
          let nav = await find(page, '软件更新');
          for (let i = 0; i < 8 && nav.bottom > view.height - 24; i++) {
            await page.mouse.move(nav.x, Math.floor(view.height / 2));
            await page.mouse.wheel(0, 320);
            await page.waitForTimeout(250);
            const next = await find(page, '软件更新');
            if (Math.abs(next.y - nav.y) < 1) break;
            nav = next;
          }
          if (nav.bottom <= view.height - 8) {
            await page.mouse.click(nav.x, nav.y);
            await page.waitForTimeout(600);
          } else {
            await fill(page, view, '搜索设置', '软件更新', { enter: true });
            await page.waitForTimeout(600);
          }
        } else {
          await openSettings(page, view, '软件更新');
        }
        await waitText(page, '更新日志');
        // 中文與英文是同一條（讀屏讀成一句），只有中文的那一條照舊，且不得夾帶「下载哪个」表格。
        const item = await reveal(page, view, (node) => node.label.includes('共享文件夹的副本页可一键更新到最新'));
        check(
          '同一条里中文下面接英文',
          item.label.replace(/\s+/g, ' ').includes(`共享文件夹的副本页可一键更新到最新 ${ENGLISH}`),
          item.label,
        );
        await waitText(page, '修复终端偶尔重复显示一行');
        await waitText(page, 'Rejected pushes are now resolved by merging in the session');
        const text = await screenText(page);
        check('不写 trailer 的提交不列', !text.includes('後端只調整測試'));
        check('更新日志不含 GitHub 下载对照表', !text.includes('下载哪个'));
        // 捲動內容區把「更新日志」卡片完整捲進可視區再截圖（電腦版設定是置中對話框，右欄需要再往下捲）。
        await page.mouse.move(
          Math.floor(view.mobile ? view.width / 2 : view.width * 0.6),
          Math.floor(view.height / 2),
        );
        await page.mouse.wheel(0, 420);
        await page.waitForTimeout(350);
        await shoot('release-notes');
      });
    },
    {
      env: {
        TAP_CODE_RELEASE_DIR: join(install, 'current'),
        TAP_CODE_UPDATE_API: api,
        TAP_CODE_UPDATE_WEB: api,
        TAP_CODE_UPDATE_REPO: 'o/r',
      },
    },
  );
} finally {
  github.close();
  rmSync(root, { recursive: true, force: true });
}
