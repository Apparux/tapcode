// 把 macos_app_icon.svg 依各尺寸畫成透明底的 PNG，寫進 macOS 的 AppIcon.appiconset；每個尺寸各自直接畫，不由大圖縮小。
// 用法：在本資料夾能找到 playwright 的地方執行 `node render_macos_icon.mjs`。
import { chromium } from 'playwright';
import { readFileSync } from 'node:fs';
const svg = readFileSync(new URL('./macos_app_icon.svg', import.meta.url), 'utf8');
const browser = await chromium.launch();
for (const size of [16, 32, 64, 128, 256, 512, 1024]) {
  const page = await browser.newPage({ viewport: { width: size, height: size } });
  await page.setContent(`<html><body style="margin:0;background:transparent">${svg.replace('<svg ', `<svg width="${size}" height="${size}" `)}</body></html>`);
  await page.screenshot({ path: new URL(`../../macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_${size}.png`, import.meta.url).pathname, omitBackground: true });
  await page.close();
}
await browser.close();
