// 從 Flutter 自有的設計變數量出預設主題數值（淺色、深色），產生 app/lib/theme/tokens.dart。
//
// 做法：把 tool/design/tokens.css 放進空白頁，Playwright（Chromium）把 :root 裡
// 宣告的每個變數套到一個元素上，讓瀏覽器算出最後的值（var()、color-mix()、oklch() 都算好），顏色再用 canvas
// 換成 sRGB。計算值是 oklch 的顏色另外記下 L、C、H，產生成 OklchColor（App 在 oklch 裡混色時照它算，彩度是 0 的
// `oklch(1 0 0)` 色相也算，跟 Chromium 一樣，見 lib/theme/color_mix.dart）。只收顏色、陰影與長度（px）；字重、字型、
// 動畫這類另外在元件實作中定義（主題能改的那幾個見 lib/theme/theme_sizes.dart）。
//
// 主題能改的長度（docs/extensions/tokens.json 裡 themeable 的 length：圓角、焦點框、問候字級、引用內距、字距）產生成
// TapSizes 的 getter，照 TapLengths.current（現在用的主題）；官方的值在 TapLengths.official。陰影收 tokens.json 的每一個
// shadow（官方是 none 的照空的一組），inset 的那幾層另外放在 TapShadows.insets（Flutter 的 BoxShadow 只畫在框外）。
//
// 用法（在 repo 根目錄，不必建置其他頁面）：
//   scripts/limit.sh -- node app/tool/spec/tokens.mjs
import { createRequire } from 'node:module';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const out = join(repo, 'app/lib/theme/tokens.dart');
const { chromium } = createRequire(join(repo, 'package.json'))('playwright');
// 主題規範的設計變數清單：哪些長度主題能改、哪些是陰影（tokens.json 跟 styles.css 的 :root 逐字相同）。
const spec = JSON.parse(readFileSync(join(repo, 'docs/extensions/tokens.json'), 'utf8'));
const themedLengths = spec.tokens.filter((token) => token.type === 'length' && token.themeable !== false).map((token) => token.name);
const shadowNames = new Set(spec.tokens.filter((token) => token.type === 'shadow').map((token) => token.name));

// 設計來源的 :root 宣告了哪些變數（深色那一組是同一批名稱的子集）。開頭那一塊之外，後面還有幾塊（「代码高亮」插件的
// 配色 --hl-* 宣告在程式碼區塊的樣式旁邊），一起收。
const css = readFileSync(join(repo, 'app/tool/design/tokens.css'), 'utf8');
const rootBlocks = [...css.matchAll(/^:root \{\n([\s\S]*?)\n\}/gm)].map((m) => m[1]);
const names = [...new Set(rootBlocks.flatMap((block) => [...block.matchAll(/^\s*(--[a-z0-9-]+):/gm)].map((m) => m[1])))];

const measure = ([names, themedLengths]) => {
  const canvas = document.createElement('canvas');
  canvas.width = canvas.height = 1;
  const pen = canvas.getContext('2d', { willReadFrequently: true });
  // 算不出值的變數（不是顏色的套在 color 上）會改用繼承的顏色：外層放一個不會撞到的顏色當記號。
  const wrap = document.createElement('div');
  wrap.style.color = 'rgb(1, 2, 3)';
  const probe = document.createElement('div');
  probe.style.position = 'absolute';
  wrap.append(probe);
  document.body.append(wrap);
  const result = {};
  for (const name of names) {
    const raw = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
    if (!raw) continue;
    // 顏色：套在 color 上；算不出顏色時 color 會維持預設的 canary 值。
    probe.style.color = `var(${name})`;
    const color = getComputedStyle(probe).color;
    if (color !== 'rgb(1, 2, 3)') {
      pen.clearRect(0, 0, 1, 1);
      pen.fillStyle = color;
      pen.fillRect(0, 0, 1, 1);
      const [r, g, b, a] = pen.getImageData(0, 0, 1, 1).data;
      // 計算值是 oklch 的（照 oklch() 寫的、color-mix(in oklch, …) 混出來的）：記下 L、C、H（none 是 null），App 在 oklch 裡
      // 混色時照它算（lib/theme/color_mix.dart 的 OklchColor）。
      const oklch = color.match(/^oklch\(([-\d.e]+) ([-\d.e]+) ([-\d.e]+|none)(?: \/ [-\d.e]+)?\)$/);
      result[name] = {
        color: [r, g, b, a],
        ...(oklch ? { oklch: [Number(oklch[1]), Number(oklch[2]), oklch[3] === 'none' ? null : Number(oklch[3])] } : {}),
      };
      continue;
    }
    // 長度：套在 width 上，讀算好的 px。
    probe.style.width = '';
    probe.style.width = `var(${name})`;
    // 陰影：套在 box-shadow 上，讀算好的值（每一層的顏色、x、y、模糊、擴散）。
    // 官方是 none 的（--card-shadow 這類）照空的一組；inset 的那幾層記下來（另外放，見檔頭）。
    if (name.includes('shadow')) {
      probe.style.boxShadow = 'none';
      probe.style.boxShadow = `var(${name})`;
      const shadow = getComputedStyle(probe).boxShadow;
      if (shadow === 'none') result[name] = { shadow: [] };
      else if (shadow) {
        const layers = [];
        for (const layer of shadow.split(/,(?![^(]*\))/)) {
          const color = layer.match(/(rgba?|oklch|oklab|color)\([^)]*\)/)?.[0];
          const numbers = layer.replace(color ?? '', '').match(/-?[\d.]+px/g)?.map(parseFloat) ?? [];
          if (!color || numbers.length < 2) continue;
          pen.clearRect(0, 0, 1, 1);
          pen.fillStyle = color;
          pen.fillRect(0, 0, 1, 1);
          layers.push({
            color: [...pen.getImageData(0, 0, 1, 1).data],
            x: numbers[0],
            y: numbers[1],
            blur: numbers[2] ?? 0,
            spread: numbers[3] ?? 0,
            inset: /\binset\b/.test(layer),
          });
        }
        result[name] = { shadow: layers };
      }
      continue;
    }
    // 陰影這類帶顏色、逗號的不算長度；主題能改的長度可以寫 0（--ui-letter-spacing）。
    if (/^(calc\(|-?[\d.]+(px|rem|em)$)/.test(raw) || (raw === '0' && themedLengths.includes(name))) {
      const width = parseFloat(getComputedStyle(probe).width);
      if (Number.isFinite(width)) result[name] = { px: width };
    }
  }
  wrap.remove();
  return result;
};

const browser = await chromium.launch({ headless: true, args: ['--no-sandbox'] });
const sets = {};
try {
  const page = await browser.newPage();
  await page.setContent(`<!doctype html><html><head><style>${css}</style></head><body></body></html>`);
  for (const scheme of ['light', 'dark']) {
    await page.evaluate((scheme) => {
      document.documentElement.dataset.scheme = scheme;
      document.documentElement.dataset.theme = scheme;
    }, scheme);
    sets[scheme] = await page.evaluate(measure, [names, themedLengths]);
  }
} finally {
  await browser.close();
}

// --brand-fg → brandFg；開頭是數字的不會有（變數名稱都是字母開頭）。
const camel = (name) => name.slice(2).replace(/-([a-z0-9])/g, (_, c) => c.toUpperCase());
const argb = ([r, g, b, a]) => `0x${[a, r, g, b].map((v) => v.toString(16).padStart(2, '0')).join('')}`;
const hex = (color) => `Color(${argb(color)})`;
// 計算值是 oklch 的顏色帶著 L、C、H（見 measure）。
const colorOf = ({ color, oklch }) =>
  oklch ? `OklchColor(${argb(color)}, ${oklch.map((v) => (v === null ? 'null' : String(v))).join(', ')})` : hex(color);
const colors = names.filter((name) => sets.light[name]?.color && sets.dark[name]?.color);
const lengths = names.filter((name) => sets.light[name]?.px !== undefined);
const themed = lengths.filter((name) => themedLengths.includes(name));
const shadows = names.filter((name) => sets.light[name]?.shadow && sets.dark[name]?.shadow);
for (const name of shadowNames) if (!shadows.includes(name)) throw new Error(`量不到 ${name} 的陰影`);
// CSS 的模糊半徑 B 是高斯分佈 σ 的兩倍；Flutter 的 blurRadius r 換成 σ = 0.57735·r + 0.5（convertRadiusToSigma）。
// 照同一個 σ 換算，陰影的軟硬才一樣。
const flutterBlur = (blur) => Math.max(0, Math.round(((blur / 2 - 0.5) / 0.57735) * 100) / 100);
const boxShadows = (layers) =>
  `[${layers.map((l) => `BoxShadow(color: ${hex(l.color)}, offset: Offset(${l.x}, ${l.y}), blurRadius: ${flutterBlur(l.blur)}, spreadRadius: ${l.spread})`).join(', ')}]`;
// 一組陰影：框外的那幾層照欄位，inset 的那幾層放進 insets（官方的都沒有時不寫，照預設的空的）。
const outerShadows = (scheme) => shadows.map((name) => `    ${camel(name)}: ${boxShadows(sets[scheme][name].shadow.filter((l) => !l.inset))},`);
const insetShadows = (scheme) => {
  const insets = shadows.filter((name) => sets[scheme][name].shadow.some((l) => l.inset));
  if (!insets.length) return [];
  return ['    insets: {', ...insets.map((name) => `      '${name}': ${boxShadows(sets[scheme][name].shadow.filter((l) => l.inset))},`), '    },'];
};
const lines = [
  '// 由 app/tool/spec/tokens.mjs 從 app/tool/design/tokens.css 產生，不要手改；設計變數改動後重跑那支腳本。',
  '// 每個名稱對應設計來源的一個 CSS 變數（--brand-fg → brandFg）。計算值是 oklch 的顏色是 OklchColor（帶著 L、C、H，',
  '// 在 oklch 裡混色時照它算，見 color_mix.dart）。',
  "import 'package:flutter/foundation.dart' show immutable;",
  "import 'package:flutter/painting.dart';",
  '',
  "import 'color_mix.dart' show OklchColor;",
  '',
  '/// 預設主題一個外觀（淺色或深色）的顏色。',
  'class TapColors {',
  '  const TapColors({',
  ...colors.map((name) => `    required this.${camel(name)},`),
  '  });',
  '',
  ...colors.map((name) => `  /// \`${name}\`\n  final Color ${camel(name)};`),
  '',
  '  static const light = TapColors(',
  ...colors.map((name) => `    ${camel(name)}: ${colorOf(sets.light[name])},`),
  '  );',
  '',
  '  static const dark = TapColors(',
  ...colors.map((name) => `    ${camel(name)}: ${colorOf(sets.dark[name])},`),
  '  );',
  '',
  '  /// 換掉其中幾個顏色（例如輸入權在另一台時，強調色換成說明灰：styles.css 的 `.dock-input.is-away`）。',
  '  TapColors copyWith({',
  ...colors.map((name) => `    Color? ${camel(name)},`),
  '  }) => TapColors(',
  ...colors.map((name) => `    ${camel(name)}: ${camel(name)} ?? this.${camel(name)},`),
  '  );',
  '}',
  '',
  '/// 陰影（淺色、深色各一組；每一層照 CSS 的 box-shadow）：欄位是畫在框外的那幾層（none 是空的），inset 的那幾層在 [insets]。',
  'class TapShadows {',
  '  const TapShadows({',
  ...shadows.map((name) => `    required this.${camel(name)},`),
  '    this.insets = const {},',
  '  });',
  '',
  ...shadows.map((name) => `  /// \`${name}\`\n  final List<BoxShadow> ${camel(name)};`),
  '',
  '  /// 各設計變數 inset 的那幾層（鍵是變數的名稱；沒有的是空的）：照 CSS 畫在框裡、底色之上（theme/inset_shadow.dart）。',
  '  final Map<String, List<BoxShadow>> insets;',
  '',
  '  /// [token] inset 的那幾層。',
  '  List<BoxShadow> insetOf(String token) => insets[token] ?? const [];',
  '',
  '  static const light = TapShadows(',
  ...outerShadows('light'),
  ...insetShadows('light'),
  '  );',
  '',
  '  static const dark = TapShadows(',
  ...outerShadows('dark'),
  ...insetShadows('dark'),
  '  );',
  '}',
  '',
  '/// 尺寸（邏輯像素，介面縮放 1 倍時）：圓角、點擊範圍、列高。主題能改的那幾個（tokens.json 裡 themeable 的長度）照現在用的',
  '/// 主題（[TapLengths.current]，theme/theme_sizes.dart 的 ThemeMetricsScope 換主題時換掉、整棵元件樹重建一次）。',
  'abstract final class TapSizes {',
  ...lengths.map((name) =>
    themed.includes(name)
      ? `  /// \`${name}\`\n  static double get ${camel(name)} => TapLengths.current.${camel(name)};`
      : `  /// \`${name}\`\n  static const double ${camel(name)} = ${sets.light[name].px};`,
  ),
  '}',
  '',
  '/// 主題能改的長度（tokens.json 裡 themeable 的 length；邏輯像素，介面縮放 1 倍時）。各處經 [TapSizes] 讀現在的。',
  '@immutable',
  'class TapLengths {',
  '  const TapLengths({',
  ...themed.map((name) => `    required this.${camel(name)},`),
  '  });',
  '',
  ...themed.map((name) => `  /// \`${name}\`\n  final double ${camel(name)};`),
  '',
  '  /// 官方的「默认」（照網頁端量的）。',
  '  static const official = TapLengths(',
  ...themed.map((name) => `    ${camel(name)}: ${sets.light[name].px},`),
  '  );',
  '',
  '  /// 現在用的主題的（theme/theme_sizes.dart 的 ThemeMetricsScope 換）。',
  '  static TapLengths current = official;',
  '',
  '  /// 換掉其中幾個。',
  '  TapLengths copyWith({',
  ...themed.map((name) => `    double? ${camel(name)},`),
  '  }) => TapLengths(',
  ...themed.map((name) => `    ${camel(name)}: ${camel(name)} ?? this.${camel(name)},`),
  '  );',
  '',
  '  @override',
  '  bool operator ==(Object other) =>',
  `      other is TapLengths && ${themed.map((name) => `other.${camel(name)} == ${camel(name)}`).join(' && ')};`,
  '',
  '  @override',
  `  int get hashCode => Object.hashAll([${themed.map(camel).join(', ')}]);`,
  '}',
  '',
];
mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, lines.join('\n'));
console.log(`寫了 ${colors.length} 個顏色、${shadows.length} 組陰影、${lengths.length} 個尺寸（主題能改的 ${themed.length} 個）到 ${out}`);
