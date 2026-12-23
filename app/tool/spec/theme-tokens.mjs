// 網頁端套用主題包時，每個顏色與陰影的設計變數在 Chromium 裡算出來的值：App 照 CSS 的規則自己解（lib/theme/theme_look.dart），
// 用這份比對（test/theme_look_test.dart，每個色版差 2 以內）。另外量一組 CSS 顏色的寫法（oklch、color-mix 的各種空間…），
// 給 lib/theme/css_value.dart 的測試（test/css_value_test.dart）。
//
// 做法跟 tokens.mjs 一樣：主題的樣式照網頁端 theme.ts 套用前的那一份（scripts/theme-check/themeCheck.ts 的 checkTheme，不含
// theme.css：它只能寫在掛勾上，不改根元素的變數），連同 Flutter 的 tool/design/tokens.css 放進空白頁，根元素寫上
// data-theme、data-scheme、data-harness、data-terminal，再把變數套到元素上讓瀏覽器算出顏色、畫到畫布讀回 sRGB。
// 會話欄的一列（寫了自己 data-harness 的元素）另外量：根元素是一種 harness、裡面的元素是另一種。
//
// 用法（需要 playwright 與 postcss，由 Node 直接載入 TypeScript，在備妥 node_modules 的資料夾執行，
// 「主題系統開發規矩」準備）：
//   node app/tool/spec/theme-tokens.mjs [輸出檔，預設 app/test/fixtures/theme_tokens.json]
import { createRequire } from 'node:module';
import { readFileSync, readdirSync, writeFileSync, existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { checkTheme } from '../../../scripts/theme-check/themeCheck.ts';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const out = process.argv[2] ?? join(repo, 'app/test/fixtures/theme_tokens.json');
const { chromium } = createRequire(join(repo, 'package.json'))('playwright');
const { tokens, harnesses } = JSON.parse(readFileSync(join(repo, 'docs/extensions/tokens.json'), 'utf8'));
const styles = readFileSync(join(repo, 'app/tool/design/tokens.css'), 'utf8');
const folder = join(repo, 'themes/default');
const themes = readdirSync(folder)
  .filter((id) => existsSync(join(folder, id, 'theme.json')))
  .sort()
  .map((id) => ({ id, manifest: JSON.parse(readFileSync(join(folder, id, 'theme.json'), 'utf8')) }));

// 量哪些：顏色與 paint（是顏色時）、陰影。
const colorNames = tokens.filter((token) => token.type === 'color' || token.type === 'paint').map((token) => token.name);
const shadowNames = tokens.filter((token) => token.type === 'shadow').map((token) => token.name);

// css_value_test 用的寫法：每一種顏色函式與 color-mix 的空間、色相走法、百分比的寫法。
const expressions = [
  '#abc',
  '#abcd',
  '#a1b2c3',
  '#a1b2c380',
  'rebeccapurple',
  'transparent',
  'rgb(10 20 30)',
  'rgb(10 20 30 / 50%)',
  'rgba(10, 20, 30, 0.25)',
  'rgb(20% 40% 60%)',
  'hsl(210 50% 40%)',
  'hsl(210deg, 50%, 40%, 0.5)',
  'hsl(0.5turn 80% 30%)',
  'hwb(120 20% 30%)',
  'lab(50% 40 -20)',
  'lab(70 -30 40 / 0.6)',
  'lch(60 50 200)',
  'lch(40% 30% 20)',
  'oklab(0.6 0.1 -0.1)',
  'oklab(60% 25% -25%)',
  'oklch(0.54 0.2 280)',
  'oklch(0.72 0.14 280)',
  'oklch(54% 50% 280deg / 0.8)',
  'oklch(0.9 0.3 150)',
  'color(srgb 0.2 0.4 0.6)',
  'color(srgb-linear 0.2 0.4 0.6)',
  'color(display-p3 0.3 0.6 0.9)',
  'color(display-p3 1 0 0)',
  'color(xyz 0.3 0.3 0.3)',
  'color(xyz-d50 0.3 0.3 0.3)',
  'color-mix(in oklch, oklch(0.54 0.2 280) 9%, transparent)',
  'color-mix(in oklch, #ff0000, #0000ff)',
  'color-mix(in oklch longer hue, #ff0000, #0000ff)',
  'color-mix(in oklch increasing hue, #ff0000 30%, #0000ff)',
  'color-mix(in oklch decreasing hue, #ff0000 30%, #0000ff)',
  'color-mix(in oklab, #ff0000 25%, #0000ff)',
  'color-mix(in srgb, #ff0000 30%, #0000ff)',
  'color-mix(in srgb-linear, #ff0000 30%, #0000ff)',
  'color-mix(in lab, #ff8800, #0088ff)',
  'color-mix(in lch, #ff8800 20%, #0088ff 30%)',
  'color-mix(in hsl, #ff0000, #00ff00)',
  'color-mix(in hwb, #ff0000 40%, #0000ff)',
  'color-mix(in xyz, #ff8800 25%, #0088ff)',
  'color-mix(in oklch, #e4e4e7 20%, white)',
  'color-mix(in oklch, white 50%, black)',
  'color-mix(in oklch, rgb(255 0 0 / 0.5) 40%, rgb(0 0 255 / 0.8))',
  'color-mix(in oklch, #d97757 45%, #e8e6dc)',
  'color-mix(in oklch, color-mix(in srgb, #ff0000 50%, #00ff00) 60%, oklch(0.5 0.1 250))',
  'light-dark(#112233, #ddeeff)',
];

const measure = ({ colorNames, shadowNames, expressions }) => {
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 1;
  const pen = canvas.getContext('2d', { willReadFrequently: true });
  const rgba = (text) => {
    pen.clearRect(0, 0, 1, 1);
    pen.fillStyle = '#010203';
    pen.fillStyle = text;
    pen.fillRect(0, 0, 1, 1);
    return [...pen.getImageData(0, 0, 1, 1).data];
  };
  const read = (probe) => {
    const colors = {};
    for (const name of colorNames) {
      probe.style.color = '';
      probe.style.color = `var(${name})`;
      const color = getComputedStyle(probe).color;
      if (color === 'rgb(1, 2, 3)') continue;
      colors[name] = rgba(color);
    }
    const shadows = {};
    for (const name of shadowNames) {
      probe.style.boxShadow = 'none';
      probe.style.boxShadow = `var(${name})`;
      const shadow = getComputedStyle(probe).boxShadow;
      if (!shadow || shadow === 'none') {
        shadows[name] = [];
        continue;
      }
      const layers = [];
      for (const layer of shadow.split(/,(?![^(]*\))/)) {
        const color = layer.match(/(rgba?|oklch|oklab|lab|lch|color)\([^)]*\)/)?.[0];
        const rest = layer.replace(color ?? '', '');
        const numbers = rest.match(/-?[\d.]+px/g)?.map(parseFloat) ?? [];
        layers.push({
          color: color ? rgba(color) : null,
          x: numbers[0] ?? 0,
          y: numbers[1] ?? 0,
          blur: numbers[2] ?? 0,
          spread: numbers[3] ?? 0,
          inset: /\binset\b/.test(rest),
        });
      }
      shadows[name] = layers;
    }
    return { colors, shadows };
  };
  const root = document.querySelector('#root-probe');
  const nested = document.querySelector('#nested-probe');
  const result = { root: read(root), nested: read(nested) };
  if (expressions) {
    result.expressions = {};
    for (const text of expressions) {
      root.style.color = 'rgb(1, 2, 3)';
      root.style.color = text;
      const color = getComputedStyle(root).color;
      result.expressions[text] = color === 'rgb(1, 2, 3)' ? null : rgba(color);
    }
  }
  return result;
};

const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'] });
const result = { generated: new Date().toISOString().slice(0, 10), themes: {}, expressions: {} };
try {
  const page = await browser.newPage();
  const html = (style) =>
    `<!doctype html><html><head><style>${styles}</style><style>${style}</style></head><body>` +
    // 算不出顏色的變數（漸層這類）套在 color 上會改用繼承的顏色：外層放一個不會撞到的顏色當記號（跟 tokens.mjs 一樣）。
    '<div style="color: rgb(1, 2, 3)"><div id="root-probe"></div></div>' +
    '<div id="nested" data-harness="" style="color: rgb(1, 2, 3)"><div id="nested-probe"></div></div></body></html>';
  // 顏色寫法：官方浅色的頁面上量（light-dark() 照 color-scheme: light）。
  await page.setContent(html(''));
  await page.evaluate(() => {
    document.documentElement.dataset.theme = 'light';
    document.documentElement.dataset.scheme = 'light';
  });
  result.expressions = (await page.evaluate(measure, { colorNames: [], shadowNames: [], expressions })).expressions;
  // 官方的「默认」也量一份（App 的解法照官方的寫法算出來的，要跟瀏覽器一樣）。
  const sets = [{ id: 'default', manifest: null, output: { style: '', schemes: ['light', 'dark'], terminal: [] } }];
  for (const { id, manifest } of themes)
    sets.push({ id, manifest, output: checkTheme({ id, manifest, css: null, tokens, harnesses }) });
  for (const { id, manifest, output } of sets) {
    const entry = { manifest, schemes: output.schemes, terminal: output.terminal, cases: [] };
    await page.setContent(html(output.style));
    for (const scheme of output.schemes) {
      // 沒有跟著 CLI 換的配色時 harness 不影響顏色：只量一種，也不量寫了自己 harness 的元素。
      const blocks = Object.keys(manifest?.variants?.[scheme]?.harness ?? {});
      for (const harness of blocks.length ? harnesses : harnesses.slice(0, 1)) {
        const other = blocks.length ? harnesses.find((item) => item !== harness) : null;
        for (const terminal of output.terminal.includes(scheme) ? ['theme', 'native'] : [null]) {
          await page.evaluate(
            ({ id, scheme, harness, other, terminal }) => {
              const root = document.documentElement;
              root.dataset.theme = id === 'default' ? scheme : id;
              root.dataset.scheme = scheme;
              root.dataset.harness = harness;
              if (terminal) root.dataset.terminal = terminal;
              else delete root.dataset.terminal;
              const nested = document.querySelector('#nested');
              if (other) nested.dataset.harness = other;
              else delete nested.dataset.harness;
            },
            { id, scheme, harness, other, terminal },
          );
          const measured = await page.evaluate(measure, { colorNames, shadowNames });
          // row：寫了自己 harness（rowHarness）的元素裡量到的（會話欄的一列）。
          entry.cases.push({
            scheme,
            harness,
            terminal: terminal !== 'native',
            root: measured.root,
            ...(other ? { rowHarness: other, row: measured.nested } : {}),
          });
        }
      }
    }
    result.themes[id] = entry;
  }
} finally {
  await browser.close();
}
writeFileSync(out, JSON.stringify(result) + '\n');
console.log(`寫了 ${Object.keys(result.themes).length} 個主題、${Object.keys(result.expressions).length} 個顏色寫法到 ${out}`);
