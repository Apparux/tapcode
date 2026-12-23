#!/usr/bin/env node
// 设置里统一的控件（电脑 1280×860／手机 390×844 × 浅色／深色）：
// 1. Claude Code →「模型」：思考强度是共用的下拉选单（电脑 34、手机 40 高）；电脑上「总是思考」照字宽靠左，不撑满一栏。
// 2. 点击「思考强度」：选单列出各项；选「High」后状态是「已保存至 settings.json」并有「撤销」，撤销后回到「不设」。
// 3. 键盘（只看电脑）：从「模型」输入框按 Tab 移到「思考强度」，按 Enter 打开选单，Esc 收起。
// 4.「权限」：加入规则那一列的种类选单固定 96 宽，与输入框同高。
// 用法：node scripts/preview/settings-controls.mjs --server <tap-code-server> --app app/build/web --out <目录>
import { click, find, nodes, openSettings, reveal, run, waitText } from './kit.mjs';

async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

const effort = (node) => node.role === 'button' && node.label.startsWith('思考强度');

/// 保存状态那一行：旁边有「撤销」时，网页版把它的标签画在 flt-semantics-img 里（kit 的 nodes 不查这种），一并查。
async function statusText(page) {
  return page.evaluate(() =>
    [...document.querySelectorAll('flt-semantics-img[aria-label], flt-semantics[aria-label], flt-semantics')]
      .map((el) => el.getAttribute('aria-label') || (el.childElementCount === 0 ? el.textContent : '') || '')
      .filter((text) => /保存至/.test(text)),
  );
}

async function waitStatus(page, text, timeout = 15000) {
  const end = Date.now() + timeout;
  for (;;) {
    const list = await statusText(page);
    if (list.some((item) => item.includes(text))) return true;
    if (Date.now() > end) throw new Error(`保存状态不是「${text}」：${list.join('、') || '（没有）'}`);
    await page.waitForTimeout(200);
  }
}

await run(async ({ eachView }) => {
  await eachView(async ({ page, view, shoot, check }) => {
    const height = view.mobile ? 40 : 34;
    await openSettings(page, view, 'Agent');
    await click(page, view, 'Claude Code 的设置');
    await waitText(page, '运行与维护', { timeout: 20000 });
    await click(page, view, '模型');
    await find(page, '更改自动保存至 settings.json', { timeout: 15000 });
    await page.waitForTimeout(500);

    const select = await find(page, effort);
    check(`思考强度的下拉选单 ${height} 高（${select.bottom - select.top}）`, Math.abs(select.bottom - select.top - height) < 1.5);
    if (!view.mobile) {
      const off = await find(page, (node) => node.role === 'radio' && node.label === '关');
      const model = await find(page, (node) => node.role === 'input' && node.label === '模型');
      check(`电脑上「总是思考」照字宽靠左（右缘 ${Math.round(off.right)}，输入框右缘 ${Math.round(model.right)}）`, off.right < model.right - 120);
    }
    await shoot('1-model');

    await click(page, view, effort);
    await page.waitForTimeout(500);
    check('选单列出 Low、Medium、High', (await has(page, (n) => n.label === 'Low')) && (await has(page, (n) => n.label === 'High')));
    await shoot('2-menu');
    await click(page, view, 'High', { exact: true });
    await waitStatus(page, '已保存至 settings.json');
    check('选了 High：已保存并显示在选单上', (await find(page, effort)).label.includes('High'));
    check('已保存后有「撤销」', await has(page, (n) => n.label === '撤销'));
    await shoot('3-saved');
    await click(page, view, '撤销', { exact: true });
    await page.waitForTimeout(1200);
    check('撤销后回到「不设」', (await find(page, effort)).label.includes('不设'));

    if (!view.mobile) {
      const model = await find(page, (node) => node.role === 'input' && node.label === '模型');
      await page.mouse.click(model.x, model.y);
      await page.waitForTimeout(300);
      await page.keyboard.press('Tab');
      await page.waitForTimeout(300);
      await page.keyboard.press('Enter');
      await page.waitForTimeout(600);
      check('键盘：Tab 到思考强度、Enter 打开选单', await has(page, (n) => n.label === 'Medium'));
      await shoot('4-keyboard');
      await page.keyboard.press('Escape');
      await page.waitForTimeout(400);
    }

    await click(page, view, '返回Claude Code', { exact: true });
    await waitText(page, '运行与维护', { timeout: 15000 });
    await click(page, view, '权限');
    await waitText(page, '规则', { timeout: 15000 });
    const kind = await reveal(page, view, (node) => node.role === 'button' && node.label.startsWith('规则的种类'));
    await page.waitForTimeout(400);
    check(`规则的种类 96 宽、${height} 高（${Math.round(kind.right - kind.left)}×${Math.round(kind.bottom - kind.top)}）`,
      Math.abs(kind.right - kind.left - 96) < 1.5 && Math.abs(kind.bottom - kind.top - height) < 1.5);
    await shoot('5-permissions');
  });
});
