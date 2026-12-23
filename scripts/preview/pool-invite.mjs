#!/usr/bin/env node
// 共享文件夹的「添加其他执行内核」預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// A（kit 開的那台，頁面連它）與 B（這裡另開的第二台）。每種畫面：
// 1. A3 詳情「添加执行内核」：沒有可追加的對象時給「生成配对码」「新建访问凭据」與本機網址；新建訪問凭据後顯示凭据並等待登記，
//    B 以這個訪問凭据添加 A 後自動出現在可追加清單。
// 2. A2 向導步驟 3 空狀態：兩個入口；「生成配对码」顯示配對碼與二維碼。
// 3. B 以配對碼添加 A（POST /servers）：A 的頁面出現認領與核對數字，按「数字一致，允许」後等待，B 登記後自動出現在清單裡。
// 4. A3 詳情：B 出現在可追加清單（「授权」），下方仍有「添加其他执行内核」。
// 每種畫面結束時在 A 刪除 B 的登記、在 B 刪除 A，下一種畫面重新從空狀態開始。
import fs from 'node:fs';
import path from 'node:path';
import { fill, find, nodes, openApp, openSettings, run, shoot, startBackend, until, waitText } from './kit.mjs';

const B_NAME = '第二台测试内核';

/// 節點所在捲動區的可見範圍（上下緣）：往上找有裁切（overflow 不是 visible）的祖先，取交集。
async function clipOf(page, node) {
  return page.evaluate(({ x, y }) => {
    const box = { top: 0, bottom: innerHeight };
    const hits = [...document.querySelectorAll('flt-semantics')].filter((el) => {
      const r = el.getBoundingClientRect();
      return Math.abs(r.left + r.width / 2 - x) < 0.5 && Math.abs(r.top + r.height / 2 - y) < 0.5;
    });
    for (let el = hits.at(-1)?.parentElement; el; el = el.parentElement) {
      const style = getComputedStyle(el);
      if (style.overflowY === 'visible' && style.overflowX === 'visible') continue;
      const r = el.getBoundingClientRect();
      box.top = Math.max(box.top, r.top);
      box.bottom = Math.min(box.bottom, r.bottom);
    }
    return box;
  }, { x: node.x, y: node.y });
}

/// 把節點捲進所在捲動區的可見範圍，傳回捲好後的節點。給了 [at]（0 是上緣、0.5 是正中）時捲到那附近（截圖用）；
/// 沒給時已經看得見就不捲（點擊用：剛捲完就點，可能只停下捲動而沒點到）。
async function scrollInto(page, target, { at, timeout = 10000, ...match } = {}) {
  await find(page, target, { timeout, ...match });
  for (let i = 0; i < 16; i++) {
    const node = await find(page, target, { timeout: 2000, ...match });
    const clip = await clipOf(page, node);
    const visible = node.y >= clip.top + 8 && node.y <= clip.bottom - 8;
    const want = clip.top + (clip.bottom - clip.top) * (at ?? 0.5);
    const edge = at !== undefined && at < 0.5 ? node.top : node.y;
    if (visible && (at === undefined || Math.abs(edge - want) <= 48)) return node;
    const mid = (clip.top + clip.bottom) / 2;
    await page.mouse.move(node.x, mid);
    await page.mouse.wheel(0, Math.max(-600, Math.min(600, edge - want)));
    await page.waitForTimeout(500);
    // 已經捲到底或捲到頂時位置不再變：在可見範圍內就算數。
    const after = await find(page, target, { timeout: 2000, ...match });
    if (Math.abs(after.y - node.y) < 1 && after.y >= clip.top + 8 && after.y <= clip.bottom - 8) return after;
  }
  throw new Error(`捲動 16 次後「${String(target)}」仍在對話框的可見範圍外`);
}

/// 點擊對話框裡的節點。電腦上設定與向導是置中的對話框：被捲動區裁掉的節點座標仍可能在視窗內，
/// 只照視窗判斷（kit 的 click）會點到對話框外而關掉對話框。先捲進節點所在捲動區的可見範圍再點。
async function tap(page, view, target, match = {}) {
  const node = await scrollInto(page, target, match);
  if (node.y > view.height) throw new Error(`「${String(target)}」在視窗外，已中止點擊`);
  if (node.disabled) throw new Error(`「${String(target)}」是停用的，沒有點`);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
  return node;
}

await run(async ({ backend: a, browser, report, opts, eachView }) => {
  const b = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
  try {
    await b.api('PUT', '/system/identity', { name: B_NAME });
    const bInfo = await b.api('GET', '/info');
    const bId = bInfo.backendId;
    report.check('', 'B 執行內核已開啟共享文件夹', bInfo.capabilities?.kernelPool === true);

    // 詳情頁要有一個已有的共享；向導另用一個資料夾。
    await a.api('POST', '/pool/shares', {
      path: a.dirs.project,
      name: 'demo',
      excludes: [],
      peers: [],
      useGitignore: true,
    });
    const wizardDir = path.join(a.root, 'wizard-proj');
    fs.mkdirSync(wizardDir, { recursive: true });
    fs.writeFileSync(path.join(wizardDir, 'README.md'), '# wizard\n');

    const peers = async () => (await a.api('GET', '/pool/peers')).peers ?? [];

    /// 回到空狀態：先在 B 刪除 A（B 不再登記），再在 A 刪除 B 的登記。
    async function reset() {
      const servers = await b.api('GET', '/servers');
      for (const item of Array.isArray(servers) ? servers : []) {
        await b.api('DELETE', `/servers/${encodeURIComponent(item.id)}`).catch(() => {});
      }
      for (const peer of await peers()) {
        await a.api('DELETE', `/pool/peers/${encodeURIComponent(peer.backendId)}`).catch(() => {});
      }
    }

    /// 打開「共享文件夹」（手機上從分類清單進去）。
    /// 分類要等 /info 讀到 kernelPool 才出現：照按鈕等，不讓它先點到外層的容器。
    async function openPool(page, view) {
      await openSettings(page, view);
      await tap(page, view, '共享文件夹', { role: 'button', timeout: 20000 });
      await waitText(page, '本机共享出去', { timeout: 20000 });
    }

    await eachView(async ({ page, view, shoot: snap, check }) => {
      // 每種畫面從空狀態開始（上一種畫面中途失敗時也一樣）。
      await reset();
      check('A 尚無已登記的執行內核', (await peers()).length === 0, JSON.stringify(await peers()));

      // 1. 詳情頁「添加执行内核」
      await openPool(page, view);
      await tap(page, view, 'demo');
      await waitText(page, '已授权的执行内核');
      await tap(page, view, '添加执行内核');
      await waitText(page, '没有可追加的已登记执行内核');
      check('詳情頁空狀態有「生成配对码」', !!(await find(page, '生成配对码', { role: 'button', timeout: 3000 }).catch(() => null)));
      check('詳情頁空狀態有「新建访问凭据」', !!(await find(page, '新建访问凭据', { role: 'button', timeout: 3000 }).catch(() => null)));
      // 網址本身是可選取的文字（不在讀屏標籤裡），照截圖看；這裡只確認那一欄在。
      check('詳情頁有「本机网址」', !!(await find(page, '本机网址', { timeout: 3000 }).catch(() => null)));
      await scrollInto(page, '没有可追加的已登记执行内核', { at: 0.05 });
      await snap('detail-add');
      await tap(page, view, '新建访问凭据', { role: 'button' });
      await waitText(page, '例如：办公室的执行内核', { timeout: 5000 }).catch(() => {});
      await tap(page, view, '新建访问凭据', { role: 'button' });
      await waitText(page, '正在等待对方添加本机并完成登记');
      check('新建访问凭据後寫明已新建並等待登記', !!(await find(page, '已新建访问凭据「共享文件夹」', { timeout: 3000 }).catch(() => null)));
      await scrollInto(page, '没有可追加的已登记执行内核', { at: 0.05 });
      await snap('detail-token');

      // B 以剛建的訪問凭据添加 A：後端換成獨立裝置並自動登記，A 的頁面照輪詢讀到。
      const tokens = await a.api('GET', '/tokens');
      const made = (Array.isArray(tokens) ? tokens : []).filter((t) => t.label === '共享文件夹').at(-1);
      const secret = made ? (await a.api('GET', `/tokens/${encodeURIComponent(made.id)}/secret`)).token : '';
      check('取得剛建的訪問凭据', !!secret);
      await b.api('POST', '/servers', { url: a.url, token: secret });
      const tokenStarted = Date.now();
      await waitText(page, `「${B_NAME}」已登记，点击「授权」即可访问此共享文件夹。`, { timeout: 60000 });
      check('B 以訪問凭据添加後自動出現在可追加清單', true, `${Math.round((Date.now() - tokenStarted) / 1000)} 秒`);
      await scrollInto(page, '授权', { role: 'button', at: 0.2 });
      await snap('detail-token-arrived');
      await reset();

      // 2. 向導步驟 3（另開一頁，從總覽開始）
      const wiz = await openApp(browser, a, view);
      try {
        await openPool(wiz, view);
        await tap(wiz, view, '共享本地文件夹');
        await waitText(wiz, '本机文件夹路径');
        await fill(wiz, view, '本机文件夹路径', wizardDir);
        await tap(wiz, view, '下一步：预览共享内容', { role: 'button' });
        await waitText(wiz, '共享前请了解历史记录边界', { timeout: 20000 }).catch(() => {});
        await tap(wiz, view, '我已了解对方可读取共享后的可达历史，且新增排除规则无法撤回历史内容');
        await tap(wiz, view, '下一步：选择执行内核', { role: 'button' });
        await waitText(wiz, '尚未登记其他执行内核');
        // 測試後端聽在 127.0.0.1：本機網址下方要提醒對方換一個連得到的位址。
        check(
          '本機網址只有本機連得到時提醒',
          !!(await find(wiz, '此网址仅限本机访问', { timeout: 3000 }).catch(() => null)),
          a.url,
        );
        await shoot(wiz, report, view, 'wizard-empty');

        await tap(wiz, view, '生成配对码', { role: 'button' });
        const codeNode = await until('配對碼出現', async () =>
          (await nodes(wiz)).find((n) => /^配对码 [A-Z0-9]{4}-[A-Z0-9]{4}$/.test(n.label)),
        );
        const code = codeNode.label.replace(/^配对码 /, '');
        check('顯示配對碼', /^[A-Z0-9]{4}-[A-Z0-9]{4}$/.test(code), code);
        check('顯示二維碼', !!(await find(wiz, '本机的配对二维码', { timeout: 3000 }).catch(() => null)));
        await scrollInto(wiz, '尚未登记其他执行内核', { at: 0.05 });
        await shoot(wiz, report, view, 'wizard-pairing');

        // 3. B 以配對碼添加 A，A 核對並允許。
        const added = await b.api('POST', '/servers', { url: a.url, code });
        const check4 = added.pairing?.check ?? '';
        await waitText(wiz, '请求添加本机', { timeout: 20000 });
        check('A 頁面的核對數字與 B 一致', (await nodes(wiz)).some((n) => check4 && n.label.includes(check4)), check4);
        await scrollInto(wiz, '请求添加本机', { at: 0.3 });
        await shoot(wiz, report, view, 'wizard-claim');
        await tap(wiz, view, '数字一致，允许', { role: 'button' });
        await waitText(wiz, '正在等待对方添加本机并完成登记', { timeout: 10000 }).catch(() => {});
        const started = Date.now();
        await waitText(wiz, `「${B_NAME}」已登记，请在上方勾选。`, { timeout: 60000 });
        check('B 登記後自動出現在可選清單', true, `${Math.round((Date.now() - started) / 1000)} 秒`);
        check('清單裡有 B 的核取框', !!(await find(wiz, B_NAME, { role: 'checkbox', timeout: 3000 }).catch(() => null)));
        check('A 已登記 B', (await peers()).some((p) => p.backendId === bId));
        await scrollInto(wiz, '选择授权的执行内核', { at: 0.05 });
        await shoot(wiz, report, view, 'wizard-arrived');
      } finally {
        await wiz.context().close().catch(() => {});
      }

      // 4. 詳情頁：B 出現在可追加清單
      const detail = await openApp(browser, a, view);
      try {
        await openPool(detail, view);
        await tap(detail, view, 'demo');
        await waitText(detail, '已授权的执行内核');
        await tap(detail, view, '添加执行内核');
        await waitText(detail, '添加其他执行内核');
        check('詳情頁列出可授權的 B', !!(await find(detail, '授权', { role: 'button', timeout: 3000 }).catch(() => null)));
        await scrollInto(detail, '授权', { role: 'button', at: 0.2 });
        await shoot(detail, report, view, 'detail-available');
      } finally {
        await detail.context().close().catch(() => {});
      }
    });
    await reset();
  } finally {
    await b.stop().catch(() => {});
    const left = b.leftovers();
    report.check('', '收尾：第二台測試後端已結束', left.length === 0, left.join('；'));
    b.cleanup();
  }
});
