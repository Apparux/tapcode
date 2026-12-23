#!/usr/bin/env node
// 插件的设置改了就存（电脑 1280×860／手机 390×844 × 浅色／深色）：设置 → 插件 → 语言转换。
// 1. 没有「保存」按钮与底部保存列，页顶写「更改自动保存」。
// 2. 切换「Claude Code」立即保存（后端的设置已改），可以撤销（后端换回原来的）。
// 3. 个人词库添加一个词立即保存；删除后也立即保存。
// 4. 关闭设置时不询问是否保存。
// 测试后端在各个画面之间共用：每个画面打开前经接口启用插件并清空它的设置。插件取自仓库的 plugins/（kit 会滤掉外层的
// TAP_CODE*，所以经 run 的 env 指定）。
// 用法：node scripts/preview/settings-plugin-autosave.mjs --server <tap-code-server> --app app/build/web --out <目录>
import path from 'node:path';
import { REPO, click, nodes, openSettings, run, waitText } from './kit.mjs';

async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

/// 等某个读屏节点出现（`gone` 时等它消失），最多等 `timeout` 毫秒；返回最后是否符合。
async function waitNode(page, predicate, { gone = false, timeout = 15000 } = {}) {
  const until = Date.now() + timeout;
  for (;;) {
    if ((await has(page, predicate)) !== gone) return true;
    if (Date.now() > until) return false;
    await page.waitForTimeout(400);
  }
}

/// 卷到面板里看得见再点：电脑上面板下缘（视窗高度减约 90）之外会点到遮罩、关掉设置，滚轮放在路径一列的左缘；
/// 手机上滚轮只卷约四分之一，步子放大。
async function tap(page, view, predicate, { steps = 24 } = {}) {
  const limit = view.mobile ? view.height - 8 : view.height - 110;
  const back = (await nodes(page)).find((n) => n.label === '返回上一层');
  const x = view.mobile ? 10 : back ? back.left + 2 : view.width / 2;
  const seen = [];
  for (let i = 0; i <= steps; i++) {
    const node = (await nodes(page)).find(predicate);
    seen.push(node ? Math.round(node.top) : '无');
    if (node && node.top >= 0 && node.bottom <= limit) {
      await page.mouse.click(node.x, node.y);
      await page.waitForTimeout(350);
      return node;
    }
    if (i === steps) break;
    await page.mouse.move(x, view.height * 0.55);
    const step = view.mobile ? 960 : 240;
    await page.mouse.wheel(0, node && node.top < 0 ? -step : step);
    await page.waitForTimeout(250);
  }
  throw new Error(`卷动 ${steps} 次后仍不在面板内；每次的位置：${seen.join(' → ')}`);
}

/// 点输入框（照读屏标签）后逐字输入。
async function typeIn(page, view, label, text) {
  await tap(
    page,
    view,
    (n) => ['input', 'textarea', 'textbox'].includes(n.role) && n.label.includes(label),
  );
  await page.keyboard.type(text, { delay: 20 });
  await page.waitForTimeout(300);
}

/// 等后端的设置符合条件（自动保存在点击后的下一刻才送出）；返回最后一次读到的设置。
async function waitSettings(backend, predicate, timeout = 10000) {
  const until = Date.now() + timeout;
  for (;;) {
    const settings = (await backend.api('GET', '/plugins/lang-convert/settings'))?.settings ?? {};
    if (predicate(settings) || Date.now() > until) return settings;
    await new Promise((resolve) => setTimeout(resolve, 300));
  }
}

const personalOf = (settings) => JSON.parse(settings.personal ?? '[]');
const hasWord = (settings) =>
  personalOf(settings).some((word) => word[0] === '视频' && word[1] === '影片');

await run(
  async ({ backend, eachView }) => {
    const reset = async () => {
      await backend.api('PATCH', '/plugins/lang-convert', { enabled: true });
      await backend.api('PUT', '/plugins/lang-convert/settings', { settings: {} });
      return {};
    };
    await eachView(
      async ({ page, view, shoot, check }) => {
        await openSettings(page, view);
        await tap(
          page,
          view,
          (n) => n.role === 'button' && (n.label === '插件' || n.label.startsWith('插件，')),
        );
        await page.waitForTimeout(600);
        await tap(page, view, (n) => n.role === 'button' && n.label.startsWith('语言转换'));
        await waitText(page, '转换语言', { timeout: 20000 });
        await page.waitForTimeout(600);
        check('页顶写「更改自动保存」', await has(page, (n) => n.label.includes('更改自动保存')));
        check(
          '没有「保存」「放弃」按钮',
          !(await has(
            page,
            (n) => n.role === 'button' && (n.label.startsWith('保存') || n.label === '放弃'),
          )),
        );
        await shoot('1-plugin-page');

        // 切换：立即保存，可以撤销。
        await tap(page, view, (n) => n.label.startsWith('Claude Code'));
        const shown = await waitNode(page, (n) => n.label === '撤销');
        let settings = await waitSettings(backend, (s) => s.convertOnSend != null);
        check('切换后页顶出现「撤销」（已保存才有；「已保存」是朗读区的字，看截图）', shown);
        check(
          '切换「Claude Code」立即保存',
          settings.convertOnSend === '{"claude":true,"codex":false}',
          `后端：${settings.convertOnSend ?? '未设置'}`,
        );
        check(
          '没有底部保存列（「项更改未保存」）',
          !(await has(page, (n) => n.label.includes('项更改未保存'))),
        );
        await shoot('2-plugin-saved');
        await tap(page, view, (n) => n.role === 'button' && n.label === '撤销');
        settings = await waitSettings(backend, (s) => s.convertOnSend == null);
        check(
          '撤销：后端换回原来的（未设置）',
          settings.convertOnSend == null,
          `后端：${settings.convertOnSend}`,
        );

        // 个人词库：添加一个词立即保存，删除也立即保存。
        await typeIn(page, view, '原文（简体）', '视频');
        await typeIn(page, view, '写成', '影片');
        await tap(page, view, (n) => n.role === 'button' && n.label === '加入');
        settings = await waitSettings(backend, hasWord);
        check('添加的词立即保存', hasWord(settings), `后端：${settings.personal ?? '未设置'}`);
        await shoot('3-plugin-dict');
        await tap(page, view, (n) => n.role === 'button' && n.label === '删除“视频”');
        settings = await waitSettings(backend, (s) => !hasWord(s));
        check('删除的词也立即保存', !hasWord(settings), `后端：${settings.personal ?? '未设置'}`);
        await shoot('3b-plugin-deleted');

        // 关闭设置：不询问是否保存。
        await click(page, view, '关闭', { role: 'button', exact: true });
        await page.waitForTimeout(900);
        check(
          '关闭设置时不询问是否保存',
          !(await has(page, (n) => n.label.includes('要保存对设置的更改吗'))),
        );
        check(
          '设置已关闭',
          await waitNode(page, (n) => n.label.includes('更改自动保存'), { gone: true }),
        );
        await shoot('4-closed');
      },
      { open: reset },
    );
  },
  { env: { TAP_CODE_PLUGINS_DIR: path.join(REPO, 'plugins') } },
);
