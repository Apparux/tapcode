#!/usr/bin/env node
// 電腦版頂欄「对话｜终端」切換條的預覽（示範內容皆為合成）：選中對話、選中終端，以及視窗 960 寬、開著多個標籤頁時的樣子。
// 只看電腦：手機與沒有外框的主題照舊是圖示。
import { click, find, nodes, normalize, openFresh, run, sleep, until } from './kit.mjs';

const TITLES = ['调整首页布局', '修复登录超时', '整理发布说明', '补充导出测试', '更新依赖版本', '优化图片加载', '检查夜间任务'];
const button = (label) => (node) => node.role === 'button' && normalize(node.label) === normalize(label);

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  const sessions = [];
  for (const text of TITLES) {
    const session = await backend.startSession({ agent: 'claude' });
    await backend.api('POST', `/sessions/${session.id}/queue`, { text });
    await until('假 Claude 已回覆', async () => (await backend.live(session.id))?.cli?.state === 'idle');
    sessions.push(session.id);
  }

  await eachView(async ({ page, view, shoot, check }) => {
    if (view.mobile) return;
    const at = async (label) => {
      const node = await find(page, button(label));
      return { left: node.left, right: node.right, top: node.top, bottom: node.bottom };
    };
    const same = (a, b) => ['left', 'right', 'top', 'bottom'].every((side) => Math.abs(a[side] - b[side]) < 0.5);
    // 頂欄右邊那一段。
    const strip = { x: view.width - 520, y: 0, width: 520, height: 92 };
    const pick = async (label) => {
      await click(page, view, button(label));
      // 移開滑鼠，不停在滑過的樣子；等底塊滑到定位。
      await page.mouse.move(view.width / 2, view.height / 2);
      await sleep(600);
    };

    for (const id of sessions) await openFresh(page, backend, view, `#/s/${id}`);
    await pick('对话');
    const before = [await at('对话'), await at('终端'), await at('更多操作')];
    await shoot('1-选中对话');
    const chat = await page.screenshot({ clip: strip });
    await pick('终端');
    const after = [await at('对话'), await at('终端'), await at('更多操作')];
    await shoot('2-选中终端');
    check('切换后两格与右侧按钮的位置不变', before.every((rect, i) => same(rect, after[i])), JSON.stringify([before, after]));
    check('切换后顶栏画面有变化', !chat.equals(await page.screenshot({ clip: strip })));

    // 窄視窗、標籤多：切換條不擠到標籤，也不擠到右邊的按鈕。
    await page.setViewportSize({ width: 960, height: view.height });
    await openFresh(page, backend, view, `#/s/${sessions[3]}`);
    await sleep(600);
    for (const label of ['终端', '对话']) {
      await pick(label);
      await shoot(`3-窄窗口-选中${label}`);
      const plus = await at('新建会话');
      const [left, right, more] = [await at('对话'), await at('终端'), await at('更多操作')];
      check(`960 宽：选中${label}时不与标签和右侧按钮重叠`, plus.right <= left.left && right.right <= more.left && more.right <= 960,
        `新建 ${plus.right}，切换条 ${left.left}–${right.right}，更多 ${more.left}`);
    }
    const names = (await nodes(page)).filter((n) => TITLES.includes(normalize(n.label)) && n.top < 46);
    check('960 宽：标签页仍列在左侧', names.length > 0, `${names.length} 个`);
  });
});
