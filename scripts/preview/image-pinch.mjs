#!/usr/bin/env node
// 手機看圖的雙指縮放（示範圖片皆為合成），以瀏覽器真的觸控事件操作：
// 1. 每種指法都重新點開圖片，第一次捏合就要放大，倍數等於兩指距離的比例；放開後不關閉、不切頁。
// 2. 多圖畫廊縮回一倍後可以立即左右切頁。
// 只看手機：--views phone-light。以 --app 指向修改前的網頁版時，同一份檢查可作對照。
import { appendFileSync, existsSync, readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { click, find, nodes, normalize, openFresh, run, sleep, until } from './kit.mjs';

/// 一張合成的 PNG：[tint] 色的漸層上畫格線與圓，放大多少一眼看得出來。
function png(width, height, tint) {
  const raw = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) {
    const row = y * (width * 3 + 1);
    for (let x = 0; x < width; x++) {
      const ring = Math.abs(Math.hypot(x - width / 2, y - height / 2) - height / 4) < 5;
      const line = x % 90 < 3 || y % 90 < 3;
      for (let c = 0; c < 3; c++) {
        const base = tint[c] * (0.55 + (0.45 * x) / width);
        raw[row + 1 + x * 3 + c] = ring ? 255 : line ? Math.min(255, base + 60) : base;
      }
    }
  }
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(zlib.crc32(body), body.length + 4);
    return out;
  };
  const head = Buffer.alloc(13);
  head.writeUInt32BE(width, 0);
  head.writeUInt32BE(height, 4);
  head.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', head),
    chunk('IDAT', zlib.deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}
const image = (name, tint) => `![${name}](data:image/png;base64,${png(900, 600, tint).toString('base64')})`;

const CHATS = [
  { kind: '多图', open: '次页示意', pages: '第 2 张，共 3 张', text: [image('首页示意', [60, 90, 170]), image('次页示意', [40, 130, 110]), image('末页示意', [160, 90, 60])] },
  { kind: '单张', open: '布局示意', text: [image('布局示意', [60, 90, 170])] },
];

/// 指法：第一指從 [lead] 滑到起點（可省），等 [gap] 毫秒後第二指落下，兩指再各自走到終點。座標以畫面中心為原點。
const WAYS = [
  { name: '对称张开', from: [[-40, 0], [40, 0]], to: [[-90, 0], [90, 0]] },
  { name: '只有一指移动', from: [[-70, 0], [10, 0]], to: [[-70, 0], [90, 0]] },
  { name: '先后落下并斜向张开', gap: 150, from: [[-30, 30], [30, -30]], to: [[-75, 75], [75, -75]] },
  { name: '第一指先横滑再落下第二指', lead: [40, 0], gap: 30, from: [[-20, 0], [60, 0]], to: [[-80, 0], [80, 0]] },
  { name: '第一指先下滑再落下第二指', lead: [-40, -50], gap: 30, from: [[-40, 10], [40, 10]], to: [[-80, 10], [80, 10]] },
];

/// 在假 Claude 的對話紀錄尾端接上一則回覆；還沒有回覆的紀錄時傳回 false。
function append(claudeDir, agentSessionId, cwd, text) {
  const projects = path.join(claudeDir, 'projects');
  const file = readdirSync(projects)
    .map((name) => path.join(projects, name, `${agentSessionId}.jsonl`))
    .find((name) => existsSync(name));
  if (!file || !readFileSync(file, 'utf8').includes('turn_duration')) return false;
  const line = {
    parentUuid: null,
    isSidechain: false,
    cwd,
    sessionId: agentSessionId,
    uuid: `demo-${agentSessionId}`,
    timestamp: new Date().toISOString(),
    type: 'assistant',
    message: { role: 'assistant', model: 'claude-opus-5-5', id: 'demo', stop_reason: 'end_turn', content: [{ type: 'text', text }] },
  };
  appendFileSync(file, `${JSON.stringify(line)}\n`);
  return true;
}

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  // 逐一開啟：同一個目錄同時開好幾個時，後端可能把會話對到別人的紀錄。
  for (const chat of CHATS) {
    const session = await backend.startSession({ agent: 'claude' });
    await backend.api('POST', `/sessions/${session.id}/queue`, { text: '列出示意图' });
    await until('假 Claude 已回覆並寫出對話紀錄', async () => {
      const row = await backend.live(session.id);
      if (row?.cli?.state !== 'idle' || !row.agentSessionId) return false;
      return append(backend.dirs.claude, row.agentSessionId, backend.dirs.project, `示意图如下。\n\n${chat.text.join('\n\n')}\n\n以上是全部图片。`);
    });
    chat.session = session.id;
  }

  await eachView(async ({ page, view, shoot, check }) => {
    if (!view.mobile) return;
    const cdp = await page.context().newCDPSession(page);
    const center = [view.width / 2, view.height / 2];
    const touch = (type, points) =>
      cdp.send('Input.dispatchTouchEvent', {
        type,
        touchPoints: points.map(([x, y], id) => ({ x: Math.round(center[0] + x), y: Math.round(center[1] + y), id })),
      });
    /// 每根手指從起點走到終點，分十步。
    const move = async (from, to) => {
      for (let i = 1; i <= 10; i++) {
        await touch('touchMove', from.map(([x, y], n) => [x + ((to[n][0] - x) * i) / 10, y + ((to[n][1] - y) * i) / 10]));
        await sleep(16);
      }
    };
    const pinch = async ({ lead, gap = 0, from, to }) => {
      if (gap || lead) {
        await touch('touchStart', [lead ?? from[0]]);
        if (lead) await move([lead], [from[0]]);
        await sleep(gap);
        await touch('touchStart', from);
      } else {
        await touch('touchStart', from);
      }
      await move(from, to);
      await sleep(80);
      await touch('touchEnd', []);
      await sleep(500);
    };
    const has = async (label) => (await nodes(page)).some((n) => normalize(n.label).startsWith(normalize(label)));
    /// 底部的倍數；沒放大時是 100。
    const percent = async () => {
      for (const node of await nodes(page)) {
        const match = /已放大到 (\d+)%/.exec(node.label);
        if (match) return Number(match[1]);
      }
      return 100;
    };
    const distance = ([a, b]) => Math.hypot(b[0] - a[0], b[1] - a[1]);

    for (const chat of CHATS) {
      await openFresh(page, backend, view, `#/s/${chat.session}`);
      for (const [index, way] of WAYS.entries()) {
        await click(page, view, chat.open, { role: 'button' });
        await find(page, '关闭', { role: 'button', exact: true });
        await sleep(500);
        if (index === 0) await shoot(`${chat.kind}-1-点开`);
        await pinch(way);
        const want = Math.round((distance(way.to) / distance(way.from)) * 100);
        const got = await percent();
        if (index === 0) await shoot(`${chat.kind}-2-第一次捏合后`);
        check(`${chat.kind}：${way.name}，第一次捏合即放大`, Math.abs(got - want) <= 3, `${got}%，应为 ${want}%`);
        const stay = (await has('关闭')) && (!chat.pages || (await has(chat.pages)));
        check(`${chat.kind}：${way.name}，松开后不关闭、不切页`, stay);
        if (chat.pages && index === 0) {
          await pinch({ from: way.to, to: [[-20, 0], [20, 0]] });
          check(`${chat.kind}：可以缩回整张`, (await percent()) === 100);
          await touch('touchStart', [[120, 0]]);
          await move([[120, 0]], [[-140, 0]]);
          await touch('touchEnd', []);
          await sleep(700);
          check(`${chat.kind}：缩回整张后可以立即切页`, await has('第 3 张，共 3 张'));
          await shoot(`${chat.kind}-3-切到下一张`);
        }
        if (await has('关闭')) await click(page, view, '关闭', { role: 'button', exact: true });
        await sleep(400);
      }
    }
    await cdp.detach();
  });
});
