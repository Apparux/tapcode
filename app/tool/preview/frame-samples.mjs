// 右側欄「文件」預覽網頁與 PDF 的範例檔（pages/session/files_panel.dart 的框）：放進另開的測試後端的專案，量網頁端
// （measure.mjs 的 frame 情境）與在模擬器上驗收用。
// - report.html：標題、表格、同一目錄的連結（docs/guide.html）、外部連結、新視窗的連結、跑腳本的按鈕（alert）、寫出這一頁
//   的來源（self.origin）與能不能用本機儲存（沙盒裡來源是 null、localStorage 用不了），底下一段很長的內容（捲動）。
// - redirect.html：一載入就自己跳到外部網址（App 裡沒有點擊的跳轉不交給瀏覽器，停在這一頁）。
// - report.pdf：兩頁的 PDF（手寫的最小 PDF，只用內建的 Helvetica）。
// - form.html：一行的輸入框與多行的輸入框（框裡的鍵盤是 WebView 的：App 不另加「收起键盘」那一列），打的字寫在下面。
// 用法：node app/tool/preview/frame-samples.mjs <專案資料夾>（例如 $PREVIEW_DIR/p）
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const root = process.argv[2];
if (!root) {
  console.error('用法：node frame-samples.mjs <專案資料夾>');
  process.exit(2);
}

const report = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>部署报告</title>
<style>
  body { margin: 16px; font: 15px/1.6 system-ui, -apple-system, "PingFang SC", sans-serif; color: #1f2328; }
  h1 { margin: 0 0 8px; font-size: 22px; }
  .ok { color: #1a7f37; font-weight: 600; }
  table { border-collapse: collapse; margin: 8px 0 12px; }
  td, th { padding: 4px 10px; border: 1px solid #d0d7de; text-align: left; }
  button { font: inherit; padding: 6px 12px; }
  .tall { height: 1600px; margin-top: 16px; padding: 12px; background: linear-gradient(#f6f8fa, #dbe7ff); }
</style>
</head>
<body>
<h1>部署报告</h1>
<p>构建：<span class="ok">通过</span>（共 128 项测试）</p>
<table>
  <tr><th>步骤</th><th>用时</th></tr>
  <tr><td>编译</td><td>42 秒</td></tr>
  <tr><td>测试</td><td>1 分 8 秒</td></tr>
</table>
<p><a id="guide" href="docs/guide.html">同一目录的说明</a></p>
<p><a id="outside" href="https://example.com/">外部链接 example.com</a></p>
<p><a id="popup" href="https://example.org/" target="_blank">新窗口打开 example.org</a></p>
<p><button id="alert" onclick="alert('脚本可以运行')">运行脚本</button></p>
<p id="facts"></p>
<div class="tall">下面是很长的内容，用来验收捲動。</div>
<script>
  const storage = (() => { try { localStorage.setItem('probe', '1'); return '可用'; } catch (error) { return '不可用'; } })();
  document.getElementById('facts').textContent = '来源：' + self.origin + '；本地存储：' + storage;
</script>
</body>
</html>
`;

const guide = `<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>说明</title></head>
<body style="margin:16px;font:15px/1.6 system-ui,sans-serif">
<h1 style="font-size:20px">说明</h1>
<p>这一页与报告在同一目录。</p>
<p><a href="../report.html">返回报告</a></p>
</body>
</html>
`;

const redirect = `<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>自动跳转</title></head>
<body style="margin:16px;font:15px/1.6 system-ui,sans-serif">
<p>这一页载入后会自动跳转到 example.com。</p>
<script>setTimeout(() => { location.href = 'https://example.com/'; }, 300);</script>
</body>
</html>
`;

/** 兩頁、只用內建字型的最小 PDF：照順序寫物件，最後算出每個物件的位移寫進 xref。 */
function pdf(pages) {
  const objects = [];
  // 物件編號從 1 起：push 傳回新的長度，正好是這個物件的編號。
  const add = (text) => objects.push(text);
  const catalog = add('');
  const tree = add('');
  const font = add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  const kids = [];
  for (const [index, lines] of pages.entries()) {
    const body = [
      'BT /F1 28 Tf 72 720 Td',
      `(${lines[0]}) Tj`,
      '/F1 14 Tf 0 -36 Td',
      ...lines.slice(1).map((line) => `(${line}) Tj 0 -22 Td`),
      'ET',
      `0.85 0.9 1 rg 72 120 468 ${200 - index * 60} re f`,
    ].join('\n');
    const content = add(`<< /Length ${Buffer.byteLength(body)} >>\nstream\n${body}\nendstream`);
    kids.push(
      add(
        `<< /Type /Page /Parent ${tree} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 ${font} 0 R >> >> /Contents ${content} 0 R >>`,
      ),
    );
  }
  objects[catalog - 1] = `<< /Type /Catalog /Pages ${tree} 0 R >>`;
  objects[tree - 1] = `<< /Type /Pages /Kids [${kids.map((kid) => `${kid} 0 R`).join(' ')}] /Count ${kids.length} >>`;
  let out = '%PDF-1.4\n';
  const offsets = [];
  for (const [index, text] of objects.entries()) {
    offsets.push(Buffer.byteLength(out));
    out += `${index + 1} 0 obj\n${text}\nendobj\n`;
  }
  const xref = Buffer.byteLength(out);
  out += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`;
  for (const offset of offsets) out += `${String(offset).padStart(10, '0')} 00000 n \n`;
  out += `trailer\n<< /Size ${objects.length + 1} /Root ${catalog} 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return out;
}
const form = `<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>表单</title></head>
<body style="margin:16px;font:15px/1.6 system-ui,sans-serif">
<h1 style="font-size:20px">表单</h1>
<p><label>名称 <input id="name" style="font-size:16px;width:90%"></label></p>
<p><label>说明<br><textarea id="note" rows="4" style="font-size:16px;width:90%"></textarea></label></p>
<p>输入的内容：<span id="echo">（无）</span></p>
<script>
for (const field of document.querySelectorAll('input, textarea')) {
  field.addEventListener('input', () => {
    const values = ['name', 'note'].map((id) => document.getElementById(id).value);
    document.getElementById('echo').textContent = values.filter(Boolean).join(' / ') || '（无）';
  });
}
</script>
</body>
</html>
`;

mkdirSync(join(root, 'docs'), { recursive: true });
writeFileSync(join(root, 'report.html'), report);
writeFileSync(join(root, 'docs/guide.html'), guide);
writeFileSync(join(root, 'redirect.html'), redirect);
writeFileSync(join(root, 'form.html'), form);
writeFileSync(
  join(root, 'report.pdf'),
  pdf([
    ['Tap-Code PDF preview', 'Page 1 of 2', 'Pinch to zoom, scroll to the next page.'],
    ['Second page', 'Page 2 of 2', 'The end.'],
  ]),
);
console.log(`已寫入 ${root}：report.html、docs/guide.html、redirect.html、form.html、report.pdf`);
