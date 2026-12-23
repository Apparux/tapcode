// 主題第二層的掛勾樣式（theme.css）在網頁端過濾、改寫之後的樣子：App 照同一套規則自己過濾（lib/theme/theme_css.dart），用這一份
// 逐字比對（test/theme_css_test.dart）：倉庫每個預設主題的 theme.css，加上一批合規則與不合規則的寫法（選擇器、屬性、@media）。
// 每一份記下原文、網頁端 scripts/theme-check/themeCheck.ts 的 checkTheme 輸出的樣式裡 theme.css 的那一段（不改寫網址，跟
// scripts/ext-check.mjs 一樣），與 theme.css 帶來的問題（規則編號、等級）。
//
// 用法（需要 postcss，由 Node 直接載入 TypeScript，在備妥 node_modules 的資料夾執行，
// 或在 worktree 連結主倉庫的 node_modules）：
//   node app/tool/spec/theme-css.mjs [輸出檔，預設 app/test/fixtures/theme_css.json]
import { readFileSync, readdirSync, writeFileSync, existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { checkTheme } from '../../../scripts/theme-check/themeCheck.ts';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const out = process.argv[2] ?? join(repo, 'app/test/fixtures/theme_css.json');
const { tokens, harnesses } = JSON.parse(readFileSync(join(repo, 'docs/extensions/tokens.json'), 'utf8'));

/** theme.css 那一段：同一份清單不帶樣式檔再做一次，扣掉前面的設計變數與字體。 */
function run(id, manifest, css) {
  const full = checkTheme({ id, manifest, css, tokens, harnesses });
  const base = checkTheme({ id, manifest, css: null, tokens, harnesses });
  let style = full.style;
  if (base.style) style = style.slice(base.style.length).replace(/^\n\n/, '');
  const problems = full.problems.slice(base.problems.length).map(({ rule, level, message }) => ({ rule, level, message }));
  return { style, problems };
}

// 預設主題（themes/default）與倉庫裡自己做的主題（themes/custom，例如「视差滚动」）；group 記是哪一組（App 的第五步截圖只畫
// 預設的那幾個，自己做的另有新会话頁的截圖）。
const themes = {};
for (const group of ['default', 'custom']) {
  const folder = join(repo, 'themes', group);
  for (const id of readdirSync(folder).sort()) {
    const manifestPath = join(folder, id, 'theme.json');
    if (!existsSync(manifestPath)) continue;
    const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
    if (!manifest.css) continue;
    const css = readFileSync(join(folder, id, manifest.css), 'utf8');
    themes[id] = { group, manifest, css, ...run(id, manifest, css) };
  }
}

// 一批寫法：試驗用的主題（probe），深淺兩套都有、列了一張圖檔；只有一套的另外標。
const probe = (schemes = ['light', 'dark']) => ({
  id: 'probe',
  name: '试验',
  version: '1.0.0',
  apiVersion: 1,
  license: 'MIT',
  css: 'theme.css',
  assets: ['assets/bg.png'],
  variants: Object.fromEntries(schemes.map((scheme) => [scheme, { tokens: { '--brand': '#635bff' } }])),
});
const root = ":root[data-theme='probe']";
const cases = [
  ['掛勾、狀態、變化與偽類', `${root} [data-part='button'] { border-radius: 20px; }
${root} [data-part='button'][data-variant='primary']:not(:disabled):hover { background: #5851ea; }
${root} [data-part='button']:not([data-variant='danger'], [data-variant='primary']):not(:disabled):active { box-shadow: inset 0 1px 2px rgb(0 0 0 / 0.1); }
${root} [data-part='sidebar-row'][data-state~='active'] { color: var(--brand); }
${root}[data-scheme='dark'] [data-part='sidebar-row']:not([data-state~='active']):not([data-state~='selected']):not(:disabled):hover { background: rgb(255 255 255 / 0.05); }
${root} [data-part='composer'][data-state~='focused']:not([data-state~='blocked']) { border-color: rgb(99 91 255 / 0.6); }
${root} [data-part='send-button'][data-state~='blocked'] { opacity: 0.6; }
${root} [data-part='bubble-user'][data-state~='queued'] { border-radius: 4px; }
${root} [data-part='switch'][data-state~='checked'] { background: #34c759; }
${root} [data-part='chip'][data-state~='open'] { color: red; }
${root} [data-part='menu'], ${root} [data-part='popover']:focus-visible { outline: 2px solid red; outline-offset: 2px; }`],
  ['Markdown 與氣泡裡的標籤、偽元素', `${root} [data-part='markdown'] a { text-decoration: none; }
${root} [data-part='markdown'] a:hover { text-decoration: underline; }
${root} [data-part='markdown'] pre code { color: inherit; }
${root} [data-part='markdown'] > p { color: #333; }
${root} [data-part='bubble-user'] a { text-decoration: underline; }
${root} [data-part='code-block']::selection { color: #17130e; }
${root} [data-part='markdown'] pre code::selection { color: #17130e; }
${root} [data-part='composer']::placeholder { color: gray; }
${root} [data-part='sidebar'] [data-part='button'] { color: red; }
${root} [data-part='sidebar'] > [data-part='sidebar-head'] { color: blue; }`],
  ['不合規則的選擇器', `.button { color: red; }
${root} .button { color: red; }
${root} #x { color: red; }
${root} * { color: red; }
${root} [data-part='button']:has(span) { color: red; }
${root} [data-part='step']:nth-child(2) { color: red; }
${root} [data-part='button']::before { color: red; }
:root[data-theme='other'] [data-part='button'] { color: red; }
${root} [data-part='nothing'] { color: red; }
${root} [data-part='button'][data-state~='open'] { color: red; }
${root} [data-part='button'][data-variant='ghost'] { color: red; }
${root} a { color: red; }
${root} [data-part='button'] + [data-part='button'] { color: red; }
${root} [data-part='button'] ~ [data-part='chip'] { color: red; }
${root} [data-part='markdown'] [data-part='button']a { color: red; }
${root} [data-part='button'][data-part='chip'] { color: red; }
${root} [data-part='button']:not(.x) { color: red; }
${root} [data-part='button']:not() { color: red; }
${root} [data-part='button']::selection:hover { color: red; }
${root} [data-part='markdown'] div { color: red; }
${root} [data-part='button'][title='x'] { color: red; }
${root} { color: red; }
${root}[data-scheme='sepia'] [data-part='button'] { color: red; }
${root} [data-part='chip'] [data-part='button'], .x [data-part='button'] { color: green; }`],
  ['不合規則的屬性與值', `${root} [data-part='button'] {
  display: none;
  width: 10px;
  font-size: 20px;
  padding: 0;
  filter: blur(2px);
  color: red !important;
  opacity: 0.5;
  opacity: 0.6;
  opacity: 60%;
  opacity: var(--x);
  transform: scale(0.98);
  transition: width 200ms;
  transition: background-color 500ms;
  transition: all 300ms var(--ease), opacity 1s;
  transition: background-color 200ms ease, transform 200ms;
  background: url(./assets/bg.png);
  background: url(./assets/other.png);
  background-image: url('assets/bg.png'), linear-gradient(red, blue);
  font-family: 'Space Mono';
  font-family: 'Space Mono', monospace;
  backdrop-filter: blur(50px);
  -webkit-backdrop-filter: blur(16px) saturate(1.6);
  border: 1px solid expression(1);
  color: <b>;
  --brand: #ff0000;
  --scale: 2;
  --term-bg: #000;
  --nothing: red;
  --brand: 12px;
  border-left: 4px solid red;
  border-inline-start-color: red;
  border-block-width: 2px;
  border-top-left-radius: 4px;
}
${root} [data-part='button']:hover {
  transform: translateY(-1px);
  transform: translateY(-5px);
  transform: scale(1.1);
  transform: scale(0.95) translate(2px, -2px);
  transform: rotate(10deg);
  transform: none;
}
${root} [data-part='button']:hover, ${root} [data-part='chip'] { transform: scale(0.98); }`],
  ['@ 規則', `@import url(x.css);
@font-face { font-family: X; }
@keyframes spin { from { opacity: 1 } to { opacity: 0.6 } }
@layer base { ${root} [data-part='button'] { color: red; } }
@media (hover: hover) { ${root} [data-part='button']:hover { color: red; } }
@media (hover: hover) and (prefers-reduced-motion: no-preference) { ${root} [data-part='button']:hover { transform: translateY(-1px); } }
@media (min-width: 600px), (max-width: 300px) { ${root} [data-part='button'] { color: blue; } }
@media print { ${root} [data-part='button'] { color: red; } }
@media (orientation: landscape) { ${root} [data-part='button'] { color: red; } }
@media (prefers-color-scheme: dark) { ${root} [data-part='button'] { color: red; } }
@media not all and (pointer: coarse) { ${root} [data-part='button'] { color: purple; } }
@supports (backdrop-filter: blur(1px)) { ${root} [data-part='button'] { backdrop-filter: blur(4px); } }
@supports not (display: grid) { ${root} [data-part='button'] { color: red; } }
@media (hover: hover) { @media (pointer: fine) { ${root} [data-part='button'] { color: red; } } }
${root} [data-part='button'] { ${root} [data-part='chip'] { color: red; } }
${root} [data-part='chip'] { color: green; }`],
  ['只有一套深淺', `${root}[data-scheme='dark'] [data-part='button'] { color: red; }
${root}[data-scheme='light'] [data-part='button'] { color: blue; }
@media (prefers-color-scheme: dark) { ${root} [data-part='button'] { color: red; } }`, ['light']],
  ['讀不懂的樣式檔', `${root} [data-part='button'] { color: red;`],
  ['註解與空白', `/* 開頭的註解 */
${root}   [data-part="button"]  /* 中間的註解 */ {
  /* 宣告前的註解 */
  border-radius : 8px ;
  color:red
}
${root} [data-part='button']:not(
    :disabled
  ):hover { background: /* 值裡的註解 */ #fff; }`],
];
const results = cases.map(([name, css, schemes]) => {
  const manifest = probe(schemes);
  return { name, schemes: schemes ?? ['light', 'dark'], assets: manifest.assets, css, ...run('probe', manifest, css) };
});

writeFileSync(out, `${JSON.stringify({ themes, cases: results }, null, 1)}\n`);
console.log(`${Object.keys(themes).length} 個主題、${results.length} 組寫法 → ${out}`);
