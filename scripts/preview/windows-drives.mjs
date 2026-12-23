#!/usr/bin/env node
// Windows 執行內核上選其他磁碟的資料夾（電腦 1280×860／手機 390×844 × 淺色／深色）。後端要真的 Windows 執行內核，
// 而且有第二個 NTFS 磁碟：本腳本不開測試後端，以 --url、--token 指向已經開好的那一台（例如遠端或虛擬機裡的 Windows
// 執行內核經 ssh -L 轉出來的埠）。每種畫面：
// 1. 共享文件夹 → 共享本地文件夹 → 浏览… → 浏览目录：瀏覽器上方有「磁盘」一列，正在瀏覽的磁碟亮著。
// 2. 點 D 盤：列出 D 盤的子資料夾；進入 --folder 的上一層，點進 --folder 後按「选这个」。
// 3. 下一步：後端讀得到 D 盤的資料夾（預覽有檔案數），沒有「请提供文件夹的绝对路径」。
// 用法：node scripts/preview/windows-drives.mjs --url http://127.0.0.1:13901 --token <憑據> --folder 'D:\demo\site' --out <目錄>
import { find, loadPlaywright, openApp, openSettings, options, Report, screenText, shoot, waitText } from './kit.mjs';

const argv = process.argv.slice(2);
const arg = (name) => {
  const at = argv.indexOf(`--${name}`);
  return at >= 0 ? argv[at + 1] : undefined;
};
const url = arg('url');
const token = arg('token');
const folder = arg('folder');
if (!url || !token || !folder) {
  console.error('用法：windows-drives.mjs --url <執行內核網址> --token <訪問憑據> --folder <D 盤上的資料夾> --out <目錄>');
  process.exit(2);
}
const parts = folder.split(/[\\/]+/).filter(Boolean);
const drive = parts[0].toUpperCase();
const opts = options();
const report = new Report(opts.out);
const { chromium } = loadPlaywright();
const browser = await chromium.launch();

/// 電腦上的向導是置中的對話框：先把節點捲進可見範圍再點（照 pool-invite.mjs 的做法，捲不到時丟錯）。固定在底欄的按鈕
/// 捲動時位置不變：已在視窗內就直接點。
async function tap(page, view, target, match = {}) {
  let last;
  for (let i = 0; i < 12; i++) {
    const node = await find(page, target, match);
    const pinned = last !== undefined && node.y === last && node.y > 0 && node.y < view.height;
    last = node.y;
    if ((node.y > 40 && node.y < view.height - 40) || pinned) {
      if (node.disabled) throw new Error(`「${target}」是停用的，沒有點`);
      await page.mouse.click(node.x, node.y);
      await page.waitForTimeout(400);
      return node;
    }
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, Math.max(-500, Math.min(500, node.y - view.height / 2)));
    await page.waitForTimeout(400);
  }
  throw new Error(`捲動 12 次後「${target}」仍在視窗外`);
}

try {
  for (const view of opts.views) {
    const page = await openApp(browser, { url, token }, view);
    try {
      await openSettings(page, view);
      await tap(page, view, '共享文件夹', { role: 'button', timeout: 20000 });
      await tap(page, view, '共享本地文件夹', { role: 'button' });
      await tap(page, view, '浏览…', { role: 'button', exact: true });
      await tap(page, view, '浏览目录', { role: 'button', exact: true });
      await find(page, '磁盘', { timeout: 15000 });
      const drives = await find(page, drive, { role: 'button', exact: true, timeout: 15000 }).catch(() => null);
      report.check(view.id, `瀏覽時有「磁盘」一列，含 ${drive}`, Boolean(drives));
      await shoot(page, report, view, '1-drives');

      await tap(page, view, drive, { role: 'button', exact: true });
      // 從磁碟根目錄逐層點進 --folder。
      for (const part of parts.slice(1)) {
        await waitText(page, part, { timeout: 15000 });
        await tap(page, view, part, { exact: true });
      }
      const text = await screenText(page);
      report.check(view.id, `已瀏覽到 ${folder}`, text.includes(folder), text.slice(0, 300));
      await shoot(page, report, view, '2-folder');

      await tap(page, view, '选这个', { role: 'button', exact: true });
      await tap(page, view, '下一步：预览共享内容', { role: 'button' });
      await waitText(page, '共享规模', { timeout: 30000 }).catch(() => null);
      const after = await screenText(page);
      report.check(view.id, '路徑檢查認得 D 盤的絕對路徑', !after.includes('请提供文件夹的绝对路径'));
      report.check(view.id, '後端讀得到 D 盤的資料夾並列出預覽', after.includes('共享规模'), after.slice(0, 300));
      await shoot(page, report, view, '3-preview');
    } catch (error) {
      report.check(view.id, '流程', false, String(error?.message ?? error));
      await shoot(page, report, view, 'error').catch(() => {});
    } finally {
      await page.context().close();
    }
  }
} finally {
  await browser.close();
  report.write();
}
process.exit(report.failed ? 1 : 0);
