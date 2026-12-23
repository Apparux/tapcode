#!/usr/bin/env node
// 外观的「字重」（电脑 1280×860／手机 390×844 × 浅色／深色）：同一个会话先照「标准」截图，再到「设置 → 外观」点击
// 「较粗」，回到会话再截一次，比对界面与对话的字是否一起变粗。字重只存在这台设备上（Prefs），每种画面是新的浏览器
// context，开始时都是「标准」。
// 用法：node scripts/preview/font-weight.mjs --server <tap-code-server> --app app/build/web --out <目录>
import { click, enableSemantics, find, openSettings, run, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  const session = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '请用一段话说明字重设置' });

  await eachView(
    async ({ page, view, shoot, check }) => {
      await waitText(page, '已处理', { timeout: 30000 });
      await shoot('1-regular');

      if (view.mobile) {
        await openSettings(page, view, '外观');
      } else {
        // 電腦上打開設定時「外观」同時是分類按鈕與頁面標題：只點分類按鈕。
        await openSettings(page, view);
        await click(page, view, '外观', { role: 'button', exact: true });
        await page.waitForTimeout(600);
      }
      const regular = await find(page, '标准', { exact: true, timeout: 15000 });
      check('外观里有「字重」的「标准」', Boolean(regular));
      await click(page, view, '较粗', { exact: true });
      await page.waitForTimeout(800);
      await shoot('2-appearance-bold');

      const saved = await page.evaluate(() => {
        for (let i = 0; i < localStorage.length; i++) {
          const key = localStorage.key(i);
          const value = localStorage.getItem(key) ?? '';
          if (value.includes('fontWeight')) return value.includes('bold');
        }
        return false;
      });
      check('「较粗」已保存在这台设备上', saved);

      // 重新载入页面回到会话：同时确认重新打开时照存着的字重画。
      await page.reload();
      await page.waitForSelector('flutter-view', { timeout: 60000 });
      await enableSemantics(page);
      await waitText(page, '已处理', { timeout: 30000 });
      await page.waitForTimeout(800);
      await shoot('3-session-bold');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
