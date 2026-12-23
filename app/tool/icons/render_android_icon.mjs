// 把 Android 自適應圖示的前景／背景 SVG 與傳統位圖兜底（windows_app_icon.svg）依各密度直接畫成 PNG，寫進
// app/android/app/src/main/res/mipmap-*dpi/；每個密度各自直接畫，不由大圖縮小。
// 用法：在本資料夾能找到 playwright 的地方執行 `node render_android_icon.mjs`。
import { chromium } from 'playwright';
import { mkdirSync, readFileSync } from 'node:fs';

const bgSvg = readFileSync(new URL('./android_app_icon_background.svg', import.meta.url), 'utf8');
const fgSvg = readFileSync(new URL('./android_app_icon_foreground.svg', import.meta.url), 'utf8');
const legacySvg = readFileSync(new URL('./windows_app_icon.svg', import.meta.url), 'utf8');

// 各密度尺寸：傳統圖示 48dp × 倍率；自適應圖示前景與背景 108dp × 倍率。
const densities = [
  { name: 'mdpi', legacy: 48, adaptive: 108 },
  { name: 'hdpi', legacy: 72, adaptive: 162 },
  { name: 'xhdpi', legacy: 96, adaptive: 216 },
  { name: 'xxhdpi', legacy: 144, adaptive: 324 },
  { name: 'xxxhdpi', legacy: 192, adaptive: 432 },
];

async function render(browser, svg, size, destUrl, omitBackground) {
  const page = await browser.newPage({ viewport: { width: size, height: size } });
  await page.setContent(
    `<html><body style="margin:0;background:transparent">${svg.replace('<svg ', `<svg width="${size}" height="${size}" `)}</body></html>`,
  );
  await page.screenshot({ path: destUrl.pathname, omitBackground });
  await page.close();
}

const browser = await chromium.launch();
try {
  for (const { name, legacy, adaptive } of densities) {
    const dir = new URL(`../../android/app/src/main/res/mipmap-${name}/`, import.meta.url);
    mkdirSync(dir, { recursive: true });
    await render(browser, bgSvg, adaptive, new URL('ic_launcher_background.png', dir), false);
    await render(browser, fgSvg, adaptive, new URL('ic_launcher_foreground.png', dir), true);
    await render(browser, legacySvg, legacy, new URL('ic_launcher.png', dir), true);
  }
} finally {
  await browser.close();
}
