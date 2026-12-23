#!/usr/bin/env node
// 狀態列浮層與上下文上限四視口預覽（電腦 1280×860／手機 390×844 × 淺色／深色）：
// 1. 額度浮層（方案 A 一體式雙刻度＋首幀零跳動實測：量測 /quota 延遲返回前後高度差 == 0）
// 2. 上下文浮層（方案 A 一體式＋「剩余可用」＋「当前会话上下文上限」分段控制）
// 3. 單會話即時切換上下文上限（點擊 500K 後比例與總大小即時更新）
// 4. 本機資源浮層（方案 A 無框中框）
// 5. 設定頁 Agent 模型「默认上下文上限」
import { click, find, nodes, openSettings, run, sleep, until, waitText } from './kit.mjs';

async function enableSemantics(page, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if ((await page.locator('flt-semantics').count()) > 3) return;
    await page.evaluate(() => document.querySelector('flt-semantics-placeholder')?.click());
    await sleep(250);
  }
}

async function popoverBox(page, label) {
  const list = await nodes(page);
  const hit = list.find((n) => n.label === label && n.w > 150 && n.h > 80);
  if (hit) return { width: hit.w, height: hit.h, top: hit.top, bottom: hit.bottom };
  // 若浮層外層被 Flutter 拆成子節點，取所有屬於浮層區域（靠底部狀態列上方）的包圍盒
  const el = page.locator(`flt-semantics[aria-label="${label}"]`).first();
  if ((await el.count()) > 0) {
    const box = await el.boundingBox();
    if (box && box.height > 40) return box;
  }
  return null;
}

await run(async ({ backend, eachView }) => {
  const claude = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${claude.id}/queue`, { text: '请汇报当前上下文与额度状态' });
  await until(
    'Claude 首輪回覆完成',
    async () => {
      const live = await backend.live(claude.id);
      const logs = backend.cliLog();
      return live?.cli?.state === 'idle' && logs.some((item) => item.session === claude.id) ? live : null;
    },
    25000,
  );
  await sleep(700);

  const nowSec = Math.floor(Date.now() / 1000);
  const nowMs = Date.now();
  const mockStatusLine = {
    at: nowMs,
    model: { id: 'claude-opus-4-6', display_name: 'Opus 4.6' },
    context_window: {
      context_window_size: 1000000,
      total_input_tokens: 740000,
      used_percentage: 15,
      current_usage: {
        cache_read_input_tokens: 140000,
        cache_creation_input_tokens: 10000,
        input_tokens: 2000,
        output_tokens: 600,
      },
    },
    rate_limits: {
      five_hour: { used_percentage: 38, resets_at: nowSec + 2 * 3600 + 14 * 60, window_minutes: 300 },
      seven_day: { used_percentage: 64, resets_at: nowSec + 4 * 86400 + 6 * 3600, window_minutes: 10080 },
    },
  };
  const mockQuotaWindows = [
    {
      agent: 'claude',
      kind: 'five_hour',
      usedPercent: 38,
      resetsAt: nowSec + 2 * 3600 + 14 * 60,
      windowMinutes: 300,
      lasts: true,
      at: nowMs,
      spentUsd: 1.84,
    },
    {
      agent: 'claude',
      kind: 'seven_day',
      usedPercent: 64,
      resetsAt: nowSec + 4 * 86400 + 6 * 3600,
      windowMinutes: 10080,
      runsOutAt: nowSec + 3 * 86400,
      lasts: false,
      at: nowMs,
      spentUsd: 24.1,
    },
  ];

  await eachView(
    async ({ page, view, shoot, check }) => {
      // 追蹤單會話上下文上限 PUT 請求（支援舊版後端尚未提供該接口時也能驗證前後端互動契約）。
      let currentContextWindow = null;
      let lastPutPage = null;
      let putCount = 0;

      // 攔截 /api/v1/info 宣告 sessionContextWindow 能力，其餘欄位保留真實後端回應。
      await page.route('**/api/v1/info', async (route) => {
        const res = await route.fetch();
        const json = await res.json();
        json.capabilities = { ...(json.capabilities || {}), sessionContextWindow: true };
        await route.fulfill({ response: res, json });
      });

      // 攔截 transcript 回應注入真實比例的 statusLine（Claude current_usage 152K / 1M + rate_limits）。
      await page.route(`**/api/v1/sessions/${claude.id}/transcript*`, async (route) => {
        const res = await route.fetch();
        const json = await res.json();
        json.statusLine = mockStatusLine;
        await route.fulfill({ response: res, json });
      });

      // 攔截 /api/v1/quota 故意延遲 450ms 返回（微調 spentUsd），以實測零跳動（beforeHeight == afterHeight）。
      let quotaFulfilled = false;
      await page.route('**/api/v1/quota', async (route) => {
        await sleep(450);
        quotaFulfilled = true;
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            windows: mockQuotaWindows.map((w) =>
              w.kind === 'five_hour' ? { ...w, spentUsd: 1.92 } : w,
            ),
          }),
        });
      });

      // 攔截 PUT /context-window：若真實後端已支援則轉發，若後端尚未提供該接口（404）則以契約回應。
      await page.route(`**/api/v1/sessions/${claude.id}/context-window`, async (route) => {
        if (route.request().method() !== 'PUT') return route.continue();
        putCount += 1;
        const body = route.request().postDataJSON() || {};
        currentContextWindow = body.contextWindow ?? null;
        lastPutPage = typeof body.page === 'string' && body.page.length > 0 ? body.page : null;
        const res = await route.fetch();
        if (res.status() < 400) {
          await route.fulfill({ response: res });
          return;
        }
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            ok: true,
            reconnected: false,
            pendingReconnect: false,
            session: { ...claude, contextWindow: currentContextWindow },
          }),
        });
      });

      await page.reload({ waitUntil: 'domcontentloaded' });
      await enableSemantics(page);
      await waitText(page, '请汇报当前上下文与额度状态', { timeout: 20000 });
      await sleep(700);

      // ---- 1. 整體狀況（額度）浮層＋零跳動實測 ----
      const overviewBtn = await find(
        page,
        (n) => n.role === 'button' && n.label.startsWith('整体状况'),
        { timeout: 12000 },
      );
      quotaFulfilled = false;
      await page.mouse.click(overviewBtn.x, overviewBtn.y);
      await waitText(page, '5 小时窗口', { timeout: 10000 });
      const boxBefore = await popoverBox(page, '整体状况');
      await until('延迟 /quota 返回', () => (quotaFulfilled ? true : null), 5000);
      await sleep(300);
      const boxAfter = await popoverBox(page, '整体状况');

      const zeroJump =
        boxBefore != null &&
        boxAfter != null &&
        Math.abs(boxAfter.height - boxBefore.height) < 0.5;
      check(
        '整体状况浮层在 /quota 延迟返回前后高度零跳动',
        zeroJump,
        `before=${boxBefore?.height?.toFixed(1)}, after=${boxAfter?.height?.toFixed(1)}`,
      );

      const hasBelowPace = await waitText(page, '低于时间进度', { timeout: 4000 }).then(
        () => true,
        () => false,
      );
      const hasSpent = await waitText(page, '已花费', { timeout: 4000 }).then(
        () => true,
        () => false,
      );
      check('整体状况显示双刻度状态「低于时间进度」与「已花费」', hasBelowPace && hasSpent);
      await shoot('01-quota-popover');

      await page.keyboard.press('Escape');
      await sleep(250);

      // ---- 2. 上下文浮層（152k / 1M → 15%） ----
      const ctxBtn = await find(page, (n) => n.role === 'button' && n.label.startsWith('上下文已用'), {
        timeout: 12000,
      });
      await page.mouse.click(ctxBtn.x, ctxBtn.y);
      await waitText(page, '会话上下文', { timeout: 10000 });
      const hasRatio1m = await waitText(page, '152k / 1M', { timeout: 5000 }).then(
        () => true,
        () => false,
      );
      const hasLimitControl = await waitText(page, '当前会话上下文上限', { timeout: 5000 }).then(
        () => true,
        () => false,
      );
      const hasFreeLegend = await waitText(page, '剩余可用', { timeout: 5000 }).then(
        () => true,
        () => false,
      );
      check(
        '上下文浮层采用方案 A 布局并按 Claude current_usage 显示 152k / 1M 与上限分段',
        hasRatio1m && hasLimitControl && hasFreeLegend,
        `ratio1m=${hasRatio1m}, limitControl=${hasLimitControl}, freeLegend=${hasFreeLegend}`,
      );
      await shoot('02-context-popover');

      // ---- 3. 單會話即時切換上限為 500K（152k / 500k → 30%） ----
      await click(page, view, '500K', { role: 'button', exact: true, timeout: 8000 });
      await sleep(400);
      const hasRatio500k = await waitText(page, '152k / 500k', { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      check(
        '单会话点击 500K 后立即切换为 152k / 500k 并送出含 page 的 PUT /context-window',
        hasRatio500k && putCount >= 1 && currentContextWindow === 500000 && Boolean(lastPutPage),
        `ratio500k=${hasRatio500k}, putCount=${putCount}, val=${currentContextWindow}, hasPage=${Boolean(lastPutPage)}`,
      );
      await shoot('03-context-popover-500k');

      await page.keyboard.press('Escape');
      await sleep(250);

      // ---- 4. 本機資源浮層（方案 A 無框中框） ----
      const machineBtn = (await nodes(page)).find((n) => n.role === 'button' && n.label.startsWith('本机'));
      if (machineBtn) {
        await page.mouse.click(machineBtn.x, machineBtn.y);
      } else {
        const moreBtn = await find(page, (n) => n.role === 'button' && n.label.startsWith('更多'), {
          timeout: 8000,
        });
        await page.mouse.click(moreBtn.x, moreBtn.y);
        await sleep(350);
        await click(page, view, (n) => n.role === 'button' && n.label.includes('本机'), { timeout: 8000 });
      }
      const hasCpu = await waitText(page, 'CPU', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const hasOccupy = await waitText(page, '各会话的占用', { timeout: 5000 }).then(
        () => true,
        () => false,
      );
      check('本机浮层采用方案 A 布局显示 CPU 与「各会话的占用」', hasCpu && hasOccupy);
      await shoot('04-machine-popover');

      await page.keyboard.press('Escape');
      await sleep(250);

      // ---- 5. 设置 → Agent → Antigravity（会话默认：默认上下文上限） ----
      await openSettings(page, view, 'Agent');
      await sleep(500);
      await click(page, view, (n) => n.role === 'button' && n.label.startsWith('Antigravity'), { timeout: 10000 });
      const hasDefaultCtx = await waitText(page, '默认上下文上限', { timeout: 10000 }).then(
        () => true,
        () => false,
      );
      check('设置 → Agent → Antigravity 显示「默认上下文上限」', hasDefaultCtx);
      await shoot('05-settings-context-limit');
    },
    { open: { hash: `#/s/${claude.id}` } },
  );
});
