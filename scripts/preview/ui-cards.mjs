#!/usr/bin/env node
// 「互动式卡片」插件（OpenUI Lang 1.0）四視圖端對端預覽與檢查：
// 涵蓋場景：
// - 01 三方案比較（同行等高且底部按鈕對齊、點擊「选择这个」填入輸入框不自動送出、無需刷新頁面即時切換）
// - 02 測試與建置結果摘要（通過率指標、分段橫條、表格、提示條、追問按鈕）
// - 03 八個月數據與標籤頁切換（統一兩行指標「名稱 · 此前 …」、單列讀數折線圖、柱狀圖、PieChart 自動轉表格）
// - 04a 仍在輸出途中（CLI 工作中 live && last：顯示「生成中…」與未到達槽位虛線「等待后续内容…」＋底部未支援元件完整名稱）
// - 04b 已結束但內容不完整（CLI 已結束：不畫「生成中…」與留位框，卡片底部顯示「内容不完整，部分组件未输出」）
// - 05 「设置 → 插件」開關與停用／啟用即時切換
import { appendFileSync, existsSync, readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import {
  click,
  find,
  nodes,
  openFresh,
  openSettings,
  reveal,
  run,
  sleep,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const REPO = path.resolve(HERE, '../..');
const FIXTURES = path.join(REPO, 'app/test/fixtures/ui_cards');

const readSample = (name) => readFileSync(path.join(FIXTURES, name), 'utf8').trim();

const SCENES = [
  {
    id: '01-plans-compare',
    prompt: '请对比会话全文检索的三种实现方案，并给出优缺点。',
    lead: '三种检索方案的架构与取舍对比如下，可点击卡片底部按钮将选定方案填入输入框继续细化：',
    fence: 'openui-lang',
    code: readSample('plans_compare.oui'),
    closed: true,
    liveWorking: false,
    expectText: '方案一：SQLite FTS5',
  },
  {
    id: '02-build-summary',
    prompt: '汇报刚才那一轮回归测试的构建与失败项摘要。',
    lead: '本轮工作树构建与测试已执行完毕，关键指标与失败用例汇总如下：',
    fence: 'openui-lang',
    code: readSample('build_summary.oui'),
    closed: true,
    liveWorking: false,
    expectText: '构建与回归测试摘要',
  },
  {
    id: '03-monthly-metrics',
    prompt: '整理近八个月的可用率、延迟与请求量趋势。',
    lead: '近八个月的服务运行指标与趋势如下，可通过标签页切换延迟折线、月请求量柱状图与渠道占比表：',
    fence: 'openui-lang',
    code: readSample('monthly_metrics.oui'),
    closed: true,
    liveWorking: false,
    expectText: '近八个月服务运行指标',
  },
  {
    id: '04a-streaming-partial',
    prompt: '生成发布前检查清单。',
    lead: '正在流式生成发布前检查清单（含未支持的日期选择器自动略过示例）：',
    fence: 'openui',
    code: readSample('unsupported_and_partial.oui'),
    closed: false,
    liveWorking: true, // CLI 仍在工作中（live && last 为 true）
    expectText: '发布前检查清单',
  },
  {
    id: '04b-ended-incomplete',
    prompt: '生成发布前检查清单（中途停止示例）。',
    lead: '以下是中途停止后的发布前检查清单：',
    fence: 'openui',
    code: readSample('unsupported_and_partial.oui'),
    closed: false,
    liveWorking: false, // CLI 已結束（idle）：不畫留位框，底部提示內容不完整
    expectText: '发布前检查清单',
  },
];

function findTranscriptFile(claudeDir, agentSessionId) {
  const projects = path.join(claudeDir, 'projects');
  return readdirSync(projects)
    .map((name) => path.join(projects, name, `${agentSessionId}.jsonl`))
    .find((name) => existsSync(name));
}

function appendIdleMessages(claudeDir, agentSessionId, cwd, messages) {
  const file = findTranscriptFile(claudeDir, agentSessionId);
  if (!file || !readFileSync(file, 'utf8').includes('turn_duration')) return false;
  const lines = messages.map(({ role, text }, i) => {
    const content = role === 'user' ? text : [{ type: 'text', text }];
    const extra =
      role === 'user' ? {} : { model: 'claude-opus-5-5', id: `ui-card-${i}`, stop_reason: 'end_turn' };
    return JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd,
      sessionId: agentSessionId,
      uuid: `ui-card-${agentSessionId}-${i}`,
      timestamp: new Date().toISOString(),
      type: role,
      message: { role, ...extra, content },
    });
  });
  appendFileSync(file, `${lines.join('\n')}\n`);
  return true;
}

function appendLiveStreamingReply(claudeDir, agentSessionId, cwd, replyText) {
  const file = findTranscriptFile(claudeDir, agentSessionId);
  if (!file) return false;
  const raw = readFileSync(file, 'utf8');
  if (raw.includes(`ui-live-ans-${agentSessionId}`)) return true;
  if (!raw.includes('"name":"Bash"')) return false;
  const lines = [
    JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd,
      sessionId: agentSessionId,
      uuid: `ui-live-tr-${agentSessionId}`,
      timestamp: new Date().toISOString(),
      type: 'user',
      message: {
        role: 'user',
        content: [{ type: 'tool_result', tool_use_id: 'forever', content: 'collected build metadata' }],
      },
    }),
    JSON.stringify({
      parentUuid: null,
      isSidechain: false,
      cwd,
      sessionId: agentSessionId,
      uuid: `ui-live-ans-${agentSessionId}`,
      timestamp: new Date().toISOString(),
      type: 'assistant',
      message: {
        role: 'assistant',
        model: 'claude-opus-5-5',
        id: `ui-live-msg-${agentSessionId}`,
        stop_reason: null,
        content: [{ type: 'text', text: replyText }],
      },
    }),
  ];
  appendFileSync(file, `${lines.join('\n')}\n`);
  return true;
}

await run(
  async ({ backend, eachView }) => {
    await backend.ensureProject();

    const initialPlugins = await backend.api('GET', '/plugins');
    const uiCardsEntry = (initialPlugins?.plugins ?? []).find((p) => p?.manifest?.id === 'ui-cards');
    if (!uiCardsEntry || !uiCardsEntry.supported) {
      throw new Error(`測試後端未正確識別 ui-cards 插件：${JSON.stringify(uiCardsEntry)}`);
    }

    for (const scene of SCENES) {
      const session = await backend.startSession({ agent: 'claude' });
      const closing = scene.closed ? '\n```' : '';
      const reply = `${scene.lead}\n\n\`\`\`${scene.fence}\n${scene.code}${closing}`;

      if (scene.liveWorking) {
        await until(
          `假 Claude 啟動就緒（${scene.id}）`,
          async () => (await backend.live(session.id))?.cli?.state === 'idle',
        );
        await backend.api('POST', `/sessions/${session.id}/queue`, {
          text: `${scene.prompt}（一直工作）`,
        });
        await until(`假 Claude 進入工作中狀態（${scene.id}）`, async () => {
          const row = await backend.live(session.id);
          if (row?.cli?.state !== 'busy' || !row.agentSessionId) return false;
          return appendLiveStreamingReply(
            backend.dirs.claude,
            row.agentSessionId,
            backend.dirs.project,
            reply,
          );
        });
      } else {
        await backend.api('POST', `/sessions/${session.id}/queue`, { text: '准备示例' });
        await until(`假 Claude 會話就緒（${scene.id}）`, async () => {
          const row = await backend.live(session.id);
          if (row?.cli?.state !== 'idle' || !row.agentSessionId) return false;
          return appendIdleMessages(backend.dirs.claude, row.agentSessionId, backend.dirs.project, [
            { role: 'user', text: scene.prompt },
            { role: 'assistant', text: reply },
          ]);
        });
      }
      scene.sessionId = session.id;
    }

    async function openSession(page, view, sessionId) {
      await openFresh(page, backend, view, `#/s/${sessionId}`);
      if (!view.mobile) {
        const chat = await find(page, '对话', { role: 'button', exact: true, timeout: 2500 }).catch(
          () => null,
        );
        if (chat) await click(page, view, '对话', { role: 'button', exact: true });
      }
    }

    // 在對話區安全點擊（避開手機頂部標題列＋停頂問句氣泡 `y < 185` 與底部輸入框 `y > height - 200`）。
    async function clickInChatSafeArea(page, view, target, opts = {}) {
      await find(page, target, opts);
      let node = await reveal(page, view, target, opts);
      if (view.mobile) {
        const minY = 185;
        const maxY = view.height - 205;
        for (let attempt = 0; attempt < 10 && (node.y < minY || node.y > maxY); attempt++) {
          const dy = node.y < minY ? -190 : 190;
          await page.mouse.move(Math.round(view.width / 2), Math.round(view.height * 0.5));
          await page.mouse.wheel(0, dy);
          await page.waitForTimeout(280);
          const refreshed = (await nodes(page)).filter((n) =>
            typeof target === 'function' ? target(n) : n.label.includes(String(target)),
          );
          if (!refreshed.length) break;
          node = refreshed[opts.nth ?? 0] ?? refreshed[0];
        }
      }
      await page.mouse.click(node.x, node.y);
      await page.waitForTimeout(380);
      return node;
    }

    async function readInputValues(page) {
      return page.evaluate(() =>
        [...document.querySelectorAll('textarea, input')].map((el) => el.value || '').join('\n'),
      );
    }

    await eachView(async ({ page, view, shoot, check }) => {
      await backend.api('DELETE', '/plugins/ui-cards').catch(() => null);

      await openSession(page, view, SCENES[0].sessionId);
      await waitText(page, SCENES[0].lead);
      const codeBeforeEnable = await waitText(page, 'CardHeader("方案一：SQLite FTS5"', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check('插件停用时按普通代码块显示 OpenUI 原文', codeBeforeEnable);

      // 場景 05：打開「设置 → 插件」→ 點開「互动式卡片」安裝並啟用（並截圖）。
      await openSettings(page, view, '插件');
      await waitText(page, '互动式卡片');
      await click(page, view, '互动式卡片');
      await waitText(page, 'OpenUI');
      const installBtn = await find(page, '安装', { role: 'button', timeout: 3000 }).catch(() => null);
      if (installBtn) {
        await click(page, view, '安装', { role: 'button' });
        await waitText(page, '卸载');
      }
      await sleep(400);
      await shoot('05-plugin-settings');
      const enabledNow = await backend
        .api('GET', '/plugins')
        .then((r) => r.plugins.find((p) => p.manifest.id === 'ui-cards')?.enabled === true);
      check('设置 → 插件中已安装并启用「互动式卡片」', enabledNow);

      // 場景 01：直接關閉設定浮層（不重新整理頁面），驗證既有三方案對比會話立即渲染為卡片，且點擊方案一的「选择这个」只填入輸入框、不自動送出。
      await click(page, view, '关闭', { role: 'button', exact: true });
      await waitText(page, '返回插件', { gone: true, timeout: 8000 });
      if (view.mobile) {
        const drawerSetting = await find(page, '设置', { role: 'button', exact: true, timeout: 600 }).catch(
          () => null,
        );
        if (drawerSetting) {
          await page.mouse.click(view.width - 24, Math.round(view.height * 0.5));
          await sleep(450);
        }
        // 先捲回第一張方案卡頂部，避開停頂問句氣泡遮擋。
        await reveal(page, view, '方案一：SQLite FTS5');
        await page.mouse.move(Math.round(view.width / 2), Math.round(view.height * 0.5));
        await page.mouse.wheel(0, -240);
        await sleep(300);
      }
      await takeInputHere(page, view);
      await waitText(page, SCENES[0].expectText);
      const logCountBefore = backend.cliLog().length;
      if (view.mobile) {
        await clickInChatSafeArea(
          page,
          view,
          (n) => n.role === 'button' && n.label.includes('选择这个'),
          { nth: 0 },
        );
      } else {
        await click(
          page,
          view,
          (n) => n.role === 'button' && n.label.includes('选择这个') && n.x < 600,
        );
      }
      await sleep(450);
      const pickedShown = await waitText(page, '已填入输入框', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const draftInserted = await until(
        '草稿框填入方案一文字',
        async () => (await readInputValues(page)).includes('采用方案一：SQLite FTS5 内置全文检索'),
        8000,
      ).then(
        () => true,
        () => false,
      );
      const logCountAfter = backend.cliLog().length;
      check('点击卡片按钮后文字填入输入框且显示「已填入输入框」（无需刷新页面）', pickedShown && draftInserted);
      check('点击卡片按钮不会自动向 CLI 发送消息', logCountAfter === logCountBefore);
      await shoot('01-plans-compare');

      // 場景 02：建置與測試結果摘要。
      await openSession(page, view, SCENES[1].sessionId);
      await waitText(page, SCENES[1].expectText);
      const hasPassMetric = await waitText(page, '99.5%', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const hasFailRow = await waitText(page, 'session/reconnect_test', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check('建置摘要卡片完整显示通过率指标、进度横条与失败用例表', hasPassMetric && hasFailRow);
      await shoot('02-build-summary');

      // 場景 03：八個月數據與標籤頁切換（統一兩行指標「本月可用率 · 此前 99.81%」＋折線圖＋PieChart 轉表格）。
      await openSession(page, view, SCENES[2].sessionId);
      await waitText(page, SCENES[2].expectText);
      await waitText(page, '本月可用率 · 此前 99.81%', { timeout: 8000 });
      await sleep(300);
      await shoot('03-monthly-metrics');
      await click(page, view, '渠道占比', { role: 'button' });
      const pieAsTable = await waitText(page, '桌面客户端', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check('PieChart 按规范自动转为含占比的表格并可通过标签页切换', pieAsTable);

      // 場景 04a：仍在流式輸出途中（CLI 工作中 live && last）→ 顯示「生成中…」與未到達槽位虛線「等待后续内容…」＋底部未支援元件名。
      await openSession(page, view, SCENES[3].sessionId);
      await waitText(page, SCENES[3].expectText);
      await reveal(page, view, '已略过不支持的组件：DatePicker').catch(() => null);
      await sleep(250);
      const hasLiveGenerating = await waitText(page, '生成中', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const hasLivePending = await waitText(page, '等待后续内容', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const hasSkippedA = await waitText(page, '已略过不支持的组件：DatePicker', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check(
        '输出途中（CLI 工作中）显示「生成中…」与未到达槽位留位且底部完整列出未支持组件',
        hasLiveGenerating && hasLivePending && hasSkippedA,
      );
      await shoot('04-streaming-partial');

      // 場景 04b：已結束但內容不完整（CLI 已空閒）→ 不顯示「生成中…」與留位框，卡片底部改寫「内容不完整，部分组件未输出」。
      await openSession(page, view, SCENES[4].sessionId);
      await waitText(page, SCENES[4].expectText);
      await reveal(page, view, '内容不完整，部分组件未输出').catch(() => null);
      await sleep(250);
      const noGeneratingAfterEnd = await waitText(page, '生成中', { gone: true, timeout: 4000 }).then(
        () => true,
        () => false,
      );
      const noPendingAfterEnd = await waitText(page, '等待后续内容', { gone: true, timeout: 4000 }).then(
        () => true,
        () => false,
      );
      const hasEndedIncompleteNote = await waitText(page, '内容不完整，部分组件未输出', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check(
        '已结束但未完整的回复不画留位框，底部显示「内容不完整，部分组件未输出」',
        noGeneratingAfterEnd && noPendingAfterEnd && hasEndedIncompleteNote,
      );
      await shoot('04b-ended-incomplete');
    });
  },
  {
    env: {
      TAP_CODE_PLUGINS_DIR: path.join(REPO, 'plugins'),
    },
  },
);
