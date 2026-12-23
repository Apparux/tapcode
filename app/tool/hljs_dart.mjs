// 把 highlight.js 的語法規則寫成 Dart（re_highlight 的 Mode）：App 的「代码高亮」（lib/plugins/code_highlight/）用 re_highlight
// 的解析器，它自帶的規則是 highlight.js 11.9；網頁端插件用的是 11.12（plugins/default/code-highlight 的 package.json）。兩版
// 規則不同的語言（LANGUAGES）照這裡產生的檔案登記（lib/plugins/code_highlight/languages/），蓋過 re_highlight 的那一份。
//
// 做法搬自 re_highlight 0.0.3 的 tool/gen_modes.js（MIT，Copyright (c) 2024 Reqable）：執行 highlight.js 的語言函式，把得到的
// 規則物件照 circular-json 0.5.9（MIT，Andrea Giammarchi）的格式序列化（同一個物件第二次出現時寫成「~第一次出現的路徑」），
// 再照 re_highlight 的寫法轉成 Mode（共用的規則放進 refs，常用的規則接 re_highlight 的 BACKSLASH_ESCAPE 這類常數）。
// 跟 gen_modes.js 不同的只有一處：字串裡被 circular-json 改寫的「~」照 circular-json 自己的還原方式改回來（gen_modes.js
// 只換掉整段程式碼裡的第一處）。產生的檔案帶 highlight.js 的授權（BSD-3-Clause）與該語言原檔的說明。
//
// highlight.js 升級（plugins/default/code-highlight）時重跑，接著執行 dart format 並跑上色測試：
//   NODE_PATH=<有 highlight.js 的 node_modules> node app/tool/hljs_dart.mjs [--out <資料夾>] [語言…]
// 根目錄的 package.json 也宣告同一版 highlight.js（devDependencies），確保 npm ci 可取得，兩邊的版本要一起改。
// 再用 tool/hljs_parity.mjs 重做比對的樣本。
import { createRequire } from 'node:module';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, '../..');
const require = createRequire(join(process.env.NODE_PATH ?? join(repo, 'node_modules'), 'x.js'));
const hljs = require('highlight.js/lib/core');
const { version } = require('highlight.js/package.json');
const languagesDir = dirname(require.resolve('highlight.js/lib/languages/dart.js'));
const license = readFileSync(join(dirname(require.resolve('highlight.js/package.json')), 'LICENSE'), 'utf8');

/// re_highlight（11.9）跟網頁端插件（11.12）規則不同、要照 11.12 產生的語言（見 test/plugins/code_highlight_parity_test.dart）。
const LANGUAGES = ['dart', 'java', 'perl', 'swift', 'typescript'];

/// 幾個語言用到的回呼：highlight.js 是函式，re_highlight 在 languages/lib/ 手寫了 Dart 版（gen_modes.js 換成這些名稱）。
const CALLBACKS = {
  // END_SAME_AS_BEGIN、SHEBANG（re_highlight 的 languages/lib/common.dart）。
  common: 'package:re_highlight/languages/lib/common.dart',
  // JSX 的標籤（isTrulyOpeningTag，re_highlight 的 languages/lib/javascript.dart；typescript.dart 轉接同一個）。
  javascript: 'package:re_highlight/languages/lib/javascript.dart',
  typescript: 'package:re_highlight/languages/lib/typescript.dart',
};

// 跟 gen_modes.js 一樣，把 highlight.js 裡的這兩個函式換成標記回呼名稱的版本（產生的 Dart 接 common.dart 的回呼）。
hljs.END_SAME_AS_BEGIN = (mode) =>
  Object.assign(mode, { 'on:begin': 'callbackOnBegin1', 'on:end': 'callbackOnEnd1' });
hljs.SHEBANG = (opts = {}) => {
  const beginShebang = /^#![ ]*\//;
  if (opts.binary) {
    opts.begin = [beginShebang, /.*\b/, opts.binary, /\b.*/]
      .map((re) => (typeof re === 'string' ? re : re.source))
      .join('');
  }
  return hljs.inherit(
    { scope: 'meta', begin: beginShebang, end: /$/, relevance: 0, 'on:begin': 'callbackOnBegin2' },
    opts,
  );
};

/// highlight.js 的常用規則（BACKSLASH_ESCAPE、C_LINE_COMMENT_MODE…）：re_highlight 有同名的 Dart 常數，直接接上。
const modeEntries = Object.entries(hljs).filter(
  ([k]) => /^[A-Z]/.test(k) && !k.endsWith('_RE') && typeof hljs[k] !== 'function' && hljs[k] != hljs,
);

// ---- circular-json 0.5.9 的 stringify（MIT，Andrea Giammarchi） ----
const specialChar = '~';
const safeSpecialChar = '\\x' + ('0' + specialChar.charCodeAt(0).toString(16)).slice(-2);
const escapedSafeSpecialChar = '\\' + safeSpecialChar;
const specialCharRG = new RegExp(safeSpecialChar, 'g');
const safeStartWithSpecialCharRG = new RegExp('(?:^|([^\\\\]))' + escapedSafeSpecialChar);

function circularStringify(root, replacer) {
  let doNotIgnore = false;
  const path = [];
  let all = [root];
  const seen = [root];
  const mapp = [specialChar];
  let last = root;
  let lvl = 1;
  let i;
  return JSON.stringify(root, function (key, value) {
    value = replacer.call(this, key, value);
    if (doNotIgnore) {
      if (last !== this) {
        i = lvl - all.indexOf(this) - 1;
        lvl -= i;
        all.splice(lvl, all.length);
        path.splice(lvl - 1, path.length);
        last = this;
      }
      if (typeof value === 'object' && value) {
        // 不是指向上層的物件才放進路徑的堆疊（指向上層的已經在裡面）。
        if (all.indexOf(value) < 0) all.push((last = value));
        lvl = all.length;
        i = seen.indexOf(value);
        if (i < 0) {
          i = seen.push(value) - 1;
          path.push(('' + key).replace(specialCharRG, safeSpecialChar));
          mapp[i] = specialChar + path.join(specialChar);
        } else {
          value = mapp[i];
        }
      } else if (typeof value === 'string') {
        // 字串裡的「~」改寫，免得跟路徑混淆（只換第一個，還原時也只看第一個）。
        value = value.replace(safeSpecialChar, escapedSafeSpecialChar).replace(specialChar, safeSpecialChar);
      }
    }
    doNotIgnore = true;
    return value;
  });
}

/// circular-json 的還原：字串裡被改寫的「~」改回來。
const unescapeTilde = (value) =>
  value.replace(safeStartWithSpecialCharRG, '$1' + specialChar).replace(escapedSafeSpecialChar, safeSpecialChar);

// ---- gen_modes.js 的轉換（MIT，Reqable） ----
function shallowClone(value) {
  return Array.isArray(value) ? [...value] : { ...value };
}

function generateLanguage(name) {
  const factory = require(join(languagesDir, `${name}.js`));
  let ownCallback = false;
  let commonCallback = false;
  const json = circularStringify(factory(hljs), (key, value) => {
    if (value instanceof RegExp) return value.source;
    for (const entry of modeEntries) if (entry[1] === value) return entry[0];
    // 陣列與不是規則的物件不能變成路徑（不然 Dart 那邊會把它們當成 Mode）。
    if (Array.isArray(value)) return shallowClone(value);
    if (['keywords', 'className', 'scope', 'beginScope', 'endScope'].includes(key) && value && typeof value === 'object') {
      return shallowClone(value);
    }
    if (key === 'on:begin' || key === 'on:end') {
      if (typeof value === 'function') {
        ownCallback = true;
        return key === 'on:begin' ? 'callbackOnBegin' : 'callbackOnEnd';
      }
      commonCallback = true;
    }
    return value;
  });
  const mode = JSON.parse(json);
  const refs = {};
  parseRefs(mode, mode, refs);
  const imports = ["import 'package:re_highlight/re_highlight.dart';"];
  if (ownCallback) {
    if (!CALLBACKS[name]) throw new Error(`${name} 有自己的回呼，re_highlight 沒有對應的 Dart 版`);
    imports.push(`import '${CALLBACKS[name]}';`);
  }
  if (commonCallback) imports.push(`import '${CALLBACKS.common}';`);
  const variable = `lang${name.charAt(0).toUpperCase()}${name.slice(1)}`;
  return { imports, code: `final ${variable} = ${generateLanguageCode(mode, refs)};` };
}

function generateLanguageCode(obj, refs) {
  const modeCode = generateModeCode(obj, refs, true);
  const refsCode = Object.entries(refs)
    .map(([key, value]) => `'${key}': ${generateModeCode(value, refs, false)}`)
    .join(',');
  return `Mode(refs: {${refsCode}}, ${modeCode.slice(5)}`;
}

function generateModeCode(obj, refs, useRef) {
  if (obj === null) return 'null';
  if (typeof obj === 'string') {
    if (obj === 'self') return 'Mode(self: true)';
    for (const entry of modeEntries) if (entry[0] === obj) return entry[0];
    if (obj.startsWith(specialChar)) return `Mode(ref: '${obj}')`;
    throw new Error(`字串 '${obj}' 不該出現在這裡`);
  }
  if (useRef) {
    for (const [key, value] of Object.entries(refs)) if (obj === value) return `Mode(ref: '${key}')`;
  }
  const fields = [];
  for (let [key, value] of Object.entries(obj)) {
    if (['binary', 'exports'].includes(key)) continue;
    if (key === 'case_insensitive') key = 'caseInsensitive';
    const ref = Object.entries(refs).find(([name, target]) => value === name || value === target);
    if (ref) {
      fields.push(`${key}: Mode(ref: '${ref[0]}')`);
      continue;
    }
    switch (key) {
      case 'starts':
        fields.push(`${key}: ${generateModeCode(value, refs, useRef)}`);
        break;
      case 'contains':
      case 'variants':
        fields.push(
          value === null
            ? `${key}: null`
            : `${key}: <Mode>[${value.flat(1).map((e) => generateModeCode(e, refs, useRef)).join(',')}]`,
        );
        break;
      case 'className':
      case 'scope':
      case 'beginScope':
      case 'endScope':
        // highlight.js 的 undefined 跟 null 不同，Dart 只有 null：className 是 null 時寫成 'delete'（re_highlight 照這個刪掉）。
        if (key === 'scope' && obj.className === null) value = null;
        if (key === 'className' && value === null) value = 'delete';
        if (value === null) fields.push(`${key}: null`);
        else if (typeof value === 'string') fields.push(`${key}: '${value}'`);
        else fields.push(`${key}: <int, String>{${Object.entries(value).map(([k, v]) => `${k}: '${v}',`).join('')}}`);
        break;
      case 'end':
        // highlight.js 有的規則寫 `end: true`（等同沒有寫）。
        fields.push(typeof value === 'boolean' ? `${key}: null` : `${key}: ${dartValue(value)}`);
        break;
      case 'on:begin':
        fields.push(`onBegin: ${value}`);
        break;
      case 'on:end':
        fields.push(`onEnd: ${value}`);
        break;
      default:
        fields.push(Array.isArray(value) && value.length === 0 ? `${key}: <String>[]` : `${key}: ${dartValue(value)}`);
        break;
    }
  }
  return `Mode(${fields.join(',')})`;
}

/// JSON 的值寫成 Dart 的字面值（字串照 JSON 的跳脫，Dart 也認得；`$` 在 writeLanguage 統一跳脫）。
function dartValue(value) {
  return JSON.stringify(value, (key, item) => (typeof item === 'string' ? unescapeTilde(item) : item));
}

function parseRefs(root, node, refs) {
  if (!node) return;
  if (typeof node === 'string') {
    if (node.startsWith(specialChar) && refs[node] === undefined) refs[node] = findInstance(root, node);
    return;
  }
  if (Array.isArray(node)) {
    node.forEach((e) => parseRefs(root, e, refs));
    return;
  }
  if (typeof node !== 'object') return;
  for (const value of Object.values(node)) parseRefs(root, value, refs);
}

function findInstance(root, ref) {
  let node = root;
  for (const piece of ref.split(specialChar).slice(1)) node = node?.[piece];
  if (node === undefined) throw new Error(`找不到 ${ref}`);
  return node;
}

/// 原檔開頭的說明（Language、Author…；typescript 的原檔另帶 javascript 的那一段）。
function headerOf(name) {
  const source = readFileSync(join(languagesDir, `${name}.js`), 'utf8');
  const blocks = source.match(/\/\*\s*\nLanguage:[\s\S]*?\*\//g) ?? [];
  const text = blocks
    .map((block) =>
      block
        .replace(/^\/\*\s*\n/, '')
        .replace(/\s*\*\/$/, '')
        .split('\n')
        .map((line) => `//   ${line}`.trimEnd())
        .join('\n'),
    )
    .join('\n//\n');
  if (blocks.length < 2) return text;
  // typescript：原檔把它延伸的 javascript 規則整份包進來再改，產生的也是完整的一份，不動 re_highlight 登記的 javascript。
  return `${text}\n// （原檔把它延伸的語言整份包進來；這裡產生的是完整的一份，跟 re_highlight 登記的那個語言不共用。）`;
}

function writeLanguage(name, dir) {
  const { imports, code } = generateLanguage(name);
  const file = join(dir, `${name}.dart`);
  const header = [
    `// 產生的檔案，不要手改：由 app/tool/hljs_dart.mjs 從 highlight.js ${version} 的 lib/languages/${name}.js 產生，`,
    '// 給「代码高亮」的 Dart 版蓋過 re_highlight 裡 highlight.js 11.9 的那一份（lib/plugins/code_highlight/highlight.dart）。',
    '//',
    '// 語法規則出自 highlight.js（https://github.com/highlightjs/highlight.js），原檔的說明：',
    headerOf(name),
    '//',
    '// highlight.js 的授權：',
    ...license
      .trimEnd()
      .split('\n')
      .map((line) => `//   ${line}`.trimEnd()),
    '',
  ].join('\n');
  // Dart 的字串裡 `$` 要跳脫（產生的程式碼只有字串裡會有 `$`）。
  writeFileSync(file, `${header}\n${imports.join('\n')}\n\n${code.replace(/\$/g, '\\$')}\n`);
  return file;
}

const args = process.argv.slice(2);
const outIndex = args.indexOf('--out');
const out = outIndex >= 0 ? args.splice(outIndex, 2)[1] : join(repo, 'app/lib/plugins/code_highlight/languages');
mkdirSync(out, { recursive: true });
for (const name of args.length ? args : LANGUAGES) console.log(`highlight.js ${version}：${writeLanguage(name, out)}`);
