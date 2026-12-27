#!/usr/bin/env node
// 左側欄「团队协作」的成員列（聊天清單樣式）與成員固定顏色，接真的測試後端與假的 CLI。
// 一個團隊裡同時有：工作中、在等你、有未讀、目前開啟、空閒與尚未啟動的成員，逐一核對各列寫的內容，再看面板的概覽、
// 成員與上方的成員小膠囊。
// 用法見 README.md：node scripts/preview/team-member-list.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import {
  click,
  ensureSidebarOpen,
  nodes,
  openTeamPage,
  run,
  sleep,
  until,
  waitText,
} from './kit.mjs';

const TEAM = '官网改版组';

await run(async ({ backend, eachView }) => {
  const { teamId, leaderId, team } = await backend.createTeam({
    name: TEAM,
    members: ['前端主力', '后端开发', '测试工程师', '界面设计', '文档编辑', '数据分析'],
  });
  const { live } = backend;
  const wake = async (name) => {
    const seat = team.members.find((member) => member.displayName === name);
    const woke = await backend.api(
      'POST',
      `/teams/${teamId}/members/${encodeURIComponent(seat.sessionId)}/wake`,
      {},
    );
    const id = woke.sessionId ?? seat.sessionId;
    await until(`${name} 空閒`, async () => (await live(id))?.cli?.state === 'idle', 60000);
    return id;
  };
  const say = (id, text) => backend.api('POST', `/sessions/${id}/queue`, { text });
  const idle = async (id) => {
    // 剛送出的那一刻仍是空閒，等它開始這一輪再看。
    await sleep(1500);
    await until('做完這一輪', async () => (await live(id))?.cli?.state === 'idle', 30000);
  };

  const ids = {};
  for (const name of ['前端主力', '后端开发', '测试工程师', '界面设计', '文档编辑'])
    ids[name] = await wake(name);
  await say(leaderId, '核对首页截图');
  await say(ids['测试工程师'], '回归首页');
  await say(ids['前端主力'], '一直工作');
  await say(ids['后端开发'], '等你');
  await until('後端開發在等你', async () => (await live(ids['后端开发']))?.approval, 30000);
  await idle(ids['测试工程师']);
  // 最後才讓「界面设计」回覆：登入後會先開最近活動的會話，開到別的成員時那一列就變成已讀。
  await say(ids['界面设计'], '调整配色与间距');
  await idle(ids['界面设计']);

  await eachView(
    async ({ page, view, shoot, check }) => {
      for (const name of ['界面设计', '文档编辑'])
        await backend.api('POST', `/sessions/${ids[name]}/seen`);
      await backend.api('DELETE', `/sessions/${ids['测试工程师']}/seen`);
      await ensureSidebarOpen(page, view);
      await waitText(page, '待你处理').catch(() => {});
      await page.waitForTimeout(1200);

      const list = await nodes(page);
      const row = (name) => {
        const found = list.find((node) => new RegExp(`^${name}，`).test(node.label ?? ''));
        return [found?.label, found?.description].filter(Boolean).join(' | ');
      };
      const expectRow = (name, pattern) =>
        check(`「${name}」的读屏内容`, pattern.test(row(name)), row(name) || '找不到这一行');
      expectRow('前端主力', /工作中.*sleep 3600/s);
      expectRow('后端开发', /等你批准.*待你处理：.*scripts\/release\.sh/s);
      expectRow('测试工程师', /最近会话.*有新回复/s);
      expectRow('界面设计', /最近会话(?!.*有新回复)/s);
      check(
        '空闲成员只有一行，不念第二行',
        /^文档编辑，/.test(row('文档编辑')) && !/最近会话/.test(row('文档编辑')),
        row('文档编辑'),
      );
      const seats = list.filter((node) =>
        /^(统筹|前端主力|后端开发|测试工程师|界面设计|文档编辑)，/.test(node.label ?? ''),
      );
      check(
        '统筹排在最前',
        seats.length === 6 && [...seats].sort((a, b) => a.y - b.y)[0].label.startsWith('统筹，'),
      );
      await shoot('sidebar');

      await openTeamPage(page, view, { teamName: `团队 ${TEAM}`, tab: '面板' });
      await page.waitForTimeout(800);
      await shoot('dashboard');
      await click(page, view, /^成员 \d+\/\d+/);
      await page.waitForTimeout(800);
      await shoot('dashboard-members');
    },
    { open: { hash: `#/s/${ids['界面设计']}` } },
  );
});
