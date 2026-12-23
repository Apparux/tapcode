#!/usr/bin/env node
// 「版本与更新」的标签页、会话栏的版本号与设置分类：四种画面。
// 执行内核有新版本时以拦截的更新摘要模拟（测试后端不是部署脚本安装的，没有更新可查），其余都接真的测试后端。
// 用法：node scripts/preview/update-tabs.mjs --server <tap-code-server> --app <网页版> --out <目录>
import { click, nodes, normalize, run, until, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  await backend.startSession({ agent: 'claude' });
  await eachView(async ({ page, view, shoot, check }) => {
    const labels = async () => (await nodes(page)).map((node) => normalize(node.label));
    const versionLabel = async () => (await labels()).find((label) => label.includes('查看版本与更新'));

    await page.waitForTimeout(800);
    if (view.mobile && !(await versionLabel())) await click(page, view, '查看会话');
    await page.waitForTimeout(800);
    await shoot('1-sidebar');
    const version = await versionLabel();
    check('会话栏有版本号', !!version, version);

    await click(page, view, '查看版本与更新');
    await page.waitForTimeout(1200);
    await shoot('2-client');
    let list = await labels();
    check('点击版本号直达「版本与更新」', list.some((label) => label.includes('版本与更新的分页')) || list.some((label) => label.startsWith('网页客户端')));
    check('先显示客户端，不列执行内核的卡片', !list.some((label) => label.includes('影响此服务器的所有设备与会话')));

    await click(page, view, '执行内核', { role: 'button' });
    await waitText(page, '影响此服务器的所有设备与会话');
    await page.waitForTimeout(600);
    await shoot('3-core');
    list = await labels();
    check('执行内核一页不列客户端的卡片', !list.some((label) => label.includes('客户端诊断信息')));

    if (view.mobile) {
      await click(page, view, '返回设置');
      await page.waitForTimeout(800);
      await shoot('4-settings-home');
    }
    // 「本设备」一組：手機是設定首頁的第一張卡片，電腦是左欄第一組。以畫面位置核對在下一組標題的上方。
    const at = await nodes(page);
    const top = (want) => Math.min(...at.filter((node) => want(normalize(node.label))).map((node) => node.top));
    const row = top((label) => /^版本与更新(,|$)/.test(label));
    const next = view.mobile ? top((label) => /^Agent,/.test(label)) : top((label) => label.startsWith('分类:Agent 与对话'));
    check('「本设备」分类列有版本与更新', Number.isFinite(row) && Number.isFinite(next) && row < next, `${row} < ${next}`);

    // 執行內核有新版本：重新載入後設定鍵帶小點，點版本號先看執行內核那一頁。
    const summary = {
      available: true,
      version: 'pre-0.0.37',
      latest: { version: 'pre-0.0.38', channel: 'preview', size: 9437184, newer: true, restart: true },
      download: { state: 'idle' },
    };
    await page.route('**/api/v1/system/update/summary', (route) => route.fulfill({ json: summary }));
    // 事件連線也會推送摘要，蓋過上面攔截的那一份：一併換掉。
    await page.routeWebSocket(/.*/, (ws) => {
      const server = ws.connectToServer();
      server.onMessage((message) => {
        if (typeof message !== 'string' || !message.includes('"type":"update"')) return ws.send(message);
        ws.send(JSON.stringify({ ...JSON.parse(message), summary }));
      });
    });
    await page.reload();
    await until('重新載入後出現版本號', async () => {
      if (await versionLabel()) return true;
      await page.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click());
      if (view.mobile) await click(page, view, '查看会话', { timeout: 1000 }).catch(() => {});
      return false;
    });
    await page.waitForTimeout(1500);
    await shoot('5-sidebar-new');
    await click(page, view, '查看版本与更新');
    await page.waitForTimeout(1200);
    await shoot('6-core-new');
    check('只有执行内核有新版本时先显示执行内核', (await labels()).some((label) => label.includes('影响此服务器的所有设备与会话')));
  });
});
