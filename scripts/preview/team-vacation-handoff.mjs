#!/usr/bin/env node
// 團隊成員休假分組與統籌交接網頁版預覽：
// 1. 四處成員按休假狀態分組預設折疊（左側欄、狀態列「团队现场」、右側欄「成员」、面板「成员」表格／小卡）與展開／排序保留；
// 2. 統籌休假對話框交接說明「编辑 / 预览」切換（空白提示與 MarkdownView 渲染）；
// 3. 臨時統籌頁頂部「休假中」提示條預設折疊與點擊展開、對話時間線系統交接包卡片預設收合與點「原文」展開 Markdown、
//    「统筹交接详情」對話框交接說明與最近壓縮摘要 Markdown 渲染。
// 用法：node scripts/preview/team-vacation-handoff.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import {
  click,
  enableSemantics,
  fill,
  find,
  nodes,
  normalize,
  openTeamPage,
  pickMatches,
  run,
  screenText,
  takeInputHere,
  waitText,
} from './kit.mjs';

/// 在指定座標上捲動以帶出目標節點（例如電腦右側欄 x=1120、對話框中央 x=640）再點擊。
async function scrollAndClick(page, view, target, { scrollX, scrollY, role, exact = false, steps = 16 } = {}) {
  const sx = scrollX ?? view.width / 2;
  const sy = scrollY ?? view.height / 2;
  for (let i = 0; i <= steps; i++) {
    const res = pickMatches(await nodes(page), target, { role, exact });
    if (res && res.matches.length === 1) {
      const n = res.matches[0];
      if (n.top >= 0 && n.bottom <= view.height && n.left >= 0 && n.right <= view.width) {
        await page.mouse.click(n.x, n.y);
        await page.waitForTimeout(350);
        return n;
      }
      await page.mouse.move(sx, sy);
      await page.mouse.wheel(0, n.top < 0 ? -280 : 280);
      await page.waitForTimeout(260);
      continue;
    }
    if (i < steps) {
      await page.mouse.move(sx, sy);
      await page.mouse.wheel(0, 280);
      await page.waitForTimeout(260);
    }
  }
  return click(page, view, target, { role, exact });
}

/// 手機上展開側欄抽屜；電腦版側欄預設展開。
async function openSidebarIfMobile(page, view) {
  if (!view.mobile) return;
  if (pickMatches(await nodes(page), '设置', { role: 'button', exact: true })) return;
  const corner = (await nodes(page))
    .filter((node) => node.role === 'button' && node.x < 70 && node.y < 80)
    .sort((a, b) => a.x + a.y - (b.x + b.y))[0];
  if (!corner) throw new Error('手機畫面找不到展開側欄按鈕');
  await page.mouse.click(corner.x, corner.y);
  await page.waitForTimeout(700);
}

/// 手機上關閉側欄抽屜（點擊右側遮罩）。
async function closeSidebarIfMobile(page, view) {
  if (!view.mobile) return;
  if (!pickMatches(await nodes(page), '设置', { role: 'button', exact: true })) return;
  await page.mouse.click(view.width - 14, view.height / 2);
  await page.waitForTimeout(600);
}

await run(async ({ backend, eachView }) => {
  // 建立唯一團隊供四組視口共用，避免側欄堆疊多個團隊造成分組標籤重複。
  const created = await backend.createTeam({
    name: '休假交接演示',
    members: ['前端主力', '后端主力', '测试成员'],
  });
  const { team, teamId, leaderId } = created;
  const back = team.members.find((m) => m.displayName === '后端主力');
  const qa = team.members.find((m) => m.displayName === '测试成员');
  const futureMs = Date.now() + 24 * 3600 * 1000;
  if (back) {
    await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(back.sessionId)}/vacation`, {
      until: futureMs,
    });
  }
  if (qa) {
    await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(qa.sessionId)}/vacation`, {
      until: null,
    });
  }

  await eachView(
    async ({ page, view, shoot, check }) => {
      const sidebarRegion = (n) => (!view.mobile ? n.left < 300 : true);
      const mainRegion = (n) => (!view.mobile ? n.left >= 260 : true);

      // ── 1. 左側欄「团队协作」成員休假分組預設折疊與點擊展開 ──
      await openSidebarIfMobile(page, view);
      const sbVacCollapsed = (n) =>
        n.role === 'button' &&
        sidebarRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已折叠');
      const sbVacExpanded = (n) =>
        n.role === 'button' &&
        sidebarRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已展开');

      const hasSbGroup = await find(page, sbVacCollapsed, { timeout: 10000 }).then(
        () => true,
        () => false,
      );
      const sbNodesBefore = (await nodes(page)).filter(sidebarRegion);
      const sbHasBackendBefore = sbNodesBefore.some((n) => normalize(n.label).includes('后端主力'));
      check(
        '左侧栏休假成员组默认折叠（显示「已休假（2）」且隐藏休假成员）',
        hasSbGroup && !sbHasBackendBefore,
        `hasGroup=${hasSbGroup}, backendVisible=${sbHasBackendBefore}`,
      );

      await click(page, view, sbVacCollapsed);
      const sbExpandedOk = await find(page, sbVacExpanded, { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const sbNodesAfter = (await nodes(page)).filter(sidebarRegion);
      const sbHasBackendAfter = sbNodesAfter.some((n) => normalize(n.label).includes('后端主力'));
      const sbHasQaAfter = sbNodesAfter.some((n) => normalize(n.label).includes('测试成员'));
      check(
        '左侧栏点击「已休假（2）」展开显示休假成员',
        sbExpandedOk && sbHasBackendAfter && sbHasQaAfter,
        `expanded=${sbExpandedOk}, backend=${sbHasBackendAfter}, qa=${sbHasQaAfter}`,
      );
      await shoot('01-sidebar-vacation-group');

      // 收起左側欄休假組免得電腦版和主區重複同名，手機收起抽屜。
      await click(page, view, sbVacExpanded);
      await closeSidebarIfMobile(page, view);

      // ── 2. 狀態列「团队现场」浮層成員休假分組預設折疊與展開 ──
      const statusLiveBtn = (n) => n.role === 'button' && normalize(n.label).startsWith('团队现场');
      await click(page, view, statusLiveBtn);
      await waitText(page, '团队现场');

      const liveVacCollapsed = (n) =>
        n.role === 'button' &&
        mainRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已折叠');
      const liveVacExpanded = (n) =>
        n.role === 'button' &&
        mainRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已展开');

      const hasLiveGroup = await find(page, liveVacCollapsed, { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const liveNodesBefore = (await nodes(page)).filter(mainRegion);
      const liveHiddenBefore = !liveNodesBefore.some((n) => normalize(n.label).includes('后端主力'));
      check(
        '团队现场浮层休假组默认折叠',
        hasLiveGroup && liveHiddenBefore,
        `hasGroup=${hasLiveGroup}, hidden=${liveHiddenBefore}`,
      );

      await click(page, view, liveVacCollapsed);
      const liveExpOk = await find(page, liveVacExpanded, { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const liveNodesAfter = (await nodes(page)).filter(mainRegion);
      const liveShownAfter =
        liveNodesAfter.some((n) => normalize(n.label).includes('后端主力')) &&
        liveNodesAfter.some((n) => normalize(n.label).includes('测试成员'));
      check('团队现场展开后显示休假成员', liveExpOk && liveShownAfter, `expanded=${liveExpOk}, shown=${liveShownAfter}`);
      await shoot('02-live-vacation-group');

      // ── 3. 右側欄「成员」清單休假分組預設折疊與展開 + 休假對話框编辑／预览切換 ──
      await click(page, view, '成员与角色说明');
      await waitText(page, '群成员');

      const inspRegion = (n) => (!view.mobile ? n.left >= view.width - 420 : true);
      const inspVacCollapsed = (n) =>
        n.role === 'button' &&
        inspRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已折叠');
      const inspVacExpanded = (n) =>
        n.role === 'button' &&
        inspRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已展开');

      const hasInspGroup = await find(page, inspVacCollapsed, { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const inspNodesBefore = (await nodes(page)).filter(inspRegion);
      const inspHiddenBefore = !inspNodesBefore.some((n) => normalize(n.label).includes('后端主力'));
      check(
        '右侧栏成员清单休假组默认折叠',
        hasInspGroup && inspHiddenBefore,
        `hasGroup=${hasInspGroup}, hidden=${inspHiddenBefore}`,
      );

      await scrollAndClick(page, view, inspVacCollapsed, {
        scrollX: view.mobile ? view.width / 2 : view.width - 160,
        scrollY: view.height / 2,
      });
      const inspExpOk = await find(page, inspVacExpanded, { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const inspNodesAfter = (await nodes(page)).filter(inspRegion);
      const inspShownAfter =
        inspNodesAfter.some((n) => normalize(n.label).includes('后端主力')) &&
        inspNodesAfter.some((n) => normalize(n.label).includes('测试成员'));
      check(
        '右侧栏成员清单展开后显示休假成员',
        inspExpOk && inspShownAfter,
        `expanded=${inspExpOk}, shown=${inspShownAfter}`,
      );
      await shoot('03-inspector-vacation-group');

      // 打開原統籌詳情 → 打開「统筹休假」對話框 → 實測交接說明编辑／预览切換。
      await scrollAndClick(
        page,
        view,
        (n) => n.role === 'button' && inspRegion(n) && normalize(n.label).includes('查看「统筹」的设置'),
        { scrollX: view.mobile ? view.width / 2 : view.width - 160, scrollY: view.height / 2 },
      );
      await waitText(page, '角色说明');
      await scrollAndClick(page, view, '开启休假', {
        role: 'button',
        exact: true,
        scrollX: view.mobile ? view.width / 2 : view.width - 160,
        scrollY: view.height / 2,
      });
      await waitText(page, '交接说明(选填)');

      // 空白切「预览」→ 顯示「暂无内容可预览」。
      await scrollAndClick(page, view, '预览', { role: 'button', exact: true });
      const emptyPreviewOk = await waitText(page, '暂无内容可预览', { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      check('休假对话框空白交接说明切换预览显示「暂无内容可预览」', emptyPreviewOk);

      // 切回「编辑」填 Markdown → 切「预览」驗證渲染。
      await scrollAndClick(page, view, '编辑', { role: 'button', exact: true });
      const mdSample = '## 交接重点\n\n- **核心目标**：验收休假分组\n\n```dart\nfinal ready = true;\n```';
      await fill(page, view, '交接说明', mdSample);
      await scrollAndClick(page, view, '预览', { role: 'button', exact: true });
      await page.waitForTimeout(400);
      const previewText = await screenText(page);
      const mdRenderedOk =
        previewText.includes('交接重点') && previewText.includes('核心目标') && !previewText.includes('## 交接重点');
      check('休假对话框交接说明切换预览以 Markdown 渲染内容', mdRenderedOk, mdRenderedOk ? '' : previewText.slice(0, 300));
      await shoot('04-leave-sheet-preview');

      // 關閉對話框與檢查器。
      await click(page, view, '取消', { role: 'button', exact: true });
      await page.waitForTimeout(400);
      if (view.mobile) {
        for (let step = 0; step < 3; step++) {
          if (pickMatches(await nodes(page), '面板', { exact: true })) break;
          const backBtn = await find(page, '返回', { timeout: 1500, role: 'button' }).catch(() => null);
          if (backBtn) {
            await click(page, view, '返回', { role: 'button' });
            continue;
          }
          const closeBtn = await find(page, '关闭', { timeout: 1500, role: 'button' }).catch(() => null);
          if (closeBtn) {
            await click(page, view, '关闭', { role: 'button' });
            continue;
          }
          break;
        }
      } else {
        const closeInsp = await find(
          page,
          (n) => n.role === 'button' && normalize(n.label).includes('右侧栏'),
          { timeout: 1500 },
        ).catch(() => null);
        if (closeInsp) {
          await page.mouse.click(closeInsp.x, closeInsp.y);
          await page.waitForTimeout(400);
        }
      }

      // ── 4. 面板「成员」：電腦表格與手機小卡在崗／已休假分組、折疊與展開排序保留 ──
      await openTeamPage(page, view, { tab: '面板' });
      const dashRegion = (n) => (!view.mobile ? n.left >= 260 && n.left < view.width - 360 : true);
      await click(
        page,
        view,
        (n) => dashRegion(n) && /^成员\s+\d+\/\d+$/.test(normalize(n.label)) && n.y < 240,
      );
      await waitText(page, '在岗(2)');

      const dashVacCollapsed = (n) =>
        n.role === 'button' &&
        dashRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已折叠');
      const dashVacExpanded = (n) =>
        n.role === 'button' &&
        dashRegion(n) &&
        normalize(n.label).includes('已休假(2)') &&
        normalize(n.label).includes('已展开');

      const dashCollapsedOk = await find(page, dashVacCollapsed, { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const dashMainNodesBefore = (await nodes(page)).filter(dashRegion);
      const dashHiddenBefore = !dashMainNodesBefore.some((n) => normalize(n.label).includes('后端主力'));
      check(
        '面板「成员」默认按「在岗（2）」与「已休假（2）」分组并折叠休假成员',
        dashCollapsedOk && dashHiddenBefore,
        `collapsed=${dashCollapsedOk}, hidden=${dashHiddenBefore}`,
      );
      await shoot('05-dashboard-members-collapsed');

      await scrollAndClick(page, view, dashVacCollapsed);
      const dashExpOk = await find(page, dashVacExpanded, { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const dashMainAfter = (await nodes(page)).filter(dashRegion);
      const dashShownAfter =
        dashMainAfter.some((n) => normalize(n.label).includes('后端主力')) &&
        dashMainAfter.some((n) => normalize(n.label).includes('测试成员'));
      check(
        '面板「成员」点击「已休假（2）」展开显示休假成员',
        dashExpOk && dashShownAfter,
        `expanded=${dashExpOk}, shown=${dashShownAfter}`,
      );

      // 套用排序驗證展開狀態保持不重置。
      if (view.mobile) {
        await scrollAndClick(page, view, '成员排序', { role: 'button' });
        await click(page, view, '完成', { exact: true });
      } else {
        await click(page, view, '按完成排序', { role: 'button' });
      }
      await page.waitForTimeout(400);
      const dashAfterSort = (await nodes(page)).filter(dashRegion);
      const stillOpenAfterSort = dashAfterSort.some((n) => normalize(n.label).includes('后端主力'));
      check('面板「成员」重新排序后保持已休假组展开状态', stillOpenAfterSort);
      await shoot('06-dashboard-members-expanded');

      // ── 5. 臨時統籌頁休假橫幅預設折疊／展開、對話交接包卡片與交接詳情 Markdown 渲染 ──
      const nowMs = Date.now();
      const patchTeam = (raw) => {
        if (!raw || typeof raw !== 'object') return raw;
        const rev = (raw.revision || 1) + 100;
        const members = Array.isArray(raw.members)
          ? raw.members.map((m) =>
              m.sessionId === leaderId
                ? { ...m, role: 'leader', leadershipSeat: 'deputy', isEffectiveLeader: true, displayName: '临时统筹' }
                : m,
            )
          : [];
        return {
          ...raw,
          revision: rev,
          leadershipEpoch: (raw.leadershipEpoch || 1) + 1,
          primaryLeaderSessionId: 's_primary_preview',
          effectiveLeaderSessionId: leaderId,
          actingLeader: { sessionId: leaderId, displayName: '临时统筹', agent: 'claude' },
          lastLeaderTermId: 'term_preview_1',
          leaderVacation: {
            id: 'term_preview_1',
            phase: 'active',
            revision: 2,
            since: nowMs - 3600000,
            until: nowMs + 7200000,
            deputySessionId: leaderId,
            handoffRevision: 1,
          },
          members: [
            {
              sessionId: 's_primary_preview',
              displayName: '原统筹',
              role: 'member',
              leadershipSeat: 'primary',
              isEffectiveLeader: false,
              agent: 'claude',
              sortOrder: 0,
              state: 'idle',
              liveState: 'idle',
            },
            ...members,
          ],
        };
      };

      const handoffBody =
        `[团队交接包 | 团队：休假交接演示 (${teamId}) | 任期：term_preview_1 | 方向：去程（休假交接） (outbound) | 版本：r1 | 快照 seq=8 | 分段：1/2]\n\n` +
        '## 任务概览\n\n' +
        '- **核对清单**：确认四处休假分组默认折叠\n' +
        '- 确认交接详情 Markdown 渲染\n\n' +
        '```bash\nflutter test test/team_vacation_handoff_ui_test.dart\n```';

      await page.route(/\/api\/v1\/teams(?:\?.*)?$/, async (route) => {
        if (route.request().method() !== 'GET') return route.continue();
        const resp = await route.fetch();
        const json = await resp.json().catch(() => null);
        if (!json) return route.fulfill({ response: resp });
        const list = Array.isArray(json) ? json : json.teams;
        const patched = Array.isArray(list) ? list.map((t) => (t.id === teamId ? patchTeam(t) : t)) : list;
        return route.fulfill({
          response: resp,
          contentType: 'application/json',
          body: JSON.stringify(Array.isArray(json) ? patched : { ...json, teams: patched }),
        });
      });
      await page.route(new RegExp(`/api/v1/teams/${teamId}(?:/|\\?|$)`), async (route) => {
        const url = route.request().url();
        if (route.request().method() === 'GET' && url.includes('/leader-leave/term_preview_1')) {
          return route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify({
              termId: 'term_preview_1',
              phase: 'active',
              revision: 2,
              leadershipEpoch: 2,
              since: nowMs - 3600000,
              until: nowMs + 7200000,
              primarySessionId: 's_primary_preview',
              deputySessionId: leaderId,
              effectiveLeaderSessionId: leaderId,
              handoff: {
                direction: 'outbound',
                revision: 1,
                asOfSeq: 8,
                note: '## 交接要点\n\n- **优先级**：先确认预览截图与分析\n\n```dart\nfinal verified = true;\n```',
                items: [],
                nextCursor: null,
                compactSummary: {
                  status: 'available',
                  createdAt: nowMs - 4000000,
                  turnsCovered: 5,
                  text: '### 最近压缩背景\n\n- 已完成**休假分组**与交接包卡片改造',
                },
              },
            }),
          });
        }
        if (route.request().method() === 'GET' && /\/api\/v1\/teams\/[^/?]+(\?|$)/.test(url)) {
          const resp = await route.fetch();
          const json = await resp.json().catch(() => null);
          if (!json) return route.fulfill({ response: resp });
          return route.fulfill({
            response: resp,
            contentType: 'application/json',
            body: JSON.stringify(patchTeam(json)),
          });
        }
        return route.continue();
      });
      await page.route(`**/api/v1/sessions/${leaderId}/transcript*`, async (route) => {
        const resp = await route.fetch();
        const json = await resp.json().catch(() => null);
        if (!json || !Array.isArray(json.events)) return route.fulfill({ response: resp });
        const appended = [
          ...json.events,
          { kind: 'user', uuid: 'u_handoff_1', at: nowMs - 30000, text: handoffBody },
          { kind: 'assistant', uuid: 'a_handoff_1', at: nowMs - 20000, text: '已接收团队交接包，正在代班推进。' },
        ];
        return route.fulfill({
          response: resp,
          contentType: 'application/json',
          body: JSON.stringify({ ...json, events: appended }),
        });
      });

      // 先切回統籌分頁列的「对话」（手機頂欄另有一顆「对话/终端」按鈕位於 y<40，故依 y>40 定位分頁列）再重載。
      await click(page, view, (n) => n.role === 'button' && normalize(n.label) === '对话' && n.y > 40);
      await page.reload();
      await page.waitForSelector('flutter-view', { timeout: 30000 });
      await page.waitForTimeout(1500);
      await enableSemantics(page);
      await takeInputHere(page, view);
      await waitText(page, '由临时统筹代理');
      await waitText(page, '团队交接包');

      // 確認休假橫幅預設折疊（按鈕列與副標題不顯示）。
      const bannerToggleCollapsed = (n) =>
        n.role === 'button' &&
        normalize(n.label).includes('由临时统筹代理') &&
        normalize(n.label).includes('已折叠');
      const bannerCollapsed = await find(page, bannerToggleCollapsed, { timeout: 8000 }).then(
        () => true,
        () => false,
      );
      const chatTextInitial = await screenText(page);
      const bannerNoButtons =
        !chatTextInitial.includes('查看交接详情') && !chatTextInitial.includes('当前由临时统筹当值');
      check(
        '临时统筹页顶部休假提示默认折叠为紧凑单行小条',
        bannerCollapsed && bannerNoButtons,
        `collapsed=${bannerCollapsed}, noButtons=${bannerNoButtons}`,
      );

      // 確認對話交接包卡片預設收合（顯示摘要列「去程（休假交接）」「分段 1/2」，尚未展開 Markdown 全文）。
      const handoffCollapsedOk =
        chatTextInitial.includes('团队交接包') &&
        chatTextInitial.includes('去程(休假交接)') &&
        chatTextInitial.includes('分段 1/2') &&
        !chatTextInitial.includes('核对清单');
      check(
        '对话时间线系统交接包默认收合显示摘要列',
        handoffCollapsedOk,
        handoffCollapsedOk ? '' : chatTextInitial.slice(0, 320),
      );
      await shoot('07-banner-collapsed-and-handoff-card');

      // 點擊交接包卡片「展开原文」並展開頂部休假橫幅。
      await click(page, view, '展开原文', { role: 'button' });
      const handoffOpenedOk = await waitText(page, '核对清单', { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      check('点击交接包「原文」展开 Markdown 全文', handoffOpenedOk);

      await click(page, view, bannerToggleCollapsed);
      const bannerExpandedOk = await waitText(page, '查看交接详情', { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      check('点击休假提示小条展开显示副标题与操作按钮', bannerExpandedOk);
      await shoot('08-banner-expanded-and-handoff-open');

      // 點「查看交接详情」打開「统筹交接详情」對話框，驗證交接說明與最近壓縮摘要 Markdown 渲染。
      await click(page, view, '查看交接详情', { role: 'button', exact: true });
      await waitText(page, '任期状态');
      await waitText(page, '交接要点');
      let detailText = await screenText(page);
      // 手機或較矮視口下捲動對話框確保「最近压缩背景」進入讀屏樹並截圖可見。
      for (let i = 0; i < 6 && !detailText.includes('最近压缩背景'); i++) {
        await page.mouse.move(view.width / 2, view.height / 2);
        await page.mouse.wheel(0, 260);
        await page.waitForTimeout(260);
        detailText = `${detailText}\n${await screenText(page)}`;
      }
      const detailMdOk =
        detailText.includes('交接要点') &&
        detailText.includes('优先级') &&
        detailText.includes('最近压缩背景') &&
        !detailText.includes('## 交接要点') &&
        !detailText.includes('### 最近压缩背景');
      check(
        '统筹交接详情的交接说明与最近压缩摘要均按 Markdown 渲染',
        detailMdOk,
        detailMdOk ? '' : detailText.slice(0, 320),
      );
      await shoot('09-handoff-detail-markdown');
    },
    { open: { hash: `#/s/${leaderId}` } },
  );
});
