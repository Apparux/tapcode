// Flutter 的圖示來源在 tool/design/icons.json，不依賴其他用戶端或 React 套件。
// 新增圖示時把 Lucide 的 SVG 節點與名稱加入來源檔，再於根目錄執行 node app/tool/icons.mjs。
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const app = join(dirname(fileURLToPath(import.meta.url)), '..');
const { version, license, icons } = JSON.parse(readFileSync(join(app, 'tool/design/icons.json'), 'utf8'));
const entries = Object.entries(icons);
if (!entries.length) throw new Error('圖示來源沒有內容');
for (const [name, body] of entries) {
  if (!/^[a-z][a-zA-Z0-9]*$/.test(name) || typeof body !== 'string' || !body.startsWith('<') || body.includes("'")) {
    throw new Error(`圖示來源格式有誤：${name}`);
  }
}
const lines = [
  `// 由 app/tool/icons.mjs 從 tool/design/icons.json 產生（Lucide ${version}，${license}），不要手改。`,
  '',
  '/// Flutter 用戶端的線條圖示（24×24 的座標，不含外層的 `<svg>`）。畫法見 `TapIconView`。',
  'enum TapIcon {',
  ...entries.map(([name, body], index) => `  ${name}(r'${body}')${index === entries.length - 1 ? ';' : ','}`),
  '',
  '  const TapIcon(this.body);',
  '',
  '  final String body;',
  '}',
  '',
];
writeFileSync(join(app, 'lib/ui/icons.dart'), lines.join('\n'));
console.log(`寫入 ${entries.length} 個圖示至 app/lib/ui/icons.dart`);
