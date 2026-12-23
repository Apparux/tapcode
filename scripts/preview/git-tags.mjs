#!/usr/bin/env node
// Git 標籤管理預覽腳本：
// - 若執行內核已實作 /sessions/{id}/git/tags，直接建立合成倉庫與本機 bare 遠端接真後端驗證；
// - 若執行內核尚未實作該接口（404），自動以攔截回應模擬本地與遠端標籤、遠端失敗重試與新建推送失敗重試。
// 截圖涵蓋電腦（1280×860）與手機（390×844）的淺色、深色四種畫面。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, run, waitText } from './kit.mjs';

function git(cwd, args) {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Demo',
      GIT_AUTHOR_EMAIL: 'demo@example.com',
      GIT_COMMITTER_NAME: 'Demo',
      GIT_COMMITTER_EMAIL: 'demo@example.com',
    },
  }).trim();
}

function setupRealRepoWithBareRemote(root, projectDir) {
  const bareDir = path.join(root, 'remote.git');
  fs.mkdirSync(bareDir, { recursive: true });
  git(bareDir, ['init', '--bare']);

  git(projectDir, ['remote', 'add', 'origin', bareDir]);
  const branch = git(projectDir, ['rev-parse', '--abbrev-ref', 'HEAD']);
  git(projectDir, ['push', '-u', 'origin', branch]);

  // c1: 初始提交 → v1.0.0（僅在遠端）、v1.1.0（已同步）
  const c1 = git(projectDir, ['rev-parse', 'HEAD']);
  git(projectDir, ['tag', '-a', 'v1.0.0', '-m', '初始远端版本', c1]);
  git(projectDir, ['tag', '-a', 'v1.1.0', '-m', '首个同步发布', c1]);
  git(projectDir, ['push', 'origin', 'refs/tags/v1.0.0', 'refs/tags/v1.1.0']);
  git(projectDir, ['tag', '-d', 'v1.0.0']);

  // c2: 第二個提交 → v1.2.0 在遠端指 c1、本地指 c2（與遠端不一致）
  fs.writeFileSync(path.join(projectDir, 'release.txt'), 'step 2\n');
  git(projectDir, ['add', 'release.txt']);
  git(projectDir, ['commit', '-m', '更新发布说明']);
  const c2 = git(projectDir, ['rev-parse', 'HEAD']);
  git(projectDir, ['tag', '-a', 'v1.2.0', '-m', '旧远端记录', c1]);
  git(projectDir, ['push', 'origin', 'refs/tags/v1.2.0']);
  git(projectDir, ['tag', '-f', '-a', 'v1.2.0', '-m', '本地修订版', c2]);

  // c3: 第三個提交 → v1.3.0（僅本地，未推送）
  fs.writeFileSync(path.join(projectDir, 'release.txt'), 'step 3\n');
  git(projectDir, ['add', 'release.txt']);
  git(projectDir, ['commit', '-m', '准备 1.3 版本']);
  const c3 = git(projectDir, ['rev-parse', 'HEAD']);
  git(projectDir, ['tag', '-a', 'v1.3.0', '-m', '待推送的候选版本', c3]);
  git(projectDir, ['push', 'origin', branch]);
  return { bareDir, branch, c1, c2, c3 };
}

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  const session = await backend.startSession({ agent: 'claude' });
  const headHash = git(backend.dirs.project, ['rev-parse', 'HEAD']);
  const branchName = git(backend.dirs.project, ['rev-parse', '--abbrev-ref', 'HEAD']);

  // 探測後端是否已實作標籤接口。
  let hasRealApi = false;
  try {
    const res = await fetch(`${backend.url}/api/v1/sessions/${session.id}/git/tags`, {
      headers: { Authorization: `Bearer ${backend.token}` },
    });
    hasRealApi = res.ok;
  } catch {
    hasRealApi = false;
  }

  let realHashes = null;
  if (hasRealApi) {
    realHashes = setupRealRepoWithBareRemote(backend.root, backend.dirs.project);
  }

  const nowSec = Math.floor(Date.now() / 1000);
  const h1 = realHashes?.c1 ?? headHash;
  const h2 = realHashes?.c2 ?? '2222222aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const h3 = realHashes?.c3 ?? '3333333aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  await eachView(
    async ({ page, view, shoot, check }) => {
      let simulateRemoteError = false;
      let createdLocalTags = [];

      if (!hasRealApi) {
        const prefix = `**/api/v1/sessions/${session.id}/git/tags`;
        await page.route(`${prefix}/remote**`, async (route) => {
          if (simulateRemoteError) {
            await route.fulfill({
              status: 502,
              contentType: 'application/json',
              body: JSON.stringify({ error: '无法连接远程仓库', kind: 'network' }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({
              remote: 'origin',
              tags: [
                { name: 'v1.1.0', hash: h1 },
                { name: 'v1.2.0', hash: h1 },
                { name: 'v1.0.0', hash: '0000000ccccccccccccccccccccccccccccccccc' },
              ],
            }),
          });
        });
        await page.route(prefix, async (route) => {
          const url = new URL(route.request().url());
          if (!url.pathname.endsWith('/git/tags')) {
            await route.continue();
            return;
          }
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({
              tags: [
                ...createdLocalTags,
                {
                  name: 'v1.3.0',
                  hash: h3,
                  at: nowSec - 180,
                  annotated: true,
                  subject: '待推送的候选版本',
                },
                {
                  name: 'v1.2.0',
                  hash: h2,
                  at: nowSec - 3600,
                  annotated: true,
                  subject: '本地修订版',
                },
                {
                  name: 'v1.1.0',
                  hash: h1,
                  at: nowSec - 86400,
                  annotated: true,
                  subject: '首个同步发布',
                },
              ],
              remotes: ['origin'],
              defaultRemote: 'origin',
            }),
          });
        });
        await page.route(`**/api/v1/sessions/${session.id}/git/tag`, async (route) => {
          const body = JSON.parse(route.request().postData() || '{}');
          createdLocalTags = [
            {
              name: body.name || 'v2.0.0',
              hash: body.hash || headHash,
              at: nowSec,
              annotated: Boolean(body.message),
              subject: body.message || '新建标签',
            },
          ];
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({
              message: `已新建，推送失败：连不上远程仓库`,
              warning: { error: '连不上远程仓库', kind: 'network' },
            }),
          });
        });
        await page.route(`${prefix}/push`, async (route) => {
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({ message: '已推送标签到 origin' }),
          });
        });
        await page.route(`${prefix}/delete`, async (route) => {
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({ message: '已删除标签' }),
          });
        });
      }

      // 1. 打開分支選單 → 點擊「标签」。
      await waitText(page, branchName);
      await click(page, view, `分支：${branchName}`, { loose: true });
      await waitText(page, '标签');
      check('分支菜单显示「标签」入口', true);

      await click(page, view, '标签');
      await waitText(page, 'v1.3.0');
      await waitText(page, '未推送');
      await waitText(page, '与远程不一致');
      await waitText(page, '仅在远程');
      check('标签列表显示未推送、与远程不一致、仅在远程状态', true);
      await shoot('01-tag-list');

      // 2. 點擊已同步標籤 v1.1.0，查看操作清單。
      await click(page, view, 'v1.1.0');
      await waitText(page, '复制名称');
      await waitText(page, '删除本地标签…');
      await waitText(page, '删除远程标签…');
      check('标签操作包含推送、签出、复制名称与分开的本地/远程删除', true);
      await shoot('02-tag-actions');

      // 3. 點擊「删除远程标签…」，確認框明示遠端名稱與發布流程提醒。
      await click(page, view, '删除远程标签…');
      await waitText(page, '发布流程');
      check('删除远程标签二次确认明示远程名称与发布流程提醒', true);
      await shoot('03-remote-delete-confirm');

      // 4. 退回標籤清單 → 打開「新建标签…」，勾選「同时推送到 origin」，查看建立成功但推送失敗的再次推送。
      await click(page, view, '取消', { role: 'button' });
      if (view.id.startsWith('phone')) {
        await click(page, view, '返回', { role: 'button', exact: true });
        await click(page, view, `分支：${branchName}`, { loose: true });
        await click(page, view, '标签');
      } else {
        await click(page, view, '标签', { role: 'button', exact: true });
      }
      await waitText(page, '新建标签…');
      await click(page, view, '新建标签…');
      await waitText(page, '同时推送到 origin');
      await fill(page, view, '标签名称', `v2.0.0-${view.id.slice(0, 1)}`);
      await click(page, view, '同时推送到 origin');
      if (!hasRealApi) {
        await click(page, view, '新建', { role: 'button' });
        await waitText(page, '已在本地创建');
        await waitText(page, '再次推送');
        check('新建成功但推送失败时明示已在本地创建并提供「再次推送」', true);
        await shoot('04-create-tag-push-fail');
      } else {
        await shoot('04-create-tag-form');
      }

      // 5. 模擬遠端讀取失敗：顯示原因與「重试」，本機清單照常顯示。
      if (!hasRealApi) {
        simulateRemoteError = true;
        await click(page, view, '完成', { role: 'button' });
        await waitText(page, '无法获取远程 origin 的标签状态');
        await waitText(page, '重试');
        await waitText(page, 'v1.3.0');
        check('远程失败时显示原因与重试且本地列表照常可用', true);
        await shoot('05-remote-error');
      }
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
