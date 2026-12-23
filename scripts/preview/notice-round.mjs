#!/usr/bin/env node
// 验收一轮做完之后才到的背景通知（app/lib/logic/transcript.dart 的 _startsTurn）：假的 Claude Code 先回复一次、结束这一轮，
// 几秒后收到背景命令的通知、接着做一步再回复一次。正在看第一次回复时通知到达，第一次回复仍留在外面，不被收进「工作了 X」；
// 通知那一列也露在外面，两轮的过程各自收起。
// 加 --later：第一次回复之后先问别的、那一轮也做完，结束通知才到（app/lib/logic/away.dart 的 backgroundEnds）：
// 第一轮的成果卡照样由「测试没有跑完」改写「测试通过」。
// 用法：node scripts/preview/notice-round.mjs --server <tap-code-server> --app <网页版> --out <目录> [--later]
import { run, until, waitText, screenText, normalize, nodes, fill, click } from './kit.mjs';

const FIRST = '第一次回复：测试已在背景运行，完成后会收到通知。';
const SECOND = '第二次回复：背景测试已全部通过。';
const NOTICE = 'Background command "在背景运行测试" completed (exit code 0)';
const later = process.argv.includes('--later');

await run(async ({ backend, report, eachView }) => {
  // 每个画面各开一个会话：先排入消息、等假的 Claude Code 收到，再带着会话网址打开页面。
  const open = async (view) => {
    const session = await backend.startSession({ agent: 'claude' });
    const prompt = `背景通知 ${later ? 45 : 30}（${view.id}）`;
    await backend.api('POST', `/sessions/${session.id}/queue`, { text: prompt });
    await until(
      '假的 Claude Code 收到消息',
      async () => backend.cliLog().some((item) => item.text.includes(prompt)),
      20000,
    );
    return { hash: `#/s/${session.id}` };
  };
  await eachView(
    async ({ page, view, shoot, check }) => {
      await waitText(page, FIRST, { timeout: 20000 });
      check('第一次回复出现', true);
      // 第一轮在背景启动测试、结束时还没有结果：成果卡写「测试没有跑完」。
      check(
        '通知到达前，第一轮的成果写测试没有跑完',
        (await screenText(page)).includes('测试没有跑完'),
      );
      await shoot('1-first-reply');
      if (later) {
        const other = `另一个问题（${view.id}）`;
        // 页面已拿着输入权：在输入卡打字、点击「发送」（手机上 Enter 是换行）。
        // 手机上输入框照占位文字找（「会话输入」那一层点不进输入框）。
        await fill(page, view, view.id.startsWith('phone') ? '下一步要做什么' : '会话输入', other);
        await click(
          page,
          view,
          (node) => node.role === 'button' && normalize(node.label) === '发送',
        );
        await waitText(page, `已处理：${other}`, { timeout: 30000 });
        await page.waitForTimeout(800);
        const text = await screenText(page);
        check(
          '问了别的、通知尚未到达：第一轮仍写测试没有跑完',
          text.includes('测试没有跑完') && !text.includes(normalize(SECOND)),
        );
        await shoot('2-other-prompt');
      }
      await waitText(page, SECOND, { timeout: 60000 });
      await page.waitForTimeout(800);
      const text = await screenText(page);
      check('通知到达、CLI 再回复之后，第一次回复仍留在外面', text.includes(normalize(FIRST)));
      check('通知那一列露在外面', text.includes(normalize(NOTICE)));
      check(
        '结束通知到达后，第一轮的成果改写测试通过',
        text.includes('测试通过') && !text.includes('测试没有跑完'),
      );
      if (!later) {
        // 收起的过程是一颗按钮（「Opus 5.5 工作了 2s」）；只数按钮，外层节点的文字含有里面所有的字。
        const folds = (await nodes(page)).filter(
          (node) => node.role === 'button' && /工作了 \d/.test(normalize(node.label)),
        ).length;
        check(`两轮的过程各自收起（「工作了」${folds} 列）`, folds === 2, text.slice(0, 1500));
      }
      await shoot(later ? '3-after-notice' : '2-after-notice');
    },
    { open },
  );
});
