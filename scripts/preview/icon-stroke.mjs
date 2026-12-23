#!/usr/bin/env node
// 图标线宽按尺寸调整的前后对照：会话页（会话栏、顶栏、输入卡的工具列、对话里的步骤）与 Claude Code 的设置页，
// 四种画面各截一张。
// 同一份脚本分别接改动前与改动后的网页版跑，比较两边的截图。
// 用法：node scripts/preview/icon-stroke.mjs --server <tap-code-server> --app <网页版> --out <目录>
import { click, openSettings, run, until, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  const session = await backend.startSession({ agent: 'claude' });
  await backend.startSession({ agent: 'codex' });
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '整理会话栏的图标' });
  await until(
    '假的 Claude Code 回复',
    async () =>
      backend
        .cliLog()
        .some((item) => item.session === session.id && item.text.includes('整理会话栏的图标')),
    20000,
  );

  await eachView(
    async ({ page, view, shoot, check }) => {
      await waitText(page, '已处理', { timeout: 20000 });
      await page.waitForTimeout(1200);
      await shoot('1-session');
      check('会话页显示对话与输入卡', true);

      await openSettings(page, view, 'Agent');
      await click(page, view, 'Claude Code 的设置');
      await waitText(page, '运行与维护', { timeout: 20000 });
      await page.waitForTimeout(1000);
      await shoot('2-settings');
      check('设置页已打开', true);
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
