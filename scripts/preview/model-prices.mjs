#!/usr/bin/env node
// 模型價格同步與子代理摺疊四視口預覽（電腦 1280×860／手機 390×844 × 淺色／深色）：
// 1. 「设置 → 执行机器」直接內嵌「模型价格」管理區塊（本機真實後端 GET / PATCH / POST / DELETE /prices）
//    驗證「每日自动更新」開關、models.dev / LiteLLM 來源切換、真實同步來源標註與「恢复内置价格」
// 2. 設定搜尋「价格」同時列出「执行机器（模型价格与自动更新）」與「模型价格（用量统计）」，
//    點擊「模型价格」打開「用量统计 → 模型价格」並驗證共用元件與「恢复」關閉自動更新
// 3. 於真實 Claude 會話的 subagents 目錄建立兩個運行中子代理，由真實後端經 WebSocket 推送，
//    驗證對話輸入框上方子代理小卡預設折疊（不發子代理紀錄 GET），點擊標題列展開並載入真實子代理步驟
import { mkdirSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { click, fill, find, nodes, openSettings, run, sleep, until, waitText } from './kit.mjs';

async function scrollToText(page, view, text, maxSteps = 8) {
  const cx = Math.round(view.width * 0.55);
  const cy = Math.round(view.height * 0.55);
  for (let i = 0; i < maxSteps; i++) {
    const list = await nodes(page);
    const hit = list.find((n) => n.label.includes(text) && n.top >= 0 && n.bottom <= view.height);
    if (hit) return hit;
    await page.mouse.move(cx, cy);
    await page.mouse.wheel(0, 320);
    await sleep(250);
  }
  return null;
}

/// 依目標會話的 agentSessionId 精確定位假 Claude 的主對話 jsonl，並寫入兩份運行中子代理紀錄供真實後端推送。
function writeRunningSubagents(claudeDir, agentSessionId, projectPath) {
  const projectsDir = join(claudeDir, 'projects');
  const targetFile = agentSessionId ? `${agentSessionId}.jsonl` : null;
  const preferredDir = projectPath ? projectPath.replace(/[^A-Za-z0-9]/g, '-') : null;
  let mainTranscript = null;
  for (const proj of readdirSync(projectsDir)) {
    const pdir = join(projectsDir, proj);
    for (const name of readdirSync(pdir)) {
      if (targetFile && name === targetFile) {
        mainTranscript = join(pdir, name);
        break;
      }
    }
    if (mainTranscript) break;
  }
  if (!mainTranscript && preferredDir) {
    const pdir = join(projectsDir, preferredDir);
    for (const name of readdirSync(pdir)) {
      if (name.endsWith('.jsonl')) {
        mainTranscript = join(pdir, name);
        break;
      }
    }
  }
  if (!mainTranscript) {
    throw new Error(`在 ${projectsDir} 找不到目標會話主對話 ${targetFile ?? '(未提供 agentSessionId)'}`);
  }
  const subDir = join(mainTranscript.replace(/\.jsonl$/, ''), 'subagents');
  mkdirSync(subDir, { recursive: true });
  const now = Date.now();
  const iso = (deltaMs) => new Date(now + deltaMs).toISOString();

  writeFileSync(
    join(subDir, 'agent-sub1.meta.json'),
    JSON.stringify({ agentType: 'Explore', description: '排查价格同步接口' }),
  );
  writeFileSync(
    join(subDir, 'agent-sub1.jsonl'),
    [
      JSON.stringify({
        parentUuid: null,
        isSidechain: true,
        agentId: 'sub1',
        type: 'user',
        message: { role: 'user', content: '排查价格同步接口' },
        uuid: 'u-sub1',
        timestamp: iso(-500),
      }),
      JSON.stringify({
        parentUuid: 'u-sub1',
        isSidechain: true,
        agentId: 'sub1',
        type: 'assistant',
        message: {
          role: 'assistant',
          model: 'claude-opus-5-5',
          id: 'm-sub1',
          content: [{ type: 'tool_use', id: 'tu-sub1', name: 'Grep', input: { pattern: 'pricing/synced.rs' } }],
        },
        uuid: 'a-sub1',
        timestamp: iso(0),
      }),
    ].join('\n') + '\n',
  );

  writeFileSync(
    join(subDir, 'agent-sub2.meta.json'),
    JSON.stringify({ agentType: 'Plan', description: '核对用量统计计算' }),
  );
  writeFileSync(
    join(subDir, 'agent-sub2.jsonl'),
    [
      JSON.stringify({
        parentUuid: null,
        isSidechain: true,
        agentId: 'sub2',
        type: 'user',
        message: { role: 'user', content: '核对用量统计计算' },
        uuid: 'u-sub2',
        timestamp: iso(-400),
      }),
      JSON.stringify({
        parentUuid: 'u-sub2',
        isSidechain: true,
        agentId: 'sub2',
        type: 'assistant',
        message: {
          role: 'assistant',
          model: 'claude-opus-5-5',
          id: 'm-sub2',
          content: [
            { type: 'tool_use', id: 'tu-sub2', name: 'Read', input: { file_path: 'app/lib/pages/usage_sheet.dart' } },
          ],
        },
        uuid: 'a-sub2',
        timestamp: iso(0),
      }),
    ].join('\n') + '\n',
  );
}

await run(async ({ backend, eachView }) => {
  // 確認後端支援新版 /prices（含 autoSync 與 preferredSource）。
  const initialPrices = await backend.api('GET', '/prices');
  if (typeof initialPrices.autoSync !== 'boolean' || typeof initialPrices.preferredSource !== 'string') {
    throw new Error(`測試後端尚未包含新版 /prices 欄位：${JSON.stringify(initialPrices)}`);
  }

  // 建立假 Claude 會話並完成首輪對話以產生主對話 jsonl。
  const claude = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${claude.id}/queue`, { text: '请说明模型价格同步机制' });
  await until(
    'Claude 首輪回覆完成',
    async () => {
      const live = await backend.live(claude.id);
      const logs = backend.cliLog();
      return live?.cli?.state === 'idle' && logs.some((item) => item.session === claude.id) ? live : null;
    },
    25000,
  );
  await sleep(600);

  await eachView(
    async ({ page, view, shoot, check }) => {
      // 每個視口開始前重設真實後端價格設定為預設（models.dev、每日自動更新開啟、未同步內置）。
      await backend.api('DELETE', '/prices');
      await backend.api('PATCH', '/prices', { autoSync: true, preferredSource: 'models.dev' });

      let usedMockSync = false;
      let mockSyncedState = null;

      // 追蹤真實後端 /prices 請求：優先透傳真實後端；若測試機外網受限才在 sync 失敗時兜底並標註。
      await page.route('**/api/v1/prices/sync', async (route) => {
        if (route.request().method() !== 'POST') return route.continue();
        const res = await route.fetch();
        if (res.status() < 400) {
          mockSyncedState = null;
          await route.fulfill({ response: res });
          return;
        }
        usedMockSync = true;
        const current = await backend.api('GET', '/prices');
        const label = current.source || 'models.dev';
        mockSyncedState = {
          ...current,
          synced: true,
          syncedAt: Date.now(),
          count: 168,
          from: label,
        };
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify(mockSyncedState),
        });
      });

      await page.route('**/api/v1/prices', async (route) => {
        const method = route.request().method();
        if (method === 'DELETE') {
          mockSyncedState = null;
          return route.continue();
        }
        if (method === 'GET' && mockSyncedState) {
          const current = await backend.api('GET', '/prices');
          mockSyncedState = { ...mockSyncedState, ...current, synced: true };
          await route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify(mockSyncedState),
          });
          return;
        }
        return route.continue();
      });

      // --- 1. 打開「设置 → 执行机器」 ---
      await openSettings(page, view, '执行机器');
      await waitText(page, '模型价格');
      await waitText(page, '当前价格表');
      await waitText(page, '每日自动更新');
      await waitText(page, '价格来源');

      const machineTexts = await nodes(page);
      check(
        '执行机器页直接内嵌模型价格管理区块',
        machineTexts.some((n) => n.label.includes('当前价格表')) &&
          machineTexts.some((n) => n.label.includes('每日自动更新')) &&
          machineTexts.some((n) => n.label.includes('价格来源')),
      );

      // 驗證真實後端 PATCH /prices：切換每日自動更新（關 → 開）
      await click(page, view, '每日自动更新');
      const afterOff = await until(
        '每日自动更新关闭写入后端',
        async () => {
          const s = await backend.api('GET', '/prices');
          return s.autoSync === false ? s : null;
        },
        8000,
      );
      check('每日自动更新开关关闭同步至后端', afterOff.autoSync === false);

      await click(page, view, '每日自动更新');
      const afterOn = await until(
        '每日自动更新开启写入后端',
        async () => {
          const s = await backend.api('GET', '/prices');
          return s.autoSync === true ? s : null;
        },
        8000,
      );
      check('每日自动更新开关开启同步至后端', afterOn.autoSync === true);

      // 驗證真實後端 PATCH /prices：切換價格來源（models.dev → LiteLLM → models.dev）
      await click(page, view, 'LiteLLM', { exact: true });
      const afterLite = await until(
        '价格来源切换为 LiteLLM 写入后端',
        async () => {
          const s = await backend.api('GET', '/prices');
          return s.preferredSource === 'litellm' ? s : null;
        },
        8000,
      );
      check(
        '价格来源切换为 LiteLLM 且来源标注清晰',
        afterLite.preferredSource === 'litellm' && afterLite.source === 'LiteLLM',
        `preferredSource=${afterLite.preferredSource}, source=${afterLite.source}`,
      );

      await click(page, view, 'models.dev', { exact: true });
      const afterModelsDev = await until(
        '价格来源切回 models.dev 写入后端',
        async () => {
          const s = await backend.api('GET', '/prices');
          return s.preferredSource === 'models.dev' ? s : null;
        },
        8000,
      );
      check(
        '价格来源切回 models.dev 且来源标注清晰',
        afterModelsDev.preferredSource === 'models.dev' && afterModelsDev.source === 'models.dev',
        `preferredSource=${afterModelsDev.preferredSource}, source=${afterModelsDev.source}`,
      );

      // 觸發「同步」並檢查清楚來源標註與「恢复内置价格」出現
      await click(page, view, '同步', { role: 'button', exact: true });
      await waitText(page, '已同步 ', { timeout: 25000 });
      await waitText(page, '恢复内置价格', { timeout: 8000 });
      const afterSyncNodes = await nodes(page);
      const syncedLine =
        afterSyncNodes.find((n) => n.leaf && n.label.includes('已同步 '))?.label ||
        afterSyncNodes.find((n) => n.label.includes('已同步 '))?.label ||
        '';
      check(
        '同步后显示清晰来源标注（models.dev 或 LiteLLM）且不显示 raw.githubusercontent.com',
        (syncedLine.includes('来源 models.dev') || syncedLine.includes('来源 LiteLLM')) &&
          !syncedLine.includes('raw.githubusercontent.com'),
        `${syncedLine}${usedMockSync ? '（外网受限时由路由兜底）' : '（真实同步）'}`,
      );
      await scrollToText(page, view, '恢复内置价格');
      await sleep(200);
      await shoot('01-machine-prices');

      // --- 2. 設定搜尋「价格」同時列出两个入口，點擊「模型价格」打開「用量统计」 ---
      if (view.mobile) {
        await click(page, view, '返回设置', { role: 'button' });
        await waitText(page, '搜索设置');
      }
      await fill(page, view, '搜索设置', '价格');
      await sleep(350);
      await waitText(page, '执行机器');
      await waitText(page, '模型价格');
      const searchNodes = await nodes(page);
      const hasMachineEntry = searchNodes.some(
        (n) =>
          n.role === 'button' &&
          (n.label.includes('模型价格与自动更新') ||
            n.description.includes('模型价格与自动更新') ||
            n.label === '执行机器'),
      );
      const hasUsageEntry = searchNodes.some(
        (n) =>
          n.role === 'button' &&
          n.label.startsWith('模型价格') &&
          (n.label.includes('用量统计') || n.description.includes('用量统计') || !view.mobile),
      );
      check(
        '设置搜索「价格」同时列出执行机器（模型价格与自动更新）与用量统计（模型价格）',
        hasMachineEntry && hasUsageEntry,
      );

      // 點擊「模型价格」（用量统计）打開用量頁並驗證底部模型價格區塊
      await click(page, view, view.mobile ? '模型价格，用量统计' : '模型价格', {
        role: 'button',
        exact: !view.mobile,
      });
      // 手機推入頁頂列標題不進讀屏樹，改等「重新统计」與「当前价格表」定位。
      await waitText(page, '重新统计', { timeout: 12000 });
      await waitText(page, '当前价格表', { timeout: 12000 });
      await scrollToText(page, view, '恢复内置价格');
      await sleep(250);
      const usageNodes = await nodes(page);
      check(
        '用量统计页共享模型价格组件显示自动更新开关与价格来源',
        usageNodes.some((n) => n.label.includes('每日自动更新')) &&
          usageNodes.some((n) => n.label.includes('价格来源')) &&
          usageNodes.some((n) => n.label.includes('恢复内置价格')),
      );
      await shoot('02-usage-prices');

      // 點擊「恢复」恢復內置價格，確認自動更新同步關閉
      await click(page, view, '恢复', { role: 'button', exact: true });
      await waitText(page, '内置价格（', { timeout: 10000 });
      const afterReset = await backend.api('GET', '/prices');
      check(
        '恢复内置价格后回到内置价格表并同步关闭每日自动更新',
        afterReset.synced === false && afterReset.autoSync === false,
        `synced=${afterReset.synced}, autoSync=${afterReset.autoSync}`,
      );

      // --- 3. 真實後端推送運行中子代理 → 驗證預設折疊（零 GET）與點擊展開（載入真實紀錄） ---
      const liveClaude = await backend.live(claude.id);
      writeRunningSubagents(backend.dirs.claude, liveClaude?.agentSessionId, backend.dirs.project);
      await until(
        '後端識別 2 個運行中子代理',
        async () => {
          const res = await backend.api('GET', `/sessions/${claude.id}/subagents`);
          const list = Array.isArray(res) ? res : res?.subagents;
          return Array.isArray(list) && list.filter((a) => a.state === 'running').length === 2 ? list : null;
        },
        5000,
      );
      let subagentTranscriptGets = 0;
      const onRequest = (req) => {
        if (req.method() === 'GET' && req.url().includes(`/sessions/${claude.id}/subagents/`)) {
          subagentTranscriptGets += 1;
        }
      };
      page.on('request', onRequest);

      try {
        await page.goto(`${backend.url}/#/s/${claude.id}`, { waitUntil: 'domcontentloaded' });
        await page.reload({ waitUntil: 'domcontentloaded' });
        await until(
          '重新開啟讀屏樹',
          async () => {
            if ((await page.locator('flt-semantics').count()) > 3) return true;
            await page.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click());
            return null;
          },
          15000,
        );

        // 電腦版預設可能落在「终端」，切換至「对话」視圖
        await sleep(800);
        const chatTab = await find(page, '对话', { role: 'button', exact: true, timeout: 2500 }).catch(() => null);
        if (chatTab) {
          await click(page, view, '对话', { role: 'button', exact: true });
          await sleep(500);
        }

        await waitText(page, '子代理 2 个', { timeout: 15000 });
        await sleep(500);
        const collapsedNodes = await nodes(page);
        const hasDetailCollapsed = collapsedNodes.some(
          (n) => n.label.includes('排查价格同步接口') || n.label.includes('核对用量统计计算'),
        );
        check(
          '子代理分组默认折叠且不渲染明细、不发子代理记录 GET',
          !hasDetailCollapsed && subagentTranscriptGets === 0,
          `hasDetail=${hasDetailCollapsed}, gets=${subagentTranscriptGets}`,
        );
        await shoot('03-subagents-collapsed');

        // 點擊子代理標題列展開，觸發真實子代理紀錄讀取
        await click(page, view, '子代理 2 个');
        await waitText(page, '排查价格同步接口', { timeout: 10000 });
        await waitText(page, '核对用量统计计算', { timeout: 10000 });
        await until('展开后发出真实子代理记录 GET', async () => (subagentTranscriptGets >= 2 ? true : null), 8000);
        await sleep(300);
        check(
          '点击子代理标题列后展开列表并加载真实子代理记录',
          subagentTranscriptGets >= 2,
          `gets=${subagentTranscriptGets}`,
        );
        await shoot('04-subagents-expanded');
      } finally {
        page.off('request', onRequest);
      }
    },
    { open: {} },
  );
});
