// 從主題規範的設計變數清單（docs/extensions/tokens.json）產生 app/lib/theme/token_specs.dart：每個變數的型別、官方浅色與深色的
// 寫法（CSS 原文，var() 照原樣）、主題能不能寫，與 harness 的清單。App 套用主題包時照這份把「官方的寫法＋主題寫的值」照 CSS 的
// 規則解出來（lib/theme/theme_look.dart）；預設值由 tool/design/tokens.css 與同一份主題規範維護。
//
// 另外照 tokens.dart（tokens.mjs 從自有設計來源量的）的欄位產生「設計變數 → TapColors、TapShadows 的欄位」的對照：主題沒改到的
// 變數照 tokens.dart 量到的值（官方「默认」的畫面不變），改到的才換成解出來的值。
//
// 用法（在 repo 根目錄；不用瀏覽器，tokens.json 或 tokens.dart 改了就重跑，之後執行 dart format）：
//   node app/tool/spec/token_specs.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = join(dirname(fileURLToPath(import.meta.url)), '../../..');
const { apiVersion, harnesses, tokens } = JSON.parse(readFileSync(join(repo, 'docs/extensions/tokens.json'), 'utf8'));
const dart = readFileSync(join(repo, 'app/lib/theme/tokens.dart'), 'utf8');
const out = join(repo, 'app/lib/theme/token_specs.dart');

// tokens.dart 每個欄位前面一行寫著它的 CSS 變數（`/// \`--bg\``）：照類別分開讀。
const fieldsOf = (className) => {
  const start = dart.indexOf(`class ${className} {`);
  if (start < 0) throw new Error(`tokens.dart 裡沒有 ${className}`);
  const end = dart.indexOf('\n}\n', start);
  const body = dart.slice(start, end);
  return [...body.matchAll(/\/\/\/ `(--[a-z0-9-]+)`\n\s*final [A-Za-z<>]+ ([a-zA-Z0-9]+);/g)].map((m) => ({ token: m[1], field: m[2] }));
};
const colors = fieldsOf('TapColors');
const shadows = fieldsOf('TapShadows');
const known = new Set(tokens.map((token) => token.name));
for (const { token } of [...colors, ...shadows])
  if (!known.has(token)) throw new Error(`tokens.dart 的 ${token} 不在 tokens.json 裡`);

// 有單引號的用雙引號包（Dart 的 lint 不喜歡跳脫內層的引號）。
const quote = (text) => {
  if (text == null) return 'null';
  const escaped = text.replace(/\\/g, '\\\\').replace(/\$/g, '\\$');
  return text.includes("'") ? `"${escaped.replace(/"/g, '\\"')}"` : `'${escaped}'`;
};
const lines = [
  '// 由 app/tool/spec/token_specs.mjs 從 docs/extensions/tokens.json（主題 API 第 1 版的設計變數）與 tokens.dart 的欄位產生，',
  '// 不要手改；那兩份改了重跑那支腳本。',
  "import 'package:flutter/painting.dart';",
  '',
  "import 'tokens.dart';",
  '',
  '/// 一個設計變數的規格：型別、官方浅色與深色的寫法（CSS 原文，var() 照原樣）、主題能不能寫。',
  'class TokenSpec {',
  '  const TokenSpec(this.type, this.light, this.dark, {this.themeable = true});',
  '',
  '  /// tokens.json 的 types：color、paint、shadow、length、font-family、font-weight、text-transform、duration、easing、backdrop。',
  '  final String type;',
  '',
  '  /// 官方浅色、深色的寫法；沒寫的是 null（只屬於核心的那幾個不分深淺）。',
  '  final String? light;',
  '  final String? dark;',
  '',
  '  /// 主題能寫（false 是屬於核心的：介面大小與觸控尺寸）。',
  '  final bool themeable;',
  '',
  "  /// 這一套深淺的官方寫法：深色沒另外寫的照浅色（styles.css 的 `:root[data-scheme='dark']` 只蓋掉其中幾個）。",
  '  String? declared({required bool dark}) => dark ? (this.dark ?? light) : light;',
  '}',
  '',
  '/// 主題 API 的版本（theme.json 的 apiVersion 要等於它）。',
  `const tokenApiVersion = ${apiVersion};`,
  '',
  '/// 可以各寫一組顏色的 harness（有適配器的 CLI 的 ID，theme.json 的 `variants.*.harness`）。',
  `const tokenHarnesses = [${harnesses.map(quote).join(', ')}];`,
  '',
  '/// 每個設計變數（docs/extensions/tokens.json 的 tokens，照原本的順序）。',
  'const tokenSpecs = <String, TokenSpec>{',
  ...tokens.map(
    (token) =>
      `  ${quote(token.name)}: TokenSpec(${quote(token.type)}, ${quote(token.light ?? null)}, ${quote(token.dark ?? null)}${token.themeable === false ? ', themeable: false' : ''}),`,
  ),
  '};',
  '',
  '/// TapColors 的欄位各是哪個設計變數（照 tokens.dart 的順序）。',
  `const colorTokens = [${colors.map(({ token }) => quote(token)).join(', ')}];`,
  '',
  '/// [colors] 裡某個設計變數的顏色；不在 TapColors 裡的是 null。',
  'Color? colorOf(TapColors colors, String token) => switch (token) {',
  ...colors.map(({ token, field }) => `  ${quote(token)} => colors.${field},`),
  '  _ => null,',
  '};',
  '',
  '/// 換掉 [base] 裡 [values] 有給的顏色（鍵是設計變數的名稱）。',
  'TapColors colorsWith(TapColors base, Map<String, Color> values) => base.copyWith(',
  ...colors.map(({ token, field }) => `  ${field}: values[${quote(token)}],`),
  ');',
  '',
  '/// TapShadows 的欄位各是哪個設計變數。',
  `const shadowTokens = [${shadows.map(({ token }) => quote(token)).join(', ')}];`,
  '',
  '/// [shadows] 裡某個設計變數的陰影；不在 TapShadows 裡的是 null。',
  'List<BoxShadow>? shadowOf(TapShadows shadows, String token) => switch (token) {',
  ...shadows.map(({ token, field }) => `  ${quote(token)} => shadows.${field},`),
  '  _ => null,',
  '};',
  '',
  '/// 換掉 [base] 裡 [values] 有給的陰影（鍵是設計變數的名稱）；[insets] 是那幾個變數 inset 的那幾層（有給的換掉，空的也算）。',
  'TapShadows shadowsWith(',
  '  TapShadows base,',
  '  Map<String, List<BoxShadow>> values, {',
  '  Map<String, List<BoxShadow>> insets = const {},',
  '}) => TapShadows(',
  ...shadows.map(({ token, field }) => `  ${field}: values[${quote(token)}] ?? base.${field},`),
  '  insets: insets.isEmpty ? base.insets : {...base.insets, ...insets},',
  ');',
  '',
];
writeFileSync(out, lines.join('\n'));
console.log(`寫了 ${tokens.length} 個設計變數、${colors.length} 個顏色欄位、${shadows.length} 個陰影欄位到 ${out}`);
