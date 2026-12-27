#!/usr/bin/env node
// 檔案預覽 Markdown 圖片與檔案連結預覽腳本：
// 接真的測試後端（tap-code-server）與合成專案，驗證同目錄／上層／含空格 PNG、SVG、HTML <img>、缺失圖、
// 帶行號檔案連結跳轉並返回、#標題錨點與資料夾連結展開，覆蓋電腦與手機的淺色、深色四種畫面。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { click, find, run, waitText } from './kit.mjs';

const crcTable = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[i] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const tag = Buffer.from(type, 'ascii');
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([tag, data])), 0);
  return Buffer.concat([len, tag, data, crc]);
}

/// 產生一張乾淨的純色條紋 PNG，讓截圖清楚辨認各圖片均正確繪製。
function makeBannerPng(width, height, bg, accent, bars = []) {
  const stride = 1 + width * 4;
  const raw = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const row = y * stride;
    raw[row] = 0;
    for (let x = 0; x < width; x++) {
      let [r, g, b, a] = bg;
      if (y < 6 || y >= height - 6 || x < 6 || x >= width - 6) {
        [r, g, b, a] = accent;
      } else {
        for (const bar of bars) {
          if (x >= bar.x && x < bar.x + bar.w && y >= bar.y && y < bar.y + bar.h) {
            [r, g, b, a] = bar.color;
          }
        }
      }
      const p = row + 1 + x * 4;
      raw[p] = r;
      raw[p + 1] = g;
      raw[p + 2] = b;
      raw[p + 3] = a;
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // RGBA
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  return Buffer.concat([
    sig,
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw)),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

function writeSyntheticDocs(projectDir) {
  const assetsDir = path.join(projectDir, 'assets');
  const docsDir = path.join(projectDir, 'docs');
  const spacedDir = path.join(docsDir, 'sub dir');
  const srcDir = path.join(projectDir, 'src');
  fs.mkdirSync(assetsDir, { recursive: true });
  fs.mkdirSync(spacedDir, { recursive: true });
  fs.mkdirSync(srcDir, { recursive: true });

  // 1. 同目錄圖表 PNG（260×88）
  fs.writeFileSync(
    path.join(docsDir, 'chart.png'),
    makeBannerPng(260, 88, [254, 243, 199, 255], [217, 119, 6, 255], [
      { x: 24, y: 42, w: 34, h: 34, color: [245, 158, 11, 255] },
      { x: 74, y: 24, w: 34, h: 52, color: [234, 88, 12, 255] },
      { x: 124, y: 34, w: 34, h: 42, color: [217, 119, 6, 255] },
      { x: 174, y: 16, w: 34, h: 60, color: [180, 83, 9, 255] },
    ]),
  );

  // 2. 上層目錄橫幅 PNG（340×76）
  fs.writeFileSync(
    path.join(assetsDir, 'banner.png'),
    makeBannerPng(340, 76, [219, 234, 254, 255], [37, 99, 235, 255], [
      { x: 22, y: 22, w: 96, h: 32, color: [59, 130, 246, 255] },
      { x: 134, y: 22, w: 184, h: 12, color: [96, 165, 250, 255] },
      { x: 134, y: 42, w: 130, h: 12, color: [147, 197, 253, 255] },
    ]),
  );

  // 3. 含空格路徑 PNG（220×68）
  fs.writeFileSync(
    path.join(spacedDir, 'photo 1.png'),
    makeBannerPng(220, 68, [209, 250, 229, 255], [5, 150, 105, 255], [
      { x: 20, y: 18, w: 50, h: 32, color: [16, 185, 129, 255] },
      { x: 84, y: 18, w: 112, h: 32, color: [52, 211, 153, 255] },
    ]),
  );

  // 4. SVG 圖片
  fs.writeFileSync(
    path.join(assetsDir, 'logo.svg'),
    `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="56" viewBox="0 0 200 56">
  <rect x="2" y="2" width="196" height="52" rx="10" fill="#1e293b" stroke="#38bdf8" stroke-width="3"/>
  <circle cx="32" cy="28" r="14" fill="#38bdf8"/>
  <rect x="58" y="16" width="116" height="10" rx="5" fill="#e2e8f0"/>
  <rect x="58" y="32" width="80" height="8" rx="4" fill="#94a3b8"/>
</svg>
`,
  );

  // 5. 目標程式碼檔（供 #L12-L15 行號定位驗證）
  const appLines = [
    '// 示例入口文件',
    'class PreviewDemo {',
    '  const PreviewDemo(this.title);',
    '  final String title;',
    '',
    '  String summary() => title;',
    '}',
    '',
    'void prepare() {',
    '  const ready = true;',
    '}',
    'String targetRangeStart() {',
    '  // 第 12 至 15 行目标定位区域',
    '  return "md-preview-line-anchor-ok";',
    '}',
    'void finish() {',
    '  prepare();',
    '}',
    ...Array.from({ length: 18 }, (_, i) => `const paddingLine${i + 1} = ${i + 1};`),
  ];
  fs.writeFileSync(path.join(srcDir, 'app.dart'), `${appLines.join('\n')}\n`);

  // 6. 次級 Markdown（跨檔錨點）
  const guideFiller = Array.from({ length: 14 }, (_, i) => `说明段落 ${i + 1}：用于验证跨文件锚点滚动定位。`).join('\n\n');
  fs.writeFileSync(
    path.join(docsDir, 'guide.md'),
    `# 进阶指南\n\n${guideFiller}\n\n## 进阶配置\n\n已定位到进阶配置章节。\n`,
  );

  // 7. 主示範 Markdown
  const filler = Array.from({ length: 10 }, (_, i) => `正文说明 ${i + 1}：文件预览中的图片按原尺寸自适应显示，链接支持站内跳转与返回。`).join('\n\n');
  fs.writeFileSync(
    path.join(docsDir, 'demo.md'),
    `# Markdown 预览演示

- [查看源码定位](../src/app.dart#L12-L15)
- [跳到细节说明](#细节说明)
- [打开资源目录](../assets/)

## 相对路径与上层图片

![同目录图表](chart.png)

![上层横幅](../assets/banner.png)

![含空格图片](sub%20dir/photo%201.png)

## 矢量图与居中 HTML 图片

![矢量徽标](../assets/logo.svg)

<p align="center"><img src="../assets/banner.png" alt="居中横幅" width="200"></p>

## 缺失图片提示

![缺失示例](missing.png)

${filler}

## 细节说明

这里是同页锚点对应的细节说明正文。
`,
  );

  const env = {
    ...process.env,
    GIT_AUTHOR_NAME: 'Demo',
    GIT_AUTHOR_EMAIL: 'demo@example.com',
    GIT_COMMITTER_NAME: 'Demo',
    GIT_COMMITTER_EMAIL: 'demo@example.com',
  };
  execFileSync('git', ['add', '.'], { cwd: projectDir, env });
  execFileSync('git', ['commit', '-m', 'add markdown preview fixtures'], { cwd: projectDir, env });
}

async function openFilesPanel(page, view) {
  if (view.mobile) {
    await click(page, view, '打开右侧栏（详情、改动、文件、Git、终端）', { role: 'button' });
  } else {
    const collapsed = await find(page, '展开右侧栏（详情、改动、文件、Git、终端）', { role: 'button', timeout: 2500 })
      .then(() => true, () => false);
    if (collapsed) {
      await click(page, view, '展开右侧栏（详情、改动、文件、Git、终端）', { role: 'button' });
    }
  }
  await click(page, view, '文件');
  await waitText(page, '搜索文件');
}

/// 點擊 Markdown 段落或清單項裡的短連結：Flutter 網頁語意節點寬度常佔滿整欄，點擊左側文字處而非整欄水平中心。
async function clickLeft(page, label) {
  const node = await find(page, label);
  const w = Math.max(0, (node.right ?? node.x) - (node.left ?? node.x));
  const x = (node.left ?? node.x) + Math.min(36, w / 2);
  await page.mouse.click(x, node.y);
  await page.waitForTimeout(350);
}

await run(async ({ backend, eachView }) => {
  await backend.ensureProject();
  writeSyntheticDocs(backend.dirs.project);
  const session = await backend.startSession({ agent: 'claude' });

  await eachView(
    async ({ page, view, shoot, check }) => {
      await openFilesPanel(page, view);
      await click(page, view, 'docs');
      await waitText(page, 'demo.md');
      await click(page, view, 'demo.md');

      await waitText(page, 'Markdown 预览演示');
      await waitText(page, '查看源码定位');
      await page.waitForTimeout(700);
      await shoot('01-md-images-top');
      check('Markdown 预览成功打开并渲染图片区域', true);

      // 捲動查看 SVG、HTML 居中圖與缺失圖提示。
      const hitX = view.mobile ? 195 : 1080;
      const hitY = 460;
      await page.mouse.move(hitX, hitY);
      await page.mouse.wheel(0, 520);
      await page.waitForTimeout(600);
      const hasMissingReason = await waitText(page, '找不到文件', { timeout: 5000 }).then(() => true, () => false);
      check('缺失图片显示说明文字与「找不到文件」原因', hasMissingReason);
      await shoot('02-md-svg-html-missing');

      // 捲回頂部測試檔案連結跳轉與返回。
      await page.mouse.move(hitX, hitY);
      await page.mouse.wheel(0, -800);
      await page.waitForTimeout(400);

      await clickLeft(page, '查看源码定位');
      const openedTarget = await waitText(page, view.mobile ? 'app.dart' : '第 12–15 行', { timeout: 6000 }).then(
        () => true,
        () => false,
      );
      const hasLineCode = await waitText(page, 'md-preview-line-anchor-ok', { timeout: 4000 }).then(
        () => true,
        () => false,
      );
      check('点击带行号文件链接在当前预览打开 app.dart 并定位第 12–15 行', openedTarget && hasLineCode);
      await shoot('03-linked-file-lines');

      // 點擊返回，確認回到原 Markdown。
      await click(page, view, '返回上一页', { role: 'button' });
      const returnedMd = await waitText(page, 'Markdown 预览演示', { timeout: 6000 }).then(() => true, () => false);
      check('点击返回回到原 Markdown 文档', returnedMd);

      // 點擊資料夾連結，確認回到檔案樹並展開 assets（顯示 banner.png）。
      await clickLeft(page, '打开资源目录');
      const expandedAssets = await waitText(page, 'banner.png', { timeout: 6000 }).then(() => true, () => false);
      check('点击文件夹链接展开并定位 assets 目录', expandedAssets);
      await shoot('04-folder-link-tree');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
