#!/usr/bin/env node
// 範例：「团队规则」頁（团队设置与归档 → 团队规则），接真的測試後端（不攔截請求），用 kit.mjs 寫。
// 每種畫面建一個新團隊（舊團隊，沒有存過規則），在統籌會話頁打開設定與規則頁：
// - 入口寫「沿用默认规则」；頁面有「当前团队沿用默认规则」與「启用推荐规则」；只有兩條寫「由执行内核检查」。
// - 按「启用推荐规则」後狀態列寫「已保存」，執行內核存著的規則不含已移除的 resources。
// - 切換「不推送到远程仓库」後，執行內核存著的 git.noPush 是 true。
// 用法見 README.md：node scripts/preview/example-team-rules.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { click, collectTexts, openTeamSettings, run, until, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  const teams = new Map();
  await eachView(
    async ({ page, view, shoot, check }) => {
      const { teamId } = teams.get(view.id);
      const stored = async () => (await backend.api('GET', `/teams/${teamId}`)).rules;

      await openTeamSettings(page, view);
      await waitText(page, '沿用默认规则');
      check('团队设置与归档有「团队规则」入口，旧团队写「沿用默认规则」', true);

      await click(page, view, '团队规则');
      await waitText(page, '当前团队沿用默认规则');
      const sentences = await collectTexts(page, view);
      const count = (phrase) => sentences.filter((text) => text.includes(phrase)).length;
      check('只有两条写「由执行内核检查」', count('由执行内核检查') === 2, `${count('由执行内核检查')} 条`);
      check('没有「资源」与「编译机排队」', !sentences.some((text) => text === '资源' || text === '编译机排队'));
      await shoot('rules-legacy');

      await click(page, view, '启用推荐规则', { role: 'button' });
      await waitText(page, '已保存');
      const enabled = await until('执行内核存下规则', stored, 10000);
      check('启用推荐规则后执行内核存下规则，不含 resources', !('resources' in enabled), JSON.stringify(Object.keys(enabled)));

      await click(page, view, '不推送到远程仓库');
      const pushed = await until('git.noPush 存为 true', async () => ((await stored())?.git?.noPush ? await stored() : null), 10000);
      check('切换「不推送到远程仓库」后 git.noPush 为 true', pushed.git.noPush === true);
      await waitText(page, '已保存');
      await shoot('rules-saved');
    },
    {
      // 每種畫面一個新團隊（舊團隊），從統籌會話頁開始。
      open: async (view) => {
        const created = await backend.createTeam({ name: `规则演示团队 ${view.id}` });
        teams.set(view.id, created);
        return { hash: `#/s/${created.leaderId}` };
      },
    },
  );
});
