#!/usr/bin/env node
// 设置的层级（电脑 1280×860／手机 390×844 × 浅色／深色）：
// 1. Agent → Claude Code：电脑上路径一列是「‹ Agent › Claude Code」。
// 2. 再进入「模型」：电脑上路径一列右边是自动保存的状态，向下卷动后仍在顶部；手机上状态吸在标题列下方。
// 3. 返回 Claude Code，点击「运行与维护」的「对话解析」：换到「对话解析」一类（电脑左侧选中对话解析，手机返回回到设置首页）。
// 4. 搜索「思考强度」：每个 CLI 的「模型」各一条，点击后直接打开 Claude Code 的「模型」。
// 用法：node scripts/preview/settings-route.mjs --server <tap-code-server> --app app/build/web --out <目录>
import { click, find, nodes, openSettings, run, waitText } from './kit.mjs';

/// 讀屏樹裡有沒有這一個（不等）。
async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

const byLabel = (label) => (node) => node.label === label;

await run(async ({ eachView }) => {
  await eachView(async ({ page, view, shoot, check }) => {
    await openSettings(page, view, 'Agent');
    await click(page, view, 'Claude Code 的设置');
    await waitText(page, '运行与维护', { timeout: 20000 });
    await page.waitForTimeout(500);
    if (!view.mobile) {
      check('路径一列有「返回上一层」与「返回Agent」', (await has(page, byLabel('返回上一层'))) && (await has(page, byLabel('返回Agent'))));
    }
    await shoot('1-claude');

    await click(page, view, '模型');
    const status = await find(page, '更改自动保存至 settings.json', { timeout: 15000 });
    check('「模型」页有自动保存的状态', Boolean(status));
    await page.waitForTimeout(500);
    await shoot('2-model');
    const before = (await find(page, '更改自动保存至 settings.json')).y;
    // 向下卷动内容：状态仍在原处。
    await page.mouse.move(view.width * (view.mobile ? 0.5 : 0.7), view.height * 0.7);
    await page.mouse.wheel(0, 1200);
    await page.waitForTimeout(700);
    const after = (await find(page, '更改自动保存至 settings.json')).y;
    check(`卷动后自动保存的状态位置不变（${Math.round(before)} → ${Math.round(after)}）`, Math.abs(after - before) < 2);
    await shoot('3-model-scrolled');

    await click(page, view, '返回Claude Code', { exact: true });
    await waitText(page, '运行与维护', { timeout: 15000 });
    // 「运行与维护」里的「对话解析」一列（电脑左侧也有「对话解析」分类：取右侧那一列）。
    // 「运行与维护」在页面底部：先在面板里卷到底（kit 只确认在整个视窗内，在面板下缘之外会点到面板外的遮罩）。
    await page.mouse.move(view.width * (view.mobile ? 0.5 : 0.6), view.height * 0.5);
    await page.mouse.wheel(0, 3000);
    await page.waitForTimeout(700);
    const parserRow = await click(
      page,
      view,
      (node) => node.leaf && node.label.startsWith('对话解析') && node.x > (view.mobile ? 0 : 440) && node.role !== 'heading',
      { nth: 0 },
    );
    console.log(`对话解析一列：${parserRow?.role} ${parserRow?.label} @ (${Math.round(parserRow?.x)}, ${Math.round(parserRow?.y)})`);
    await page.waitForTimeout(1200);
    check('换到对话解析：路径是「对话解析 › Claude Code」', await has(page, byLabel('返回对话解析')));
    check('Agent 那几层已收起', !(await has(page, byLabel('返回Agent'))));
    await shoot('4-parser');

    if (view.mobile) {
      await click(page, view, '返回对话解析', { exact: true });
      await page.waitForTimeout(600);
      check('对话解析一类的返回键写「设置」', await has(page, byLabel('返回设置')));
      await click(page, view, '返回设置', { exact: true });
      await page.waitForTimeout(600);
    }
    // 搜索「思考强度」。
    const field = await find(page, (node) => ['input', 'textbox', 'textarea'].includes(node.role) && `${node.label} ${node.placeholder}`.includes('搜索'));
    await page.mouse.click(field.x, field.y);
    // 電腦網頁版開著讀屏樹時，搜尋欄從空白變成有字的那一下會失焦（原本就有）：打第一個字後再點一次欄位。
    await page.keyboard.type('思', { delay: 30 });
    await page.waitForTimeout(400);
    await page.mouse.click(field.x, field.y);
    await page.keyboard.press('End');
    await page.keyboard.type('考强度', { delay: 30 });
    await page.waitForTimeout(800);
    check('搜索结果有「Claude Code · 模型」', await has(page, (node) => node.label.includes('Claude Code · 模型')));
    check('搜索结果有「Codex · 模型」', await has(page, (node) => node.label.includes('Codex · 模型')));
    check('搜索栏是「思考强度」', await has(page, (node) => node.role === 'input' && /思考强度/.test(`${node.label} ${node.value ?? ''}`)) || (await page.evaluate(() => [...document.querySelectorAll('input')].some((el) => el.value === '思考强度'))));
    await shoot('5-search');
    await click(page, view, (node) => node.label.includes('Claude Code · 模型'), { nth: 0 });
    await page.waitForTimeout(1500);
    check('直接打开「模型」', Boolean(await find(page, '更改自动保存至 settings.json', { timeout: 15000 })));
    check('返回上一层是 Claude Code', await has(page, byLabel('返回Claude Code')));
    if (!view.mobile) {
      // 搜尋結果裡同屬 Agent 的幾筆只有打開的那一筆是選中的樣子。
      const selected = await page.evaluate(() =>
        [...document.querySelectorAll('flt-semantics[aria-selected="true"], flt-semantics[aria-current="true"]')].map((el) => el.getAttribute('aria-label') || el.textContent),
      );
      check(`搜索结果只有「Claude Code · 模型」是选中的（${selected.join('、')}）`, selected.length === 1 && selected[0].includes('Claude Code · 模型'));
    }
    await shoot('6-search-model');
  });
});
