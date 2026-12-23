// 把 windows_app_icon.svg 依各尺寸畫成透明底的 PNG，打包成 Windows 的 app_icon.ico；每個尺寸各自直接畫，不由大圖縮小。
// Windows 的圖示沒有 macOS 那圈留白與外陰影，主體幾乎貼滿畫布，小尺寸才看得清楚。
// 用法：在本資料夾能找到 playwright 的地方執行 `node render_windows_icon.mjs`。
import { chromium } from 'playwright';
import { readFileSync, writeFileSync } from 'node:fs';
const svg = readFileSync(new URL('./windows_app_icon.svg', import.meta.url), 'utf8');
// 檔案總管、工作列與標題列會用到的尺寸（含 125%、150% 縮放）。
const sizes = [16, 20, 24, 32, 40, 48, 64, 256];
const browser = await chromium.launch();
const images = [];
for (const size of sizes) {
  const page = await browser.newPage({ viewport: { width: size, height: size } });
  await page.setContent(`<html><body style="margin:0;background:transparent">${svg.replace('<svg ', `<svg width="${size}" height="${size}" `)}</body></html>`);
  images.push({ size, png: await page.screenshot({ omitBackground: true }) });
  await page.close();
}
await browser.close();
// ICO 檔頭：保留欄、類型 1（圖示）、張數；每張 16 位元組的目錄項，256 寫成 0；內容直接放 PNG（Windows Vista 起支援）。
const header = Buffer.alloc(6 + 16 * images.length);
header.writeUInt16LE(0, 0);
header.writeUInt16LE(1, 2);
header.writeUInt16LE(images.length, 4);
let offset = header.length;
images.forEach(({ size, png }, i) => {
  const at = 6 + 16 * i;
  header.writeUInt8(size >= 256 ? 0 : size, at);
  header.writeUInt8(size >= 256 ? 0 : size, at + 1);
  header.writeUInt8(0, at + 2);
  header.writeUInt8(0, at + 3);
  header.writeUInt16LE(1, at + 4);
  header.writeUInt16LE(32, at + 6);
  header.writeUInt32LE(png.length, at + 8);
  header.writeUInt32LE(offset, at + 12);
  offset += png.length;
});
writeFileSync(new URL('../../windows/runner/resources/app_icon.ico', import.meta.url), Buffer.concat([header, ...images.map((image) => image.png)]));
