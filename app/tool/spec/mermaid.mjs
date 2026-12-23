// 「图表与公式」插件的 Mermaid 網頁端參考圖：用網頁端插件那一版 mermaid（node_modules/mermaid）照插件的設定（securityLevel
// strict、深淺色各用 default 與 dark、不加陰影、不用 HTML 標籤）畫 test/markdown_plugins_test.dart 的兩張圖，放在跟對話裡
// 一樣的卡片上（內距 12、圓角 10、1 的框），手機寬度、1 倍，跟 Flutter 的 goldens/markdown_mermaid_*.png 比。
// 用法（在 repo 根目錄）：
//   NODE_PATH=<有 playwright 與 mermaid 的 node_modules> scripts/limit.sh -- node app/tool/spec/mermaid.mjs [light|dark]
// 輸出在 $PREVIEW_DIR/spec/mermaid-<深淺>.png（預設 /var/tmp/tap-preview/flutter/spec/）。
import { createRequire } from 'node:module';
import { mkdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const modules = process.env.NODE_PATH ?? join(process.cwd(), 'node_modules');
const require = createRequire(join(modules, 'x.js'));
const { chromium } = require('playwright');
const scheme = process.argv[2] ?? 'light';
const out = join(process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter', 'spec');
mkdirSync(out, { recursive: true });

// 跟測試裡的 _flow、_sequence 同一份。
const flow = 'graph TD\n  A[收到需求] --> B{要改接口吗}\n  B -->|是| C[先改后端]\n  B -->|否| D[只改页面]\n  C --> E[两边一起测试]\n  D --> E';
const sequence = 'sequenceDiagram\n  participant 手机\n  participant 后端\n  手机->>后端: 发送消息\n  后端-->>手机: 回复';
const dark = scheme === 'dark';
const html = `<!doctype html><html><head><meta charset="utf-8"><style>
body { margin: 0; width: 378px; background: ${dark ? '#09090b' : '#ffffff'}; color: ${dark ? '#fafafa' : '#090910'};
  font: 14px/1.6 'Noto Sans CJK SC', sans-serif; }
p { margin: 0 0 9.8px; }
.figure { padding: 12px; border-radius: 10px; border: 1px solid ${dark ? '#27272a' : '#e5e5e7'}; margin-bottom: 9.8px; }
.figure svg { display: block; max-width: 100%; height: auto; margin: 0 auto; }
</style></head><body><p>流程：</p><div class="figure" id="a"></div><p>时序：</p><div class="figure" id="b"></div></body></html>`;

const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'] });
try {
  const page = await browser.newPage({ viewport: { width: 378, height: 900 }, deviceScaleFactor: 1 });
  await page.setContent(html);
  await page.addScriptTag({ content: readFileSync(require.resolve('mermaid/dist/mermaid.min.js'), 'utf8') });
  await page.evaluate(
    async ({ flow, sequence, dark }) => {
      const engine = window.mermaid;
      engine.initialize({
        startOnLoad: false,
        securityLevel: 'strict',
        suppressErrorRendering: true,
        theme: dark ? 'dark' : 'default',
        themeVariables: { dropShadow: 'none' },
        fontFamily: "'Noto Sans CJK SC', sans-serif",
        htmlLabels: false,
        flowchart: { htmlLabels: false },
      });
      document.getElementById('a').innerHTML = (await engine.render('m1', flow)).svg;
      document.getElementById('b').innerHTML = (await engine.render('m2', sequence)).svg;
    },
    { flow, sequence, dark },
  );
  const file = join(out, `mermaid-${scheme}.png`);
  await page.locator('body').screenshot({ path: file });
  console.log(file);
} finally {
  await browser.close();
}
