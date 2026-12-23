#!/usr/bin/env node
// 设置里改了就存的编辑页（电脑 1280×860／手机 390×844 × 浅色／深色）：
// 1. Claude Code → 多组配置 → 新增配置：是设置里的下一层（不是对话框），没有「保存」「取消」；填写名称按回车即创建，
//    API 地址按回车即保存，「撤销」换回上一份；最后一张卡的「使用此配置」返回多组配置页并切换；删除在原位确认。
// 2. Codex → 供应者：尚无自定义供应者时的说明；新增供应者是下一层，创建后逐项保存，最下面是「删除供应者」；
//    清单里「设为当前」后标「当前使用」；「⋯」里的「删除供应者」在菜单内确认。
// 3. Claude Code → 程序：不是绝对路径时写「请输入绝对路径」、不保存；填写绝对路径按回车即保存，可撤销。
// 测试后端在各个画面之间共用：每个画面做完都把新增的配置、供应者与路径还原。
// 用法：node scripts/preview/settings-edit-pages.mjs --server <tap-code-server> --app app/build/web --out <目录>
import path from 'node:path';

import { click, fill, find, nodes, openSettings, run, waitText } from './kit.mjs';

async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

/// 读出某个输入框现在的值（kit 的 nodes 不带值）。
async function valueOf(page, label) {
  return page.evaluate(
    (want) =>
      [...document.querySelectorAll('input, textarea')].find(
        (el) => el.getAttribute('aria-label') === want,
      )?.value ?? null,
    label,
  );
}

/// 卷到面板里看得见：kit 的 reveal 只确认在整个视窗内，电脑上面板下缘（视窗高度减约 90）之外会点到遮罩、关掉设置。
/// 滚轮放在页面左侧的边距上（卡片之外），不经过输入框与选单；每次记下位置，卷不动时报告经过。
async function revealIn(page, view, label, { steps = 24 } = {}) {
  const limit = view.mobile ? view.height - 8 : view.height - 110;
  const back = (await nodes(page)).find((n) => n.label === '返回上一层');
  const x = view.mobile ? 10 : back ? back.left + 2 : view.width / 2;
  const seen = [];
  for (let i = 0; i <= steps; i++) {
    const node = (await nodes(page)).find(
      typeof label === 'function' ? label : (n) => n.label === label,
    );
    seen.push(node ? Math.round(node.top) : '无');
    if (node && node.top >= 0 && node.bottom <= limit) return node;
    if (i === steps) break;
    await page.mouse.move(x, view.height * 0.55);
    // 手机的画面里同样的滚轮只卷动四分之一，步子放大。
    const step = view.mobile ? 960 : 240;
    await page.mouse.wheel(0, node && node.top < 0 ? -step : step);
    await page.waitForTimeout(250);
  }
  throw new Error(
    `卷动 ${steps} 次后「${String(label)}」仍不在面板内；每次的位置：${seen.join(' → ')}`,
  );
}

async function tap(page, view, label) {
  const node = await revealIn(page, view, label);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
}

/// 等某个读屏节点出现（`gone` 时等它消失），最多等 `timeout` 毫秒；返回最后是否符合。
async function waitNode(page, predicate, { gone = false, timeout = 15000 } = {}) {
  const until = Date.now() + timeout;
  for (;;) {
    const present = await has(page, predicate);
    if (present !== gone) return true;
    if (Date.now() > until) return false;
    await page.waitForTimeout(400);
  }
}

async function claudeAgent(backend) {
  const info = await backend.api('GET', '/info');
  return info.agents.find((agent) => agent.id === 'claude');
}

async function profiles(backend) {
  return ((await claudeAgent(backend))?.profiles ?? []).map((item) => item.name);
}

/// 新会话默认使用的那一组的名称。
async function defaultName(backend) {
  const agent = await claudeAgent(backend);
  return (agent?.profiles ?? []).find((item) => item.id === agent?.defaultProfile)?.name ?? null;
}

await run(async ({ backend, eachView }) => {
  const fakeClaude = path.join(backend.dirs.bin, 'claude');
  await eachView(async ({ page, view, shoot, check }) => {
    // ---------------------------------------------------------------- 多组配置
    await openSettings(page, view, 'Agent');
    await click(page, view, 'Claude Code 的设置');
    await waitText(page, '运行与维护', { timeout: 20000 });
    await click(page, view, (n) => n.label.startsWith('打开多组配置，当前使用'));
    await find(page, '新增配置', { timeout: 15000 });
    await page.waitForTimeout(500);
    await click(page, view, '新增配置');
    await waitText(page, '填写名称后即创建此配置，之后的更改自动保存。', { timeout: 15000 });
    await page.waitForTimeout(600);
    check('新增配置：名称下方写明填写名称后即创建', true);
    check(
      '没有「保存」「取消」按钮',
      !(await has(page, (n) => n.role === 'button' && (n.label === '保存' || n.label === '取消'))),
    );
    check('页头写「更改自动保存」', await has(page, (n) => n.label.includes('更改自动保存')));
    if (!view.mobile)
      check('电脑上路径一列写到「多组配置」', await has(page, (n) => n.label.includes('多组配置')));
    await shoot('1-profile-new');

    await fill(page, view, '名称', '预览配置', { enter: true });
    await waitText(page, '已保存', { timeout: 15000 });
    await page.waitForTimeout(400);
    check('按回车即创建：多组配置里有「预览配置」', (await profiles(backend)).includes('预览配置'));
    check(
      '创建后名称下方的说明收起',
      !(await has(page, (n) => n.label === '填写名称后即创建此配置，之后的更改自动保存。')),
    );
    await fill(page, view, 'API 地址', 'https://relay.example.com', { enter: true });
    await page.waitForTimeout(1200);
    check('API 地址按回车即保存，可以撤销', await has(page, (n) => n.label === '撤销'));
    await shoot('2-profile-saved');
    await click(page, view, '撤销', { exact: true });
    await page.waitForTimeout(1500);
    check(
      `撤销：API 地址换回空的（现在是「${await valueOf(page, 'API 地址')}」）`,
      (await valueOf(page, 'API 地址')) === '',
    );

    await revealIn(page, view, '删除');
    await page.waitForTimeout(400);
    check('最后一张卡有「使用此配置」与「删除」', await has(page, (n) => n.label === '使用此配置'));
    await shoot('3-profile-end');
    await tap(page, view, '使用此配置');
    // 切换的提示放在读屏的即时区域里，读屏标签里没有那一句，改为确认回到多组配置页、提示可以收起、后端已换成这一组。
    await find(page, '新增配置', { timeout: 15000 });
    await find(page, '收起', { timeout: 15000 });
    await page.waitForTimeout(800);
    check(
      `「使用此配置」返回多组配置页并切换（现在是「${await defaultName(backend)}」）`,
      (await defaultName(backend)) === '预览配置',
    );
    await shoot('4-profiles-switched');

    // 还原：换回「默认」，删除刚才新增的那一组（删除在原位确认，确认键 0.6 秒后才按得下）。
    await click(page, view, (n) => n.label.startsWith('使用配置「默认」'));
    await page.waitForTimeout(1200);
    await click(page, view, '编辑配置「预览配置」', { exact: true });
    await find(page, '名称', { timeout: 15000 });
    await tap(page, view, '删除');
    await waitText(page, '删除「预览配置」？使用此配置的会话在恢复或重新连接时将改用默认配置。', {
      timeout: 10000,
    });
    await page.waitForTimeout(800);
    await shoot('5-profile-delete');
    await tap(page, view, '删除');
    await find(page, '新增配置', { timeout: 15000 });
    await page.waitForTimeout(800);
    check('删除后返回多组配置页、那一组已删除', !(await profiles(backend)).includes('预览配置'));

    // ---------------------------------------------------------------- 程序路径
    await click(page, view, '返回Claude Code', { exact: true });
    await waitText(page, '运行与维护', { timeout: 15000 });
    await tap(page, view, (n) => n.role === 'button' && n.label.startsWith('程序'));
    await click(page, view, (n) => /^(更改|指定) Claude Code 的程序路径$/.test(n.label));
    await fill(page, view, 'Claude Code 的程序路径', 'bin/claude', { enter: true });
    await waitText(page, '请输入绝对路径', { timeout: 10000 });
    check('不是绝对路径：写「请输入绝对路径」，不保存', true);
    await fill(page, view, 'Claude Code 的程序路径', fakeClaude, { enter: true });
    // 下面的说明也有「手动指定」四个字，只认那个标记本身。
    const saved = await waitNode(page, (n) => n.label === '手动指定');
    await page.waitForTimeout(600);
    check(
      '绝对路径按回车即保存（标「手动指定」，后端也已改为此路径）',
      saved && (await claudeAgent(backend))?.custom === fakeClaude,
    );
    check(
      '没有「保存」按钮，只有「完成」',
      !(await has(page, (n) => n.label === '保存')) && (await has(page, (n) => n.label === '完成')),
    );
    await shoot('6-program-path');
    await click(page, view, '撤销', { exact: true });
    const undone = await waitNode(page, (n) => n.label === '手动指定', { gone: true });
    check(
      '撤销：改回自动查找（「手动指定」标记消失、后端已改回）',
      undone && (await claudeAgent(backend))?.custom == null,
    );
    await click(page, view, '完成', { exact: true });
    await page.waitForTimeout(400);

    // ---------------------------------------------------------------- Codex 供应者
    // 关闭设置再从头打开（openSettings 从主画面开始）。
    // 电脑上再打开时停在上次的分类，页面标题也是「Agent」，只点分类栏的那一个按钮。
    await click(page, view, '关闭', { exact: true });
    await page.waitForTimeout(800);
    await openSettings(page, view);
    await click(page, view, 'Agent', { role: 'button' });
    await page.waitForTimeout(600);
    await click(page, view, 'Codex 的设置');
    await find(page, '供应者', { timeout: 20000 });
    await click(page, view, (n) => n.label.startsWith('供应者'));
    await waitText(page, '尚未添加自定义供应者', { timeout: 15000 });
    check('尚无自定义供应者时写「尚未添加自定义供应者」', true);
    await click(page, view, '新增供应者', { exact: true });
    await fill(page, view, '标识名称', 'relay');
    await click(page, view, '创建供应者', { exact: true });
    await find(page, 'API 地址', { timeout: 15000 });
    await fill(page, view, '显示名称', '预览中转', { enter: true });
    await page.waitForTimeout(1000);
    await fill(page, view, 'API 地址', 'https://relay.example.com/v1', { enter: true });
    await page.waitForTimeout(1200);
    check('新增供应者是下一层，创建后逐项保存', await has(page, (n) => n.label === '撤销'));
    check('编辑页最下面有「删除供应者」', await has(page, (n) => n.label === '删除供应者'));
    await shoot('7-provider-edit');
    await click(page, view, '返回供应者', { exact: true });
    await find(page, '编辑供应者 relay', { timeout: 15000 });
    await page.waitForTimeout(600);
    await click(page, view, '设为当前', { exact: true });
    await waitText(page, '当前使用', { timeout: 15000 });
    await page.waitForTimeout(600);
    check('「设为当前」后标「当前使用」', !(await has(page, (n) => n.label === '设为当前')));
    await shoot('8-provider-list');
    // 还原：换回「不设」，再从「⋯」删除。
    await click(
      page,
      view,
      (n) => n.role === 'button' && n.label.startsWith('供应者') && n.label.includes('预览中转'),
    );
    await click(page, view, '不设（OpenAI 官方）', { exact: true });
    await page.waitForTimeout(1200);
    await click(page, view, '供应者 relay 的更多操作', { exact: true });
    await click(page, view, '删除供应者', { exact: true });
    await waitText(page, '删除供应者「预览中转」？', { timeout: 10000 });
    await page.waitForTimeout(800);
    await shoot('9-provider-menu-delete');
    await click(page, view, '删除', { exact: true });
    await waitText(page, '尚未添加自定义供应者', { timeout: 15000 });
    check('「⋯」里确认删除后清单为空', true);
  });
});
