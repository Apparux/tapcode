#!/usr/bin/env node
// 團隊評價與反思訪談網頁版預覽（真實測試後端與會話程序樹內 CLI IPC，無路由攔截）：
// 1. 時間線驗證小卡（TeamVerifyLine）執行中每秒即時遞增用時；
// 2. 右側欄「成员」清單：統籌席位有均分時顯示分數徽章；
// 3. 一般成員詳情頁「评价统筹」單獨觸發（真實呼叫 POST /reviews/request-leader）與待決狀態防重複；
// 4. 評價後「发起反思访谈」（預設勾選最新一則、加選歷史評價、填寫追問、真實呼叫 POST /reviews/interview）
//    與「反思记录」（Markdown 渲染反思結論、等待回覆狀態與「进入会话继续追问」）；
// 5. 原統籌詳情頁展示獨立歸檔「工作评价」（無「请求评价」、標明「来自 …」評價來源與「等待成员评价」）。
// 用法：node scripts/preview/team-review-leader.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

import {
  click,
  find,
  nodes,
  normalize,
  pickMatches,
  run,
  screenText,
  until,
  waitText,
} from './kit.mjs';

/// 透過真實會話觸發該會話程序樹內的假 CLI 執行真實 `tap-code-server team ...` 命令（由後端 peer PID 認證）。
/// 一般成員走 `POST /teams/{teamId}/messages` 帶 `targetSessionId`，避免跨視口裝置輸入權 409 衝突。
async function runTeamCmdInSession(backend, teamId, sessionId, args, { viaTeamMessage = false } = {}) {
  const payload = `FAKE_TEAM_CMD:${JSON.stringify(args)}`;
  if (viaTeamMessage) {
    await backend.api('POST', `/teams/${teamId}/messages`, { text: payload, targetSessionId: sessionId });
  } else {
    await backend.api('POST', `/sessions/${encodeURIComponent(sessionId)}/queue`, { text: payload });
  }
}

async function scrollToNode(
  page,
  view,
  target,
  { scrollX, scrollY, role, exact = false, steps = 18, topMargin = 48, bottomMargin = 24 } = {},
) {
  const sx = scrollX ?? (view.mobile ? view.width / 2 : view.width - 160);
  const sy = scrollY ?? view.height / 2;
  for (let i = 0; i <= steps; i++) {
    const res = pickMatches(await nodes(page), target, { role, exact });
    if (res && res.matches.length >= 1) {
      const n = res.matches[0];
      if (n.top >= topMargin && n.bottom <= view.height - bottomMargin && n.left >= 0 && n.right <= view.width) {
        return n;
      }
      await page.mouse.move(sx, sy);
      await page.mouse.wheel(0, n.top < topMargin ? -260 : 260);
      await page.waitForTimeout(260);
      continue;
    }
    if (i < steps) {
      await page.mouse.move(sx, sy);
      await page.mouse.wheel(0, 280);
      await page.waitForTimeout(260);
    }
  }
  return null;
}

async function scrollAndClick(page, view, target, { scrollX, scrollY, role, exact = false, steps = 18 } = {}) {
  const found = await scrollToNode(page, view, target, { scrollX, scrollY, role, exact, steps });
  if (found) {
    await page.mouse.click(found.x, found.y);
    await page.waitForTimeout(350);
    return found;
  }
  return click(page, view, target, { role, exact });
}

async function scrollUntilText(page, view, needle, { scrollX, scrollY, steps = 18, delta = 280 } = {}) {
  const sx = scrollX ?? (view.mobile ? view.width / 2 : view.width - 160);
  const sy = scrollY ?? view.height / 2;
  const want = normalize(needle);
  for (let i = 0; i <= steps; i++) {
    const txt = normalize(await screenText(page));
    if (txt.includes(want)) return true;
    if (i < steps) {
      await page.mouse.move(sx, sy);
      await page.mouse.wheel(0, delta);
      await page.waitForTimeout(260);
    }
  }
  return false;
}

function parseVerifySeconds(label) {
  const h = label.match(/(\d+)\s*小时/);
  const m = label.match(/(\d+)\s*分/);
  const s = label.match(/(\d+)\s*秒/);
  if (!h && !m && !s) return null;
  return (h ? Number(h[1]) * 3600 : 0) + (m ? Number(m[1]) * 60 : 0) + (s ? Number(s[1]) : 0);
}

await run(async ({ backend, eachView }) => {
  // 1. 確認真實測試後端已宣告兩項能力旗標。
  const info = await backend.api('GET', '/info');
  if (!info?.capabilities?.teamLeaderReviews || !info?.capabilities?.teamReviewInterviews) {
    throw new Error(`測試後端缺少能力旗標：${JSON.stringify(info?.capabilities)}`);
  }

  // 2. 在專案目錄配置真實 tap-code.json 驗證項目並提交。
  fs.writeFileSync(
    path.join(backend.dirs.project, 'tap-code.json'),
    JSON.stringify(
      {
        verify: [{ name: '界面回归验证', command: 'sleep 240 && echo verify-ok', group: 'ui' }],
      },
      null,
      2,
    ),
  );
  execFileSync(
    'git',
    ['-C', backend.dirs.project, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', 'add', 'tap-code.json'],
    { stdio: 'ignore' },
  );
  execFileSync(
    'git',
    ['-C', backend.dirs.project, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', 'commit', '-q', '-m', 'add verify'],
    { stdio: 'ignore' },
  );

  // 3. 建立團隊並喚醒統籌與兩位普通成員。
  const created = await backend.createTeam({
    name: '统筹评价演示',
    members: ['前端主力', '后端开发'],
  });
  const { team, teamId, leaderId } = created;
  const feRaw = team.members.find((m) => m.displayName === '前端主力');
  const beRaw = team.members.find((m) => m.displayName === '后端开发');
  const feWake = await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(feRaw.sessionId)}/wake`, {});
  const beWake = await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(beRaw.sessionId)}/wake`, {});
  const feId = feWake.sessionId ?? feRaw.sessionId;
  const beId = beWake.sessionId ?? beRaw.sessionId;
  await until('前端主力與后端开发空閒', async () => {
    const a = await backend.live(feId);
    const b = await backend.live(beId);
    return a?.cli?.state === 'idle' && b?.cli?.state === 'idle';
  }, 60000);

  // 4. 由統籌會話真實執行 `team review` 寫入成員兩則評價（85 分與 90 分）。
  await runTeamCmdInSession(backend, teamId, leaderId, [
    'review',
    '--to',
    feId,
    '--score',
    '85',
    '--comment',
    '初版交付速度稳定，边界状态测试需继续补强。',
  ]);
  await until('前端主力第 1 則評價入庫', async () => {
    const h = await backend.api('GET', `/teams/${teamId}/reviews?member=${encodeURIComponent(feId)}`);
    return (h.reviews || []).length >= 1;
  }, 30000);

  await runTeamCmdInSession(backend, teamId, leaderId, [
    'review',
    '--to',
    feId,
    '--score',
    '90',
    '--comment',
    '组件拆分清晰，电脑与手机排版一致。',
  ]);
  await until('前端主力第 2 則評價入庫', async () => {
    const h = await backend.api('GET', `/teams/${teamId}/reviews?member=${encodeURIComponent(feId)}`);
    return (h.reviews || []).length >= 2;
  }, 30000);

  // 5. 透過真實接口讓「后端开发」評價原統籌並於其會話內提交，使原統籌具備獨立歸檔評價。
  const beReq = await backend.api('POST', `/teams/${teamId}/reviews/request-leader`, {
    reviewerSessionId: beId,
    targetSessionId: leaderId,
  });
  await until('后端开发收到評價請求後空閒', async () => (await backend.live(beId))?.cli?.state === 'idle', 30000);
  await runTeamCmdInSession(
    backend,
    teamId,
    beId,
    [
      'review',
      '--to',
      leaderId,
      '--score',
      '92',
      '--comment',
      '需求拆分明确，跨端接口对齐及时。',
      '--request',
      beReq.requestId,
    ],
    { viaTeamMessage: true },
  );
  await until('原統籌第 1 則評價入庫', async () => {
    const h = await backend.api('GET', `/teams/${teamId}/reviews?member=${encodeURIComponent(leaderId)}`);
    return (h.reviews || []).length >= 1;
  }, 30000);

  // 6. 透過真實接口對「前端主力」發起一則反思訪談並於其會話內提交 Markdown 反思回覆。
  const feHistory = await backend.api('GET', `/teams/${teamId}/reviews?member=${encodeURIComponent(feId)}`);
  const olderRev = feHistory.reviews[feHistory.reviews.length - 1];
  const iv = await backend.api('POST', `/teams/${teamId}/reviews/interview`, {
    targetSessionId: feId,
    reviewIds: [olderRev.id],
    question: '请说明如何避免边界状态遗漏？',
  });
  await until('前端主力收到訪談通知後空閒', async () => (await backend.live(feId))?.cli?.state === 'idle', 30000);
  await runTeamCmdInSession(
    backend,
    teamId,
    feId,
    [
      'review-reflect',
      '--interview',
      iv.id,
      '--summary',
      '### 反思总结\n\n- 已补充 **边界与空态** 单元测试\n- 提交前运行受影响清单核对回归',
    ],
    { viaTeamMessage: true },
  );
  await until('反思回覆入庫', async () => {
    const h = await backend.api('GET', `/teams/${teamId}/reviews?member=${encodeURIComponent(feId)}`);
    return (h.interviews || []).some((item) => item.id === iv.id && item.status === 'replied');
  }, 30000);

  let viewIndex = 0;

  await eachView(
    async ({ page, view, shoot, check }) => {
      viewIndex += 1;

      try {
        // 確保每個視口開始時都有正在執行中的驗證工作。
        const verifyNow = await backend.api('GET', `/teams/${teamId}/verify`);
        const hasRunning = (verifyNow.jobs || []).some((j) => j.status === 'running');
        if (!hasRunning) {
          await backend.api('POST', `/teams/${teamId}/verify`, { name: '界面回归验证', rerun: true });
        }
        await page.waitForTimeout(900);

        // ── 1. 團隊動態時間線：驗證小卡捲入可視畫面並確認即時遞增用時 ──
        const dynMatcher = (n) => n.role === 'button' && normalize(n.label).startsWith('团队动态');
        if (pickMatches(await nodes(page), dynMatcher)) {
          await click(page, view, dynMatcher);
          await page.waitForTimeout(600);
        }
        const verifyMatcher = (n) =>
          n.role === 'button' &&
          normalize(n.label).includes('验证「界面回归验证」') &&
          normalize(n.label).includes('正在执行');
        const mainScrollX = view.mobile ? Math.round(view.width / 2) : Math.round(view.width * 0.52);
        const mainScrollY = Math.round(view.height * 0.45);
        await find(page, verifyMatcher, { timeout: 10000 }).catch(() => null);
        const vNode1 = await scrollToNode(page, view, verifyMatcher, {
          scrollX: mainScrollX,
          scrollY: mainScrollY,
          steps: 24,
          topMargin: 80,
          bottomMargin: 150,
        });
        const s1 = vNode1 ? parseVerifySeconds(vNode1.label) : null;
        await page.waitForTimeout(2600);
        const vNode2 = await scrollToNode(page, view, verifyMatcher, {
          scrollX: mainScrollX,
          scrollY: mainScrollY,
          steps: 12,
          topMargin: 80,
          bottomMargin: 150,
        });
        const s2 = vNode2 ? parseVerifySeconds(vNode2.label) : null;
        const verifyInViewport =
          vNode2 != null && vNode2.top >= 48 && vNode2.bottom <= view.height - 100;
        check(
          '时间线验证小卡执行中实时递增用时且入镜可见',
          s1 != null && s2 != null && s2 > s1 && verifyInViewport,
          `t1=${s1}s (${vNode1?.label ?? 'none'}), t2=${s2}s (${vNode2?.label ?? 'none'}), top=${vNode2 ? Math.round(vNode2.top) : 'none'}, bottom=${vNode2 ? Math.round(vNode2.bottom) : 'none'}`,
        );
        await shoot('01-verify-line-tick');

        // ── 2. 右側欄「成员」清單：統籌席位與成員分數徽章 ──
        const inspRegion = (n) => (!view.mobile ? n.left >= view.width - 420 : true);
        const memberTabMatcher = (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '成员';
        if (!pickMatches(await nodes(page), memberTabMatcher)) {
          const openInspectorMatcher = (n) =>
            n.role === 'button' &&
            (normalize(n.label).startsWith('展开右侧栏') || normalize(n.label).startsWith('打开右侧栏'));
          await click(page, view, openInspectorMatcher);
          await page.waitForTimeout(500);
          if (!pickMatches(await nodes(page), memberTabMatcher)) {
            const teamTabMatcher = (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '团队';
            if (pickMatches(await nodes(page), teamTabMatcher)) {
              await click(page, view, teamTabMatcher);
              await page.waitForTimeout(400);
            }
          }
        }
        await click(page, view, memberTabMatcher);
        await waitText(page, '群成员');
        const membersText = await screenText(page);
        const hasLeaderBadge = /9[2-4](\.\d)? 分/.test(membersText);
        const hasMemberBadge = membersText.includes('90 分');
        check(
          '右侧栏成员列表显示统筹均分徽章与成员分数徽章',
          hasLeaderBadge && hasMemberBadge,
          `leaderBadge=${hasLeaderBadge}, memberBadge=${hasMemberBadge}`,
        );
        await shoot('02-inspector-members');

        // ── 3. 點進「前端主力」詳情頁：真實點擊「评价统筹」並驗證待決狀態 ──
        await scrollAndClick(
          page,
          view,
          (n) => inspRegion(n) && normalize(n.label).includes('查看「前端主力」的设置') && n.role === 'button',
        );
        await waitText(page, '成员信息');

        const sawLeaderReviewCard = await scrollUntilText(page, view, '评价统筹');
        check('一般成员详情显示「评价统筹」区块', sawLeaderReviewCard, `saw=${sawLeaderReviewCard}`);

        await scrollAndClick(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '评价统筹',
        );
        const pendingOk = await waitText(page, '等待评价中', 8000).then(
          () => true,
          () => false,
        );
        const pendingBannerOk = (await screenText(page)).includes('等待「前端主力」评价原统筹');
        check(
          '点击「评价统筹」调用真实接口并显示待决状态防重复',
          pendingOk && pendingBannerOk,
          `waitingBtn=${pendingOk}, banner=${pendingBannerOk}`,
        );
        await shoot('03-member-review-leader');

        // ── 4. 展開「发起反思访谈」：預設最新、加選歷史評價、填寫追問並真實送出 ──
        await scrollAndClick(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '发起反思访谈',
        );
        const panelOpened = await waitText(page, '选择用于反思的评价', 8000).then(
          () => true,
          () => false,
        );
        await scrollAndClick(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label).includes('85 分'),
        );
        const questionMatcher = (n) =>
          inspRegion(n) &&
          (n.role === 'textarea' || n.role === 'input' || n.role === 'textbox') &&
          (normalize(n.label).includes('补充追问') ||
            normalize(n.placeholder).includes('请结合评价') ||
            normalize(n.label).includes('请结合评价'));
        const qNode = await scrollToNode(page, view, questionMatcher, { topMargin: 56, bottomMargin: 60 });
        const questionText = `第 ${viewIndex} 轮追问：请总结两次交付改进点`;
        let filledValue = '';
        if (qNode) {
          await page.mouse.click(qNode.x, qNode.y);
          await page.waitForTimeout(250);
          await page.keyboard.press('Control+A');
          await page.keyboard.press('Backspace');
          await page.keyboard.insertText(questionText);
          await page.waitForTimeout(300);
          filledValue = await page.evaluate(() => {
            const active = document.activeElement;
            if (active && 'value' in active && typeof active.value === 'string' && active.value.trim()) {
              return active.value.trim();
            }
            for (const el of document.querySelectorAll('textarea, input')) {
              if (typeof el.value === 'string' && el.value.includes('追问')) return el.value.trim();
            }
            return '';
          });
        }
        // 捲至送出按鈕亦完整入鏡，再拍 04 面板截圖。
        const submitIvMatcher = (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '发送反思访谈';
        await scrollToNode(page, view, submitIvMatcher);
        check(
          '展开反思访谈面板可多选历史评价并实际填入追问',
          panelOpened && filledValue === questionText,
          `panelOpened=${panelOpened}, filled="${filledValue}"`,
        );
        await shoot('04-interview-panel');

        await scrollAndClick(page, view, submitIvMatcher);
        await waitText(page, '等待反思回复', 10000).catch(() => {});
        await page.waitForTimeout(500);

        // ── 5. 檢查「反思记录」區塊（自訂追問、Markdown 渲染已回覆結論＋新建立的等待回覆＋進入會話按鈕）──
        const pendingIvVisible = await scrollToNode(
          page,
          view,
          (n) => inspRegion(n) && normalize(n.label).includes('等待反思回复'),
          { steps: 24 },
        );
        const topRecText = await screenText(page);
        const repliedMdNode = await scrollToNode(
          page,
          view,
          (n) => inspRegion(n) && normalize(n.label).includes('反思总结'),
          { steps: 32 },
        );
        const bottomRecText = await screenText(page);
        const combinedRecText = `${topRecText}\n${bottomRecText}`;
        const hasPendingIv = pendingIvVisible != null || combinedRecText.includes('等待反思回复');
        const hasCustomQuestion = combinedRecText.includes(normalize(questionText));
        const hasRepliedIv = combinedRecText.includes('已回复');
        const hasMdContent =
          repliedMdNode != null && combinedRecText.includes('反思总结') && combinedRecText.includes('边界与空态');
        const hasOpenSession = combinedRecText.includes('进入会话继续追问');
        check(
          '反思记录展示自定义追问、等待回复、Markdown 渲染结论与进入会话继续追问',
          hasPendingIv && hasCustomQuestion && hasRepliedIv && hasMdContent && hasOpenSession,
          `pending=${hasPendingIv}, customQ=${hasCustomQuestion}, replied=${hasRepliedIv}, md=${hasMdContent}, openBtn=${hasOpenSession}`,
        );
        await shoot('05-interview-records');

        // ── 6. 返回清單並點進原統籌詳情頁：檢查獨立歸檔「工作评价」並捲至真正入鏡 ──
        await click(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label).includes('返回成员列表'),
        );
        await waitText(page, '群成员');
        await scrollAndClick(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label).includes('查看「统筹」的设置'),
        );
        await waitText(page, '成员信息');
        const leaderIvNode = await scrollToNode(
          page,
          view,
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '发起反思访谈',
          { steps: 24 },
        );
        const leaderText = await screenText(page);
        const hasLeaderReviewsHeading = leaderText.includes('工作评价');
        const hasSource = leaderText.includes('来自 后端开发') || leaderText.includes('来自 前端主力');
        const hasWaitingMember = leaderText.includes('等待成员评价');
        const noRequestBtn = !(await nodes(page)).some(
          (n) => inspRegion(n) && n.role === 'button' && normalize(n.label) === '请求评价',
        );
        const hasLeaderInterviewBtn = leaderIvNode != null;
        check(
          '原统筹详情展示工作评价（无请求评价按钮、含来源与等待成员评价、支持反思访谈）',
          hasLeaderReviewsHeading && hasSource && hasWaitingMember && noRequestBtn && hasLeaderInterviewBtn,
          `heading=${hasLeaderReviewsHeading}, src=${hasSource}, wait=${hasWaitingMember}, noReq=${noRequestBtn}, ivVisible=${hasLeaderInterviewBtn}`,
        );
        await shoot('06-leader-reviews');
      } finally {
        // 收尾本視口：由「前端主力」透過團隊私人訊息觸發真實會話提交待決原統籌評價（不觸碰單會話輸入權），確保下一個視口可再次真實點擊「评价统筹」。
        const latestTeam = await backend.api('GET', `/teams/${teamId}`);
        const feLatest = (latestTeam.members || []).find((m) => m.sessionId === feId);
        const openReq = (feLatest?.pendingLeaderReviews || []).find((r) => r.targetSessionId === leaderId);
        if (openReq) {
          await until('前端主力空閒以提交原統籌評價', async () => (await backend.live(feId))?.cli?.state === 'idle', 30000);
          await runTeamCmdInSession(
            backend,
            teamId,
            feId,
            [
              'review',
              '--to',
              leaderId,
              '--score',
              '94',
              '--comment',
              `第 ${viewIndex} 轮协作顺畅，反馈明确。`,
              '--request',
              openReq.requestId,
            ],
            { viaTeamMessage: true },
          );
          await until('原統籌評價待決清除', async () => {
            const cur = await backend.api('GET', `/teams/${teamId}`);
            const m = (cur.members || []).find((x) => x.sessionId === feId);
            return !(m?.pendingLeaderReviews || []).some((r) => r.targetSessionId === leaderId);
          }, 30000);
        }
      }
    },
    { open: { hash: `#/s/${leaderId}` } },
  );
});
