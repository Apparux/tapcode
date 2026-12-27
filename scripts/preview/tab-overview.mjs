// 標籤頁總覽真實後端預覽與驗收腳本：
// 啟動真實測試後端與假 CLI，建立 6 個不同狀態的會話（工作中、命令待批准、單選提問待回答、已完成回覆），
// 逐一打開成為 6 個標籤後，於電腦（1280×860）與手機（390×844）淺深色驗證：
// 1. 總覽攤開（尾段按需讀取最後提問與回覆開頭、待處理計數）
// 2. 直接在卡片點擊「允许」送達真實後端並切換狀態
// 3. 電腦拖動中、停留合併分組（待處理卡片置頂）、向上快速拋出關閉與底部「撤销」還原、輸入篩選
// 4. 手機頂欄數量按鈕與下拉開啟總覽、左滑關閉與底部「撤销」還原
import { click, enableSemantics, fill, find, nodes, openApp, options, run, shoot as kitShoot, sleep, until, waitText } from './kit.mjs';

/// 以固定 16ms（60Hz）事件時間戳送出真實 Chromium 滑鼠（電腦）或觸控（手機）手勢，避免高負載下 CDP 往返延遲抖動。
async function cdpSwipe(page, points, { touch = false } = {}) {
  const cdp = await page.context().newCDPSession(page);
  try {
    let t = Date.now() / 1000;
    const [first, ...rest] = points;
    if (touch) {
      await cdp.send('Input.dispatchTouchEvent', {
        type: 'touchStart',
        touchPoints: [{ x: Math.round(first.x), y: Math.round(first.y), id: 1 }],
        timestamp: t,
      });
      for (const pt of rest) {
        t += 0.016;
        await cdp.send('Input.dispatchTouchEvent', {
          type: 'touchMove',
          touchPoints: [{ x: Math.round(pt.x), y: Math.round(pt.y), id: 1 }],
          timestamp: t,
        });
      }
      t += 0.008;
      await cdp.send('Input.dispatchTouchEvent', {
        type: 'touchEnd',
        touchPoints: [],
        timestamp: t,
      });
      return;
    }
    await cdp.send('Input.dispatchMouseEvent', {
      type: 'mouseMoved',
      x: first.x,
      y: first.y,
      button: 'none',
      timestamp: t,
    });
    t += 0.016;
    await cdp.send('Input.dispatchMouseEvent', {
      type: 'mousePressed',
      x: first.x,
      y: first.y,
      button: 'left',
      buttons: 1,
      clickCount: 1,
      timestamp: t,
    });
    for (const pt of rest) {
      t += 0.016;
      await cdp.send('Input.dispatchMouseEvent', {
        type: 'mouseMoved',
        x: pt.x,
        y: pt.y,
        button: 'left',
        buttons: 1,
        timestamp: t,
      });
    }
    const last = rest.at(-1) ?? first;
    t += 0.008;
    await cdp.send('Input.dispatchMouseEvent', {
      type: 'mouseReleased',
      x: last.x,
      y: last.y,
      button: 'left',
      buttons: 0,
      clickCount: 1,
      timestamp: t,
    });
  } finally {
    await cdp.detach().catch(() => {});
  }
}

async function seedSixSessions(backend) {
  const specs = [
    {
      name: '重构会话重连',
      agent: 'claude',
      prompt: '检查断线重连时的指数退避参数，整理结论并一直工作',
    },
    {
      name: '发布前校验脚本',
      agent: 'claude',
      prompt: '运行发布检查脚本，等你批准后继续',
    },
    {
      name: '长命令产物审计',
      agent: 'claude',
      prompt:
        '等你批准长命令 FAKE_BASH_COMMAND:cargo test --manifest-path server/Cargo.toml --all-targets -- --test-threads=4 --nocapture && scripts/release-audit.sh --strict --verify-all-artifacts --report /var/tmp/release-audit-summary.json',
    },
    {
      name: '存储模式选择',
      agent: 'claude',
      prompt:
        'FAKE_ASK_QUESTION:' +
        JSON.stringify({
          questions: [
            {
              header: '存储方案',
              question: '本地缓存采用哪种写入策略？',
              multiSelect: false,
              options: [
                { label: 'WAL 增量写入', description: '兼顾吞吐与崩溃恢复' },
                { label: '同步落盘', description: '每次提交立即刷盘' },
              ],
            },
          ],
        }),
    },
    {
      name: '整理部署命令参考',
      agent: 'claude',
      prompt: '请核对安装与卸载脚本的退出码说明',
    },
    {
      name: '每周回归清单',
      agent: 'claude',
      prompt: '汇总本周通过的自动化检查项',
    },
  ];

  const created = [];
  for (const spec of specs) {
    const s = await backend.startSession({ agent: spec.agent });
    await backend.api('PATCH', `/sessions/${s.id}`, { name: spec.name });
    await backend.api('POST', `/sessions/${s.id}/queue`, { text: spec.prompt });
    created.push({ id: s.id, ...spec });
  }

  // 等待各會話進入預期狀態（工作中、待批准、待回答、已完成）。
  await until(
    '6 個假 CLI 會話進入預期狀態',
    async () => {
      const list = await backend.sessions();
      const byId = Object.fromEntries(list.map((s) => [s.id, s]));
      const s0 = byId[created[0].id];
      const s1 = byId[created[1].id];
      const s2 = byId[created[2].id];
      const s3 = byId[created[3].id];
      const s4 = byId[created[4].id];
      const s5 = byId[created[5].id];
      return (
        s0?.cli?.state === 'busy' &&
        Boolean(s1?.approval) &&
        Boolean(s2?.approval?.summary?.includes('release-audit.sh')) &&
        Boolean(s3?.approval) &&
        s4?.cli?.state === 'idle' &&
        Boolean(s4?.activity?.lastOutputAt) &&
        s5?.cli?.state === 'idle' &&
        Boolean(s5?.activity?.lastOutputAt)
      );
    },
    25000,
    300,
  );

  return created;
}

await run(async ({ backend, browser, report }) => {
  const opts = options();
  for (const view of opts.views) {
    // 每種視圖各自建立一組乾淨的 6 個會話，確保真實批准前後狀態互不干擾。
    const seeded = await seedSixSessions(backend);
    const ids = seeded.map((s) => s.id);
    const activeId = ids[0];

    const page = await openApp(browser, backend, view, { hash: `#/s/${activeId}` });
    try {
      // 寫入 6 個已開啟的持久化標籤（模擬使用者已開好 6 個標籤頁，其中後面幾個尚未掛載，由 SessionDigests 按需讀尾段）。
      await page.evaluate(
        ({ tabIds, cur, dark }) => {
          const raw = localStorage.getItem('tap-code.app.prefs.json');
          const parsed = raw ? JSON.parse(raw) : {};
          parsed.themeVariant = dark ? 'dark' : 'light';
          parsed.lastSession = cur;
          parsed.tabs = { ids: tabIds, preview: null };
          if (parsed.workspaces && typeof parsed.workspaces === 'object') {
            for (const key of Object.keys(parsed.workspaces)) {
              parsed.workspaces[key] = {
                ...parsed.workspaces[key],
                lastSession: cur,
                tabs: { ids: tabIds, preview: null },
                tabPiles: null,
              };
            }
          }
          localStorage.setItem('tap-code.app.prefs.json', JSON.stringify(parsed));
        },
        { tabIds: ids, cur: activeId, dark: view.dark },
      );
      await page.reload();
      await page.waitForSelector('flutter-view', { timeout: 30000 });
      await sleep(1400);
      await enableSemantics(page);

      const check = (name, ok, detail = '') => {
        if (!report.check(view, name, ok, detail)) {
          throw new Error(`[${view.id}] 檢查失敗：${name}${detail ? `（${detail}）` : ''}`);
        }
      };
      const shoot = (name) => kitShoot(page, report, view, name);

      if (view.mobile) {
        const countBtn = await find(page, '总览全部标签页，共 6 个标签页', { role: 'switch', exact: true, timeout: 12000 });
        const btnH = countBtn ? countBtn.bottom - countBtn.top : 0;
        check('手機頂欄顯示 6 個標籤頁按鈕且高度 ≥ 42px', btnH >= 41.5, `height=${Math.round(btnH)}`);
        await shoot('00-topbar-entry');

        // 以頂欄下拉手勢打開總覽。
        await cdpSwipe(
          page,
          [
            { x: 195, y: 22 },
            { x: 195, y: 45 },
            { x: 195, y: 90 },
            { x: 195, y: 145 },
          ],
          { touch: true },
        );
        await sleep(500);
      } else {
        await click(page, view, '总览全部标签页', { role: 'switch', exact: true });
        await sleep(500);
      }

      await waitText(page, '6 个标签页', { timeout: 12000 });
      await waitText(page, '3 个待处理', { timeout: 12000 });
      // 等待未掛載標籤的尾段摘要經 SessionDigests 單線補齊。
      await waitText(page, '已处理：请核对安装与卸载脚本的退出码说明', { timeout: 15000 });
      // 核對短命令卡有「允许」，長命令截斷卡自動改為「打开处理」。
      const openHandleBtn = await find(page, '打开处理', { role: 'button', exact: true, timeout: 8000 });
      check('總覽同時顯示短命令「允许」與長命令截斷後的「打开处理」', Boolean(openHandleBtn));
      await shoot('01-overview');
      await shoot('06-long-command');

      const overviewCard = (title) => (n) =>
        n.role === 'button' && (n.label || '').startsWith(title) && (n.label || '').includes('项目 ');

      if (!view.mobile) {
        // 電腦：測試拖動中畫面、停留合併分組（待處理置頂）、向上快速拋出關閉與撤銷、以及輸入篩選。
        const card5 = await find(page, overviewCard('每周回归清单'));
        const card3 = await find(page, overviewCard('存储模式选择'));

        // 1) 拖動中截圖
        await page.mouse.move(card5.x, card5.y);
        await page.mouse.down();
        await page.mouse.move(card5.x - 90, card5.y - 45, { steps: 8 });
        await sleep(180);
        await shoot('03-dragging');

        // 2) 拖到待處理的「存储模式选择」卡片中心停留 > 140ms 放開 → 合併為同一疊放組，待處理卡置頂。
        await page.mouse.move(card3.x, card3.y, { steps: 10 });
        await sleep(240);
        await page.mouse.up();
        await sleep(450);

        const groupedNodes = await nodes(page);
        const groupedLabel = groupedNodes.some((n) => (n.label || '').includes('分组第'));
        check('停留 0.14 秒以上成功合併為分組且寫入語意', groupedLabel);
        await shoot('04-grouped');

        // 3) 將「整理部署命令参考」向上快速拋出關閉標籤，並點「撤销」還原。
        const card4 = await find(page, overviewCard('整理部署命令参考'));
        await cdpSwipe(page, [
          { x: card4.x, y: card4.y },
          { x: card4.x, y: card4.y - 24 },
          { x: card4.x, y: card4.y - 110 },
          { x: card4.x, y: card4.y - 220 },
        ]);
        await waitText(page, '5 个标签页', { timeout: 8000 });
        await waitText(page, '已关闭标签页「整理部署命令参考」，会话继续运行', { timeout: 8000 });
        const stillRunning = await backend.live(seeded[4].id);
        check('向上拋出關閉標籤後後端會話繼續運行', stillRunning?.status === 'running');

        await click(page, view, '撤销关闭标签页', { role: 'button', exact: true });
        await waitText(page, '6 个标签页', { timeout: 8000 });
        check('點擊底部「撤销」成功還原第 6 張標籤卡', true);

        // 4) 篩選標籤頁（打開時輸入框可篩選，不符合者轉淡）
        await fill(page, view, '筛选标签页', '发布前');
        await sleep(350);
        await shoot('05-filtered');
        await click(page, view, '清除筛选条件', { role: 'button', exact: true });
        await sleep(250);
      } else {
        // 手機：左滑關閉一張卡片並點擊底部「撤销」還原。
        const card4 = await find(page, overviewCard('整理部署命令参考'));
        await cdpSwipe(
          page,
          [
            { x: card4.x + 80, y: card4.y },
            { x: card4.x + 20, y: card4.y },
            { x: card4.x - 60, y: card4.y },
            { x: card4.x - 145, y: card4.y },
          ],
          { touch: true },
        );
        await waitText(page, '5 个标签页', { timeout: 8000 });
        await waitText(page, '已关闭标签页「整理部署命令参考」，会话继续运行', { timeout: 8000 });
        await click(page, view, '撤销关闭标签页', { role: 'button', exact: true });
        await waitText(page, '6 个标签页', { timeout: 8000 });
        check('手機左滑關閉標籤並以「撤销」成功還原', true);
      }

      // 在總覽卡片上直接點擊短命令卡的「允许」批准真實後端命令請求，確認待處理數由 3 降為 2 且後端審批已解除。
      await click(page, view, '允许', { role: 'button', exact: true });
      await until(
        '真實後端收到批准並解除 approval',
        async () => {
          const live = await backend.live(seeded[1].id);
          return live && !live.approval;
        },
        15000,
        250,
      );
      await waitText(page, '2 个待处理', { timeout: 12000 });
      check('卡片直接點擊「允许」已送達真實後端並更新待處理計數', true);
      await shoot('02-after-approve');
    } finally {
      await page.context().close();
      for (const id of ids) {
        await backend.api('POST', `/sessions/${id}/terminate`, {}).catch(() => {});
        await backend.api('DELETE', `/sessions/${id}`).catch(() => {});
      }
    }
  }
});
