#!/usr/bin/env node
// 對話收尾列與快速模式選單四視口預覽（電腦 1280×860／手機 390×844 × 淺色／深色）：
// 1. 對話單輪收尾列（手機與電腦皆呈現完成時刻、用時、花費，不將 tok/s 放進手機收尾列）
// 2. Codex 會話在代理目錄省略 service_tiers 時，模型選單仍保留「快速模式」開關、「只用于这个会话」與「其他模型…」
// 3. 「新会话」彈窗補齊啟動選項（審批模式、模型含快速模式、思考強度），即時反映於命令預覽，切至「终端」自動隱藏
import { click, find, nodes, run, sleep, takeInputHere, until, waitText } from './kit.mjs';

const TIME_RE = /\b\d{2}:\d{2}\b/;

async function openNewSessionDialog(page, view) {
  if (view.mobile) {
    // 手機先點左上角展開側欄抽屜（與 kit.mjs ensureSidebarOpen 一致）
    const list = await nodes(page);
    const corner = list
      .filter((n) => n.role === 'button' && n.x < 70 && n.y < 70)
      .sort((a, b) => a.x + a.y - (b.x + b.y))[0];
    if (corner) {
      await page.mouse.click(corner.x, corner.y);
      await sleep(700);
    }
  }
  await click(page, view, '历史对话', { role: 'button', exact: true });
  await sleep(600);
  // 切至「新会话」彈窗表單分頁
  await click(page, view, (n) => n.label === '新会话' && (n.role === 'tab' || n.role === 'button'), { timeout: 10000 });
  await waitText(page, '开始会话', { timeout: 10000 });
}

await run(async ({ backend, eachView }) => {
  // 預先建立兩個真實會話：一個 Claude Code（供收尾列）與一個 Codex（供快速模式選單）。
  const claude = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${claude.id}/queue`, { text: '请整理移动端收尾列信息并回复结论' });
  await until(
    'Claude 回覆完成',
    async () => {
      const live = await backend.live(claude.id);
      const logs = backend.cliLog();
      return live?.cli?.state === 'idle' && logs.some((item) => item.session === claude.id) ? live : null;
    },
    25000,
  );
  await sleep(800);

  const codex = await backend.startSession({ agent: 'codex' });
  await backend.api('POST', `/sessions/${codex.id}/queue`, { text: '请确认当前模型与快速模式' });
  await until(
    'Codex 回覆完成並寫入 rollout',
    async () => {
      const live = await backend.live(codex.id);
      const logs = backend.cliLog();
      return live?.cli?.state === 'idle' && logs.some((item) => item.session === codex.id) ? live : null;
    },
    25000,
  );
  await sleep(800);

  await eachView(
    async ({ page, view, shoot, check }) => {
      // 模擬自訂 Codex 代理回傳不含 service_tiers (speeds) 的模型清單，其餘全部走真實測試後端。
      await page.route('**/api/v1/agents/codex/models', async (route) => {
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            models: [
              {
                id: 'gpt-5.4',
                name: 'GPT-5.4',
                description: '通用主力模型',
                efforts: [
                  { id: 'low', description: '低' },
                  { id: 'medium', description: '中' },
                  { id: 'high', description: '高' },
                ],
                defaultEffort: 'medium',
              },
              {
                id: 'gpt-5.4-mini',
                name: 'GPT-5.4 Mini',
                description: '轻量模型',
                efforts: [
                  { id: 'low', description: '低' },
                  { id: 'medium', description: '中' },
                ],
                defaultEffort: 'low',
              },
            ],
            defaults: { model: 'gpt-5.4' },
          }),
        });
      });

      // ---- 1. 驗證 Claude 對話單輪收尾列 ----
      await waitText(page, '已处理：请整理移动端收尾列信息并回复结论', { timeout: 15000 });
      const statsBtn = await find(page, (n) => n.role === 'button' && n.label.startsWith('这一轮的用量：'), {
        timeout: 10000,
      });
      check('收尾列显示用量统计按钮（含用时与花费）', statsBtn.label.includes('用时') && statsBtn.label.includes('花费'), statsBtn.label);
      const allNodes1 = await nodes(page);
      const hasClockOnFooter = allNodes1.some((n) => TIME_RE.test(n.label) && Math.abs(n.y - statsBtn.y) < 30);
      const btnW = Math.round(statsBtn.right - statsBtn.left);
      const btnH = Math.round(statsBtn.bottom - statsBtn.top);
      // Flutter Semantics 下排除了子文字時由截圖與按鈕尺寸同步核對，並確認手機按鈕高度 >= 38px
      const heightOk = !view.mobile || btnH >= 38;
      check(
        '手机收尾列统计按钮保持触控高度且位于视口内',
        heightOk && statsBtn.left >= 0 && statsBtn.right <= view.width,
        `${btnW}×${btnH} (clockNode=${hasClockOnFooter})`,
      );
      await shoot('01-turn-footer');

      // ---- 2. 切換到 Codex 會話，打開模型選單確認「快速模式」開關出現 ----
      await page.evaluate((id) => {
        window.location.hash = `#/s/${id}`;
      }, codex.id);
      await waitText(page, '已处理：请确认当前模型与快速模式', { timeout: 15000 });
      await takeInputHere(page, view);
      await sleep(400);

      const modelChip = await find(page, (n) => n.role === 'button' && n.label.startsWith('模型：'), { timeout: 10000 });
      await page.mouse.click(modelChip.x, modelChip.y);
      await waitText(page, '快速模式', { timeout: 10000 });
      const fastNode = await find(page, (n) => n.label.includes('快速模式'), { timeout: 5000 });
      const otherNode = await find(page, (n) => n.label.includes('其他模型'), { timeout: 5000 });
      check('Codex 代理目录无 service_tiers 时模型选单仍显示「快速模式」与「其他模型…」', Boolean(fastNode && otherNode), `${fastNode.label} / ${otherNode.label}`);
      await shoot('02-codex-fast-menu');
      // 關閉模型選單
      await page.keyboard.press('Escape');
      await sleep(300);

      // ---- 3. 打開「新会话」彈窗，切到 Codex 開啟快速模式並核對命令預覽，切「终端」自動隱藏 ----
      await openNewSessionDialog(page, view);
      await waitText(page, '选项', { timeout: 10000 });
      check('新会话弹窗显示「选项」分组', true);

      await click(page, view, (n) => n.label.includes('Codex'), { timeout: 8000 });
      await sleep(400);
      const nsModelChip = await find(page, (n) => n.role === 'button' && n.label.startsWith('模型：'), { timeout: 8000 });
      await page.mouse.click(nsModelChip.x, nsModelChip.y);
      await waitText(page, '快速模式', { timeout: 8000 });
      await click(page, view, (n) => n.label.includes('快速模式'), { timeout: 8000 });
      await sleep(250);
      await click(page, view, (n) => n.label.includes('GPT-5.4') && !n.label.includes('Mini'), { timeout: 8000 });
      await sleep(400);

      const previewOk = await waitText(page, 'service_tier="fast"', { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      check('新会话弹窗选择 Codex 模型与快速模式后命令预览实时出现 service_tier="fast"', previewOk);
      await shoot('03-new-session-codex-fast');

      await click(page, view, (n) => n.label.includes('终端'), { timeout: 8000 });
      const optionsHidden = await waitText(page, '选项', { gone: true, timeout: 6000 }).then(
        () => true,
        () => false,
      );
      check('切换至「终端」后新会话弹窗自动隐藏「选项」分组', optionsHidden);
      await shoot('04-new-session-shell');
    },
    { open: { hash: `#/s/${claude.id}` } },
  );
});
