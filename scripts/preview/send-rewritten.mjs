#!/usr/bin/env node
// 验收 CLI 改写了送进去的文字之后，「已发送」的暂时气泡照样收起（app/lib/logic/steer.dart 的 landedItem、
// server/src/message_origin.rs 的 observe）：假的 Claude Code 照 2.1.347 删掉看不见的字元再写进记录，
// 输入卡送出一则夹着零宽空格的消息、并让它一直工作；对话里只出现一次，没有留下「已发送」的气泡，
// 记录里那一则带着送出记录的 ID。
// 用法：node scripts/preview/send-rewritten.mjs --server <tap-code-server> --app <网页版> --out <目录> [--views …]
import { run, until, waitText, screenText, normalize, nodes, fill, click } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  const sessions = new Map();
  const open = async (view) => {
    const session = await backend.startSession({ agent: 'claude' });
    sessions.set(view.id, session.id);
    return { hash: `#/s/${session.id}` };
  };
  await eachView(
    async ({ page, view, shoot, check }) => {
      const visible = `请一直工作，看完这段说明再回复（${view.id}）`;
      // 开头与中间夹着零宽空格、词连接符与 BOM：假的 Claude Code 写进记录时删掉。
      const sent = `\u200B请一直工作，\u2060看完这段说明\uFEFF再回复（${view.id}）`;
      await waitText(page, 'Claude Code ready', { timeout: 20000 }).catch(() => {});
      await fill(page, view, view.id.startsWith('phone') ? '下一步要做什么' : '会话输入', sent);
      await click(page, view, (node) => node.role === 'button' && normalize(node.label) === '发送');
      await until(
        '假的 Claude Code 收到消息',
        async () => backend.cliLog().some((item) => item.text.includes('看完这段说明')),
        20000,
      );
      await waitText(page, visible, { timeout: 20000 });
      // CLI 一直在工作：没认出来的话「已发送」会一直留着；给页面 8 秒收起。
      let text = '';
      await until(
        '「已发送」的气泡收起',
        async () => {
          text = await screenText(page);
          return !text.includes('已发送');
        },
        8000,
      ).catch(() => {});
      // 只数对话里的气泡：分页标题、侧栏与页首的标题也是这段字，读屏节点还会层层重复。
      const bubbles = (await nodes(page)).filter(
        (node) =>
          node.leaf &&
          normalize(node.label) === normalize(visible) &&
          !['button', 'tab', 'link', 'heading'].includes(node.role) &&
          node.top > 60,
      );
      check(
        '对话里这则消息只出现一次',
        bubbles.length === 1,
        bubbles
          .map((node) => `${node.role}@${Math.round(node.left)},${Math.round(node.top)}`)
          .join(' '),
      );
      check('没有留下「已发送」的气泡', !text.includes('已发送'), text.slice(-600));
      // 执行内核在背景比对送出记录与对话记录，认出之后那一则带着 origin.id。
      const id = sessions.get(view.id);
      let mine = null;
      await until(
        '记录里那一则带着送出记录的 ID',
        async () => {
          const transcript = await backend.api('GET', `/sessions/${id}/transcript`);
          mine = (transcript?.events ?? []).find(
            (event) => event.kind === 'user' && String(event.text ?? '').includes('看完这段说明'),
          );
          return typeof mine?.origin?.id === 'string';
        },
        15000,
      ).catch(() => {});
      check(
        '记录里那一则带着送出记录的 ID',
        typeof mine?.origin?.id === 'string',
        JSON.stringify(mine ?? null).slice(0, 300),
      );
      await shoot('sent-once');
    },
    { open },
  );
});
