#!/usr/bin/env node
// 各 CLI 的设置小页与 Agent 首页（电脑 1280×860／手机 390×844 × 浅色／深色）：
// 1. Agent 首页：「CLI」与「添加与检测」两张卡。
// 2. Claude Code 页：「运行与维护」一段，多组配置只从头部胶囊进入（下方不再重复一列）。
// 3.「模型」：基本设置一张卡，「模型对应」另一段（有小标题与说明）。
// 4.「权限」：添加一条规则与一个额外的目录，两个输入框左缘对齐；清单的移除按钮读作「移除…」。
// 5.「环境变量」：添加两个变量；手机上两个变量之间一条接缝（值的下缘到下一个名称的上缘 21），电脑上一列一个（间隔 6）。
// 用法：node scripts/preview/settings-cli-pages.mjs --server <tap-code-server> --app app/build/web --out <目录>
import { click, fill, find, nodes, openSettings, reveal, run, waitText } from './kit.mjs';

async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

const input = (label) => (node) => node.role === 'input' && node.label === label;

/// 分段的小标题：网页版画成标题元素（h1–h6 或 role=heading），kit 的 nodes 不收，直接查。
async function hasHeading(page, text) {
  return page.evaluate(
    (want) => [...document.querySelectorAll('h1, h2, h3, h4, h5, h6, [role=heading]')].some((el) => el.textContent.trim() === want),
    text,
  );
}

/// 在面板里卷到底（kit 只确认在整个视窗内；电脑上面板下缘之外会点到面板外的遮罩）。
async function scrollPanel(page, view, dy = 1200) {
  await page.mouse.move(view.width / 2, view.height / 2);
  await page.mouse.wheel(0, dy);
  await page.waitForTimeout(500);
}

async function back(page, view) {
  await click(page, view, '返回Claude Code', { exact: true });
  await waitText(page, '运行与维护', { timeout: 15000 });
}

await run(async ({ eachView }) => {
  await eachView(async ({ page, view, shoot, check }) => {
    await openSettings(page, view, 'Agent');
    await waitText(page, '添加与检测', { timeout: 20000 });
    check('Agent 首页有「添加与检测」一段的标题', await hasHeading(page, '添加与检测'));
    check('「添加 CLI」在「添加与检测」里', await has(page, (n) => n.label.startsWith('添加 CLI')));
    await shoot('1-agents');

    await click(page, view, 'Claude Code 的设置');
    await waitText(page, '运行与维护', { timeout: 20000 });
    await page.waitForTimeout(600);
    check('头部有多组配置的胶囊', await has(page, (n) => n.label.startsWith('打开多组配置，当前使用')));
    await shoot('2-detail');
    await scrollPanel(page, view);
    check('「运行与维护」里不再重复「多组配置」一列', !(await has(page, (n) => n.label.startsWith('多组配置'))));
    await shoot('3-detail-bottom');
    await scrollPanel(page, view, -1200);

    await click(page, view, '模型');
    await find(page, '更改自动保存至 settings.json', { timeout: 15000 });
    await page.waitForTimeout(500);
    check('「模型对应」是单独一段的小标题', await hasHeading(page, '模型对应'));
    check('「模型对应」下方一行说明', await has(page, (n) => n.label === '连接中转站或其他供应商时使用'));
    await shoot('4-model');
    await back(page, view);

    await click(page, view, '权限');
    await waitText(page, '规则', { timeout: 15000 });
    await page.waitForTimeout(500);
    await fill(page, view, '规则', 'Bash(npm run test:*)', { enter: true });
    await page.waitForTimeout(1200);
    await reveal(page, view, input('额外的目录'));
    await fill(page, view, '额外的目录', '/data/shared', { enter: true });
    await page.waitForTimeout(1200);
    check('添加的规则有「移除允许的 Bash(npm run test:*)」', await has(page, (n) => n.label === '移除允许的 Bash(npm run test:*)'));
    check('添加的目录有「移除目录 /data/shared」', await has(page, (n) => n.label === '移除目录 /data/shared'));
    const rule = await reveal(page, view, input('规则'));
    const directory = await find(page, input('额外的目录'));
    check(`「规则」与「额外的目录」两个输入框左缘对齐（${Math.round(rule.left)}、${Math.round(directory.left)}）`, Math.abs(rule.left - directory.left) < 1.5);
    await shoot('5-permissions');
    await back(page, view);

    await click(page, view, '环境变量');
    await waitText(page, '尚无其他环境变量', { timeout: 15000 });
    check('空的时候写「尚无其他环境变量」', true);
    for (const [name, value] of [['TAP_PREVIEW_A', 'one'], ['TAP_PREVIEW_B', 'two']]) {
      await fill(page, view, '新的环境变量名称', name);
      await fill(page, view, '新的环境变量的值', value);
      await click(page, view, '添加', { exact: true });
      await find(page, input(`${name} 的值`), { timeout: 15000 });
      await page.waitForTimeout(800);
    }
    // 网页版的 input 元素比输入框外框各大一圈，量两个名称输入框上缘的距离（两边多出来的抵消）。
    const names = (await nodes(page)).filter(input('环境变量的名称'));
    check(`两个变量各一个名称输入框（${names.length}）`, names.length === 2);
    const pitch = names[1].top - names[0].top;
    if (view.mobile) {
      // 名称 40 + 6 + 值 40 + 接缝上下各 10、线 1。
      check(`手机上一个变量两行、之间一条接缝（两个名称相距 ${pitch.toFixed(1)}，应为 107）`, Math.abs(pitch - 107) < 1);
    } else {
      // 一列的高等于输入框的 34：输入框比选单高时（字的行高把框撑高）这里会多出 1 点多。
      check(`电脑上一列一个（两个名称相距 ${pitch.toFixed(1)}，应为 34 + 6）`, Math.abs(pitch - 40) < 1);
    }
    check('「批量粘贴」按钮', await has(page, (n) => n.label === '批量粘贴'));
    await shoot('6-env');
    // 收尾：移除刚添加的两个变量（测试后端的资料目录是暂时的，仍还原成原样）。
    for (const name of ['TAP_PREVIEW_A', 'TAP_PREVIEW_B']) {
      await click(page, view, `移除 ${name}`, { exact: true });
      await page.waitForTimeout(1000);
    }
    await waitText(page, '尚无其他环境变量', { timeout: 15000 });
  });
});
