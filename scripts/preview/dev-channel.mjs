#!/usr/bin/env node
// 預覽：「软件更新」頁的「开发环境」獨立開關、三頻道切換（正式版／预览版／开发版）與中英文獨立更新日誌切換：
// - 公開倉庫 tapaixx/Tap-Code 拒絕任何 Authorization 標頭（驗證正式版與預覽版絕不帶憑據）；
// - 私有倉庫 myorg/private-tap 要求 Authorization: Bearer dev-secret-token，提供 core-dev-0.0.5；
// - 桌面／手機、淺色／深色四視圖驗證：未啟用開發環境時不彈出「开发版」、開啟並保存後解鎖「开发版 dev-0.0.5」、中英日誌獨立切換。
// 用法：node scripts/preview/dev-channel.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fill, find, nodes, openSettings, run, screenText, waitText } from './kit.mjs';

const root = realpathSync(mkdtempSync('/var/tmp/preview-dev-channel-'));
const install = join(root, 'tap-code');
const installed = join(install, 'releases/pre-0.0.4');
mkdirSync(join(installed, 'app-web'), { recursive: true });
writeFileSync(join(installed, 'tap-code-server'), '');
writeFileSync(join(installed, 'app-web/index.html'), '<html></html>\n');
const releaseInfo = (version, channel, tree) =>
  JSON.stringify({
    version,
    channel,
    serverVersion: '253',
    serverTree: tree,
    webVersion: version,
    webTree: tree,
    webBuild: '437',
  });
writeFileSync(join(installed, 'release.json'), `${releaseInfo('pre-0.0.4', 'preview', 't-inst')}\n`);
symlinkSync('releases/pre-0.0.4', join(install, 'current'));

const files = new Map([
  [1, `${releaseInfo('pre-0.0.1', 'preview', 't-pub-pre')}\n`],
  [2, 'pub-preview-bundle'],
  [3, '0000  tap-code-core-pre-0.0.1-linux-x64.tar.gz\n'],
  [11, `${releaseInfo('pre-0.0.5', 'dev', 't-dev')}\n`],
  [12, 'dev-bundle'],
  [13, '0000  tap-code-core-pre-0.0.5-linux-x64.tar.gz\n'],
]);

let api = '';
let publicAuthHeaders = 0;
let devAuthorizedHits = 0;
const asset = (id, name) => ({ id, name, size: files.get(id).length, url: `${api}/assets/${id}` });

const github = createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  const auth = req.headers.authorization ?? '';
  if (url.pathname === '/repos/tapaixx/Tap-Code/releases') {
    if (auth) publicAuthHeaders++;
    const list =
      url.searchParams.get('page') === '1'
        ? [
            {
              tag_name: 'core-pre-0.0.1',
              draft: false,
              prerelease: true,
              body: '### Changelog\n\n## pre-0.0.1 · Dec 19\n\n- Public preview release.\n\n### 更新日志\n\n## pre-0.0.1 · 12月19日\n\n- 公开预览版发布。\n',
              published_at: '2026-12-19T06:00:00Z',
              assets: [
                asset(1, 'tap-code-core-pre-0.0.1-release.json'),
                asset(2, 'tap-code-core-pre-0.0.1-linux-x64.tar.gz'),
                asset(3, 'tap-code-core-pre-0.0.1-linux-x64.tar.gz.sha256'),
              ],
            },
          ]
        : [];
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(list));
    return;
  }
  if (url.pathname === '/repos/myorg/private-tap/releases') {
    if (auth !== 'Bearer dev-secret-token') {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end('{"message":"Not Found"}');
      return;
    }
    devAuthorizedHits++;
    const list =
      url.searchParams.get('page') === '1'
        ? [
            {
              tag_name: 'core-pre-0.0.5',
              draft: false,
              prerelease: true,
              body: '### Changelog\n\n## pre-0.0.5 · Dec 19\n\n- Decouple development environment from update channels.\n- Separate English and Simplified Chinese changelogs.\n\n### 更新日志\n\n## pre-0.0.5 · 12月19日\n\n- 将开发环境开关与更新频道分离。\n- 更新日志改为独立的英文与简体中文段落，支持切换显示语言。\n',
              published_at: '2026-12-19T09:00:00Z',
              assets: [
                asset(11, 'tap-code-core-pre-0.0.5-release.json'),
                asset(12, 'tap-code-core-pre-0.0.5-linux-x64.tar.gz'),
                asset(13, 'tap-code-core-pre-0.0.5-linux-x64.tar.gz.sha256'),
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
    if (id < 10 && auth) publicAuthHeaders++;
    if (id >= 10 && auth !== 'Bearer dev-secret-token') {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end('{"message":"Unauthorized"}');
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/octet-stream' });
    res.end(files.get(id));
    return;
  }
  res.writeHead(404, { 'Content-Type': 'application/json' });
  res.end('{"message":"Not Found"}');
});
await new Promise((resolve) => github.listen(0, '127.0.0.1', resolve));
api = `http://127.0.0.1:${github.address().port}`;

async function openUpdatePage(page, view) {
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
  await waitText(page, '更新频道');
}

async function scrollPane(page, view, delta) {
  await page.mouse.move(
    Math.floor(view.mobile ? view.width / 2 : view.width * 0.62),
    Math.floor(view.height / 2),
  );
  await page.mouse.wheel(0, delta);
  await page.waitForTimeout(260);
}

async function bringIntoDialog(page, view, target, match = {}) {
  const minTop = view.mobile ? 64 : 130;
  const maxBottom = view.height - (view.mobile ? 48 : 130);
  let node = await find(page, target, match);
  for (let i = 0; i < 12 && (node.top < minTop || node.bottom > maxBottom); i++) {
    const delta = node.bottom > maxBottom ? 260 : -260;
    await scrollPane(page, view, delta);
    const next = await find(page, target, match);
    if (Math.abs(next.y - node.y) < 1) {
      node = next;
      break;
    }
    node = next;
  }
  return node;
}

async function clickInDialog(page, view, target, match = {}) {
  const node = await bringIntoDialog(page, view, target, match);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
  return node;
}

async function fillInDialog(page, view, label, text) {
  const isField = (node) =>
    ['input', 'textarea', 'textbox'].includes(node.role) &&
    (`${node.label} ${node.placeholder}`).includes(label);
  const all = await nodes(page);
  if (all.some(isField)) {
    await clickInDialog(page, view, isField);
  } else {
    const node = await bringIntoDialog(page, view, label);
    await page.mouse.click(node.x, node.y + 28);
    await page.waitForTimeout(300);
  }
  await page.keyboard.press('Control+A');
  await page.keyboard.press('Backspace');
  await page.keyboard.type(text, { delay: 15 });
  await page.waitForTimeout(250);
}

try {
  await run(
    async ({ backend, eachView, report }) => {
      await backend.api('POST', '/system/update/check');
      const initial = await backend.api('GET', '/system/update');
      report.check('', '公开预览版检查绝不携带 Authorization', publicAuthHeaders === 0, `hits=${publicAuthHeaders}`);
      report.check(
        '',
        'status 默认关闭开发环境且不含令牌明文',
        initial?.dev?.enabled === false && initial?.dev?.repo === '' && initial?.dev?.hasToken === false,
        JSON.stringify(initial?.dev),
      );

      let configured = false;
      await eachView(async ({ page, view, shoot, check }) => {
        await openUpdatePage(page, view);
        if (!configured) {
          const initialNodes = await nodes(page);
          check(
            '未开启开发环境时不显示开发版频道项',
            !initialNodes.some((n) => n.label.trim() === '开发版'),
          );
          await clickInDialog(page, view, '启用开发环境');
          await waitText(page, '保存配置');
          await fillInDialog(page, view, '私有仓库地址', 'https://github.com/myorg/private-tap');
          await fillInDialog(page, view, 'GitHub 访问令牌', 'dev-secret-token');
          await clickInDialog(page, view, '保存配置', { exact: true });
          await waitText(page, '已保存');
          await clickInDialog(page, view, '开发版', { exact: true });
          await waitText(page, '开发版 0.0.5');
          configured = true;
          const after = await backend.api('GET', '/system/update');
          check(
            '开发版私有仓库已规范化保存且拉到兼容旧内核的 pre-0.0.5 并标识为开发版',
            after?.channel === 'dev' &&
              after?.dev?.enabled === true &&
              after?.dev?.repo === 'myorg/private-tap' &&
              after?.dev?.hasToken === true &&
              after?.latest?.version === 'pre-0.0.5' &&
              after?.latest?.channel === 'dev',
            JSON.stringify(after?.dev),
          );
          check('私有仓请求携带开发版令牌且公开仓仍零凭据', devAuthorizedHits > 0 && publicAuthHeaders === 0);
        } else {
          await waitText(page, '开发版 0.0.5');
        }

        // 验证更新日志中英文独立切换
        await bringIntoDialog(page, view, 'English', { exact: true });
        await clickInDialog(page, view, 'English', { exact: true });
        await waitText(page, 'Decouple development environment from update channels.');
        await shoot('changelog-en');
        await clickInDialog(page, view, '中文', { exact: true });
        await waitText(page, '将开发环境开关与更新频道分离。');

        await bringIntoDialog(page, view, '保存配置', { exact: true });
        const visible = await screenText(page);
        check(
          '界面绝不回显明文令牌且纯称开发版 0.0.5（无预览版或 pre- 前缀）',
          !visible.includes('dev-secret-token') &&
            !visible.includes('预览版 pre-0.0.5') &&
            !visible.includes('开发版 pre-'),
        );
        await shoot('dev-channel');
      });
    },
    {
      env: {
        TAP_CODE_RELEASE_DIR: join(install, 'current'),
        TAP_CODE_UPDATE_API: api,
        TAP_CODE_UPDATE_WEB: api,
      },
    },
  );
} finally {
  github.close();
  rmSync(root, { recursive: true, force: true });
}
