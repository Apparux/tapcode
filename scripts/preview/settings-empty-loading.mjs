#!/usr/bin/env node
// 设置里读取中与空列表的写法（电脑 1280×860／手机 390×844 × 浅色／深色）。
// 1. 搜索不到设置项：柔和内框写「未找到匹配的设置项」与「请尝试其他关键词。」。
// 2. 插件 → 语言转换读取较慢时：先显示等高的灰条（读屏「正在读取…」），读好后原地换成内容；个人词库为空时写「尚未添加词语」与操作指引。
// 3. Agent → Codex → 供应者：「尚未添加自定义供应者」与「点击下方的「新增供应者」添加。」。
// 4. Agent → Claude Code → 权限：空的规则组写「尚无规则」。
// 测试后端在各个画面之间共用：每个画面打开前经接口启用语言转换并清空它的设置。插件取自仓库的 plugins/（kit 会滤掉外层的
// TAP_CODE*，所以经 run 的 env 指定）。
// 用法：node scripts/preview/settings-empty-loading.mjs --server <tap-code-server> --app app/build/web --out <目录>
import path from 'node:path';
import { REPO, click, fill, find, nodes, openSettings, run } from './kit.mjs';

async function has(page, predicate) {
  return (await nodes(page)).some(predicate);
}

/// 等某个读屏节点出现（`gone` 时等它消失），最多等 `timeout` 毫秒；返回最后是否符合。
async function waitNode(page, predicate, { gone = false, timeout = 15000 } = {}) {
  const until = Date.now() + timeout;
  for (;;) {
    if ((await has(page, predicate)) !== gone) return true;
    if (Date.now() > until) return false;
    await page.waitForTimeout(300);
  }
}

/// 卷到面板里看得见：电脑上面板下缘（视窗高度减约 90）之外是遮罩，滚轮放在路径一列的左缘；手机上滚轮只卷约四分之一，
/// 步子放大。`press` 时点它。
async function reveal(page, view, predicate, { press = false, steps = 24 } = {}) {
  const limit = view.mobile ? view.height - 8 : view.height - 110;
  const back = (await nodes(page)).find((n) => n.label === '返回上一层');
  const x = view.mobile ? 10 : back ? back.left + 2 : view.width / 2;
  const seen = [];
  for (let i = 0; i <= steps; i++) {
    const node = (await nodes(page)).find(predicate);
    seen.push(node ? Math.round(node.top) : '无');
    if (node && node.top >= 0 && node.bottom <= limit) {
      if (press) {
        await page.mouse.click(node.x, node.y);
        await page.waitForTimeout(350);
      }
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

const tap = (page, view, predicate) => reveal(page, view, predicate, { press: true });
const button = (label) => (n) =>
  n.role === 'button' && (n.label === label || n.label.startsWith(`${label}，`));

/// 关闭设置再从主画面打开，进入「Agent」里某个 CLI 的设置。
async function openAgent(page, view, name) {
  await click(page, view, '关闭', { role: 'button', exact: true });
  await page.waitForTimeout(600);
  await openSettings(page, view);
  await tap(page, view, button('Agent'));
  await page.waitForTimeout(600);
  await click(page, view, `${name} 的设置`);
  await page.waitForTimeout(800);
}

await run(
  async ({ backend, eachView }) => {
    const reset = async () => {
      await backend.api('PATCH', '/plugins/lang-convert', { enabled: true });
      await backend.api('PUT', '/plugins/lang-convert/settings', { settings: {} });
      return {};
    };
    await eachView(
      async ({ page, view, shoot, check }) => {
        // 插件设置的读取延后 8 秒，才看得到读取中的灰条（设置首页的摘要也会先去读）。
        let slow = true;
        await page.route(/\/plugins\/lang-convert\/settings$/, async (route) => {
          if (slow && route.request().method() === 'GET') await page.waitForTimeout(8000);
          await route.continue().catch(() => {});
        });

        // ---------------------------------------------------------------- 搜索不到
        await openSettings(page, view);
        // 输入不会命中任何设置项的字。
        await fill(page, view, '搜索设置', '囧');
        await page.waitForTimeout(600);
        check(
          '搜索不到时写「未找到匹配的设置项」与指引',
          await waitNode(
            page,
            (n) => n.label.includes('未找到匹配的设置项') && n.label.includes('请尝试其他关键词'),
          ),
        );
        check(
          '不再写「没有匹配的设置项」',
          !(await has(page, (n) => n.label.includes('没有匹配'))),
        );
        await shoot('1-search-empty');
        await fill(page, view, '搜索设置', '');
        await page.waitForTimeout(600);

        // ---------------------------------------------------------------- 读取中
        await tap(page, view, button('插件'));
        await page.waitForTimeout(600);
        await tap(page, view, (n) => n.role === 'button' && n.label.startsWith('语言转换'));
        const loading = await waitNode(page, (n) => n.label === '正在读取…', { timeout: 5000 });
        check('读取较慢时显示灰条（读屏「正在读取…」）', loading);
        check('读取中不写「转换语言」等内容', !(await has(page, (n) => n.label === '转换语言')));
        await page.waitForTimeout(300);
        await shoot('2-plugin-loading');
        slow = false;
        // 电脑上侧栏分类的读屏节点里也有「转换语言」的摘要：等灰条消失，再看内容里的「源语言」下拉选单。
        const done = await waitNode(page, (n) => n.label === '正在读取…', {
          gone: true,
          timeout: 20000,
        });
        const content = await waitNode(
          page,
          (n) => n.role === 'button' && n.label.startsWith('源语言'),
        );
        check('读好后原地换成内容，灰条消失', done && content, JSON.stringify({ done, content }));
        const empty = await reveal(page, view, (n) => n.label.includes('尚未添加词语'));
        check('个人词库为空时写「尚未添加词语」与操作指引', empty.label.includes('以后都这样转'));
        check('不再写「还没有词」', !(await has(page, (n) => n.label.includes('还没有词'))));
        await shoot('3-dict-empty');
        await page.unroute(/\/plugins\/lang-convert\/settings$/);

        // ---------------------------------------------------------------- Codex 供应者
        await openAgent(page, view, 'Codex');
        await find(page, '供应者', { timeout: 20000 });
        await tap(page, view, (n) => n.role === 'button' && n.label.startsWith('供应者'));
        check(
          '尚无供应者时写「尚未添加自定义供应者」与指引',
          await waitNode(
            page,
            (n) => n.label.includes('尚未添加自定义供应者') && n.label.includes('新增供应者'),
          ),
        );
        await shoot('4-providers-empty');

        // ---------------------------------------------------------------- Claude Code 权限
        await openAgent(page, view, 'Claude Code');
        await tap(page, view, (n) => n.role === 'button' && n.label.startsWith('权限'));
        check(
          '空的规则组写「尚无规则」',
          await waitNode(page, (n) => n.label.includes('尚无规则')),
        );
        check('不再写「还没有」「暂无」', !(await has(page, (n) => /还没有|暂无/.test(n.label))));
        await shoot('5-rules-empty');
      },
      { open: reset },
    );
  },
  { env: { TAP_CODE_PLUGINS_DIR: path.join(REPO, 'plugins') } },
);
