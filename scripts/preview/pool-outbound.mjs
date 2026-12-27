#!/usr/bin/env node
// 「本地项目，远程执行」端到端四视图（desktop-light/dark、phone-light/dark）验收脚本：
// 启动两套真实 tap-code-server（本机主导内核 A + 远程执行内核 B，B 未配置任何指向 A 的服务器）：
// 1. 在 A 上仅添加 B 一次；打开新会话页，选择「执行位置：远程 Linux」，自动弹出远程执行授权面板；
// 2. 在授权面板点击「授权并继续」，授权成功后直接回到新会话页；
// 3. 全程不切换主内核，直接发送首条任务，A 通过反向同步通道在 B 上自动建立独立副本并启动会话；
// 4. B 上任务完成后产生未推送改动，会话页清晰提示「尚未推送写回本机」；点击「推送并写回本机」，核对改动并填写提交说明后推送，文件自动落盘至 A 的原本地目录。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, find, run, sleep, startBackend, until, waitText } from './kit.mjs';

await run(async ({ backend, opts, report, eachView }) => {
  let remoteB = null;
  try {
    remoteB = await startBackend({
      server: opts.server,
      app: opts.app,
      bridge: opts.bridge,
      keep: opts.keep,
    });

    const added = await backend.api('POST', '/servers', {
      url: remoteB.url,
      token: remoteB.token,
    });
    const remoteServerId = added.id;
    await backend.api('PATCH', `/servers/${remoteServerId}`, { name: '远程 Linux' });

    // 确认远端 B 没有任何指向 A 的服务器条目（严格单向 A -> B）。
    const bServersInitial = await remoteB.api('GET', '/servers');
    report.check('', '单向隔离：远端内核 B 未添加任何服务器', Array.isArray(bServersInitial) && bServersInitial.length === 0);

    let activeProjectId = null;

    await eachView(
      async ({ page, view, shoot, check }) => {
        page.on('pageerror', (err) => console.error(`[pageerror ${view.id}]`, err));
        page.on('console', (msg) => {
          if (msg.type() === 'error') console.error(`[console.error ${view.id}]`, msg.text());
        });
        const projDir = view._projDir;
        const projName = view._projName;

        await waitText(page, projName);
        await click(page, view, '执行位置：本机');
        await sleep(300);
        await click(page, view, (node) => node.role === 'button' && node.label === '远程 Linux' && node.description.includes('未授权'));

        await waitText(page, '首次同步范围与安全检查');
        check('选择未授权远程执行位置时自动弹出本地项目授权面板', true);
        await shoot('01-authorize-sheet');

        await click(page, view, '授权并继续', { role: 'button', exact: true, timeout: 20000 });
        await waitText(page, '授权并继续', { gone: true });
        await waitText(page, '已授权「远程 Linux」执行此项目');
        await shoot('02-authorized');
        await sleep(350);
        await waitText(page, '执行位置：远程 Linux');
        check('完成授权后回到新会话页且执行位置保持为「远程 Linux」', true);

        await click(
          page,
          view,
          (node) => node.role === 'textarea' && `${node.label} ${node.placeholder}`.includes('第一句话'),
        );
        await sleep(250);
        await page.keyboard.insertText('检查仓库结构并汇报');
        await sleep(350);
        await shoot('03-draft-remote-target');

        await click(page, view, '发送并开始会话', { role: 'button' });
        await waitText(page, '已处理：检查仓库结构并汇报', { timeout: 30000 });

        // 核对 B 上已自动克隆独立副本且 B 仍无任何指向 A 的服务器配置。
        const bReplicas = await until(
          'B 端自动创建并克隆副本',
          async () => {
            const res = await remoteB.api('GET', '/pool/replicas');
            return res?.replicas?.find((r) => r.name === projName && r.state === 'ready');
          },
          15000,
        );
        const bServersAfter = await remoteB.api('GET', '/servers');
        check(
          '自动创建远端副本后远端 B 依然零入站配置',
          Array.isArray(bServersAfter) && bServersAfter.length === 0,
          `replica=${bReplicas.id}`,
        );

        // 在远端 B 副本内产生一处新文件改动（模拟 CLI 本轮改完代码但未擅自 git push）。
        const marker = `written-on-remote-${view.id}\n`;
        fs.writeFileSync(path.join(bReplicas.path, 'remote-result.txt'), marker);
        await backend.api('POST', `/pool/remote/${remoteServerId}/replicas/${bReplicas.id}/fetch`, {});

        // 触发页面收到 pool 事件刷新后展示「推送并写回本机」提示条与「改动未写回本机」同步胶囊。
        await waitText(page, '推送并写回本机', { timeout: 15000 });
        await waitText(page, '改动未写回本机', { timeout: 15000 });
        check('任务完成但未推送时本机原目录未被篡改且界面明确提示未写回', !fs.existsSync(path.join(projDir, 'remote-result.txt')));
        await shoot('04-session-unpushed');

        // 在本机界面直接点击「推送并写回本机」，经反向通道自动写回本机原目录。
        await click(page, view, '推送并写回本机', { role: 'button' });
        await find(page, '提交全部修改并推送', { role: 'button', exact: true, timeout: 20000 });
        await fill(page, view, '提交说明（可留空）', '整理远程结果');
        await click(page, view, '新增：remote-result.txt，查看差异', { role: 'button' });
        await waitText(page, `written-on-remote-${view.id}`, { timeout: 15000 });
        check('推送前就地展开要提交的文件差异', true);
        await shoot('04b-push-confirm');
        await click(page, view, '提交全部修改并推送', { role: 'button', exact: true });
        await until(
          '远端推送自动写回本机原目录',
          async () =>
            fs.existsSync(path.join(projDir, 'remote-result.txt')) &&
            fs.readFileSync(path.join(projDir, 'remote-result.txt'), 'utf8') === marker,
          20000,
        );
        await waitText(page, '已写回本机', { timeout: 15000 });
        check('点击推送后改动经反向通道自动写回本机原目录并显示「已写回本机」', true);
        const message = execFileSync('git', ['-C', bReplicas.path, 'log', '-1', '--format=%s'], { encoding: 'utf8' }).trim();
        check('远端副本的提交使用填写的说明', message === '整理远程结果', message);
        await shoot('05-session-synced');
      },
      {
        open: async (view) => {
          for (const s of await remoteB.sessions().catch(() => [])) {
            if (s.status === 'running') {
              await remoteB.api('POST', `/sessions/${s.id}/terminate`, {}).catch(() => {});
            }
            await remoteB.api('DELETE', `/sessions/${s.id}`).catch(() => {});
          }
          if (activeProjectId) {
            await backend.api('DELETE', `/projects/${activeProjectId}`).catch(() => {});
            activeProjectId = null;
          }
          const projName = `local-demo-${view.id}`;
          const projDir = path.join(backend.root, projName);
          fs.mkdirSync(projDir, { recursive: true });
          fs.writeFileSync(path.join(projDir, 'README.md'), `# ${projName}\n`);
          execFileSync('git', ['-C', projDir, '-c', 'user.name=preview', '-c', 'user.email=preview@tap.local', 'init', '-q', '-b', 'main']);
          execFileSync('git', ['-C', projDir, '-c', 'user.name=preview', '-c', 'user.email=preview@tap.local', 'add', '.']);
          execFileSync('git', ['-C', projDir, '-c', 'user.name=preview', '-c', 'user.email=preview@tap.local', 'commit', '-q', '-m', 'init']);
          const created = await backend.api('POST', '/projects', { name: projName, path: projDir });
          activeProjectId = created.id;
          view._projDir = projDir;
          view._projName = projName;
          return { hash: '#/' };
        },
      },
    );
  } finally {
    if (remoteB) {
      await remoteB.stop().catch(() => {});
      await sleep(300);
      const left = remoteB.leftovers();
      report.check('', '收尾：远端测试后端 B 与假的 CLI 都已结束', left.length === 0, left.join('；'));
      remoteB.cleanup();
    }
  }
});
