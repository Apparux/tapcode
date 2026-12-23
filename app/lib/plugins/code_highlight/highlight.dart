// 「代码高亮」插件的 Dart 版：對應 plugins/default/code-highlight/src/highlight.ts（highlight.js 11 的約 40 種語言與別名、
// 太大的不上色、認不得的語言不猜）與 web/src/styles.css 的 `.hljs-*` 配色規則（顏色是 --hl-*，見 spans.dart）。
// - 規則：re_highlight（highlight.js 11.9 逐條搬成 Dart 的語法規則與解析器，MIT），只登記網頁端插件收的那幾種語言；
//   認不得的語言、沒標語言的程式碼不上色、不猜（猜錯比不上色更糟）。網頁端插件是 11.12：兩版規則不同的五種（dart、java、
//   perl、swift、typescript）改用 languages/ 裡由 tool/hljs_dart.mjs 照 11.12 產生的規則（BSD-3-Clause，見各檔的檔頭），
//   蓋過 re_highlight 的那一份；javascript 照舊用 re_highlight 的（11.12 的 typescript 自帶一份延伸的 javascript 規則，
//   只共用 re_highlight 手寫的 JSX 標籤判斷，兩版一樣）。
// - 分類照 CSS 的層疊算（[HlKind]）：`.hljs-title.class_` 是型別色、`.hljs-meta .hljs-keyword` 是 meta 的灰，沒有規則的
//   （`.hljs-subst`、`.hljs-params`…）跟外層同色；註解與 `.hljs-emphasis` 斜體、`.hljs-strong` 加粗，往裡面繼承。
// - 同一段程式碼常常重畫（對話一直在更新）：最近上過色的結果記一份，不重算。很大的（檔案預覽）在另一個 isolate 算
//   （[highlightRunsLater]；網頁版照樣在這裡算）。
import 'package:flutter/foundation.dart';
import 'package:re_highlight/re_highlight.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/csharp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/diff.dart';
import 'package:re_highlight/languages/dockerfile.dart';
import 'package:re_highlight/languages/elixir.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/graphql.dart';
import 'package:re_highlight/languages/haskell.dart';
import 'package:re_highlight/languages/ini.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/latex.dart';
import 'package:re_highlight/languages/lua.dart';
import 'package:re_highlight/languages/makefile.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/nginx.dart';
import 'package:re_highlight/languages/objectivec.dart';
import 'package:re_highlight/languages/php.dart';
import 'package:re_highlight/languages/powershell.dart';
import 'package:re_highlight/languages/protobuf.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/r.dart';
import 'package:re_highlight/languages/ruby.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/scala.dart';
import 'package:re_highlight/languages/scss.dart';
import 'package:re_highlight/languages/shell.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';

// highlight.js 11.12 的規則（網頁端插件的版本），蓋過 re_highlight 裡 11.9 的那一份。
import 'languages/dart.dart';
import 'languages/java.dart';
import 'languages/perl.dart';
import 'languages/swift.dart';
import 'languages/typescript.dart';

/// 收的語言（跟網頁端插件的 LANGUAGES 同一份）：改用惰性工廠，用到該語言時才展開語法樹並向引擎登記。
final Map<String, Mode Function()> _languageFactories = {
  'bash': () => langBash,
  'c': () => langC,
  'cpp': () => langCpp,
  'csharp': () => langCsharp,
  'css': () => langCss,
  'dart': () => langDart,
  'diff': () => langDiff,
  'dockerfile': () => langDockerfile,
  'elixir': () => langElixir,
  'go': () => langGo,
  'graphql': () => langGraphql,
  'haskell': () => langHaskell,
  'ini': () => langIni,
  'java': () => langJava,
  'javascript': () => langJavascript,
  'json': () => langJson,
  'kotlin': () => langKotlin,
  'latex': () => langLatex,
  'lua': () => langLua,
  'makefile': () => langMakefile,
  'markdown': () => langMarkdown,
  'nginx': () => langNginx,
  'objectivec': () => langObjectivec,
  'perl': () => langPerl,
  'php': () => langPhp,
  'powershell': () => langPowershell,
  'protobuf': () => langProtobuf,
  'python': () => langPython,
  'r': () => langR,
  'ruby': () => langRuby,
  'rust': () => langRust,
  'scala': () => langScala,
  'scss': () => langScss,
  'shell': () => langShell,
  'sql': () => langSql,
  'swift': () => langSwift,
  'typescript': () => langTypescript,
  'xml': () => langXml,
  'yaml': () => langYaml,
};

/// 語法內部透過 `subLanguage` 嵌入的子語言：登記主語言時一併按需登記，確保內嵌 `<style>`／`<script>` 等上色一致。
const _subLanguages = <String, List<String>>{
  'dart': ['markdown'],
  'dockerfile': ['bash'],
  'javascript': ['xml', 'css', 'graphql'],
  'markdown': ['xml'],
  'shell': ['bash'],
  'typescript': ['xml', 'css', 'graphql'],
  'xml': ['css', 'javascript'],
  'yaml': ['ruby'],
};

/// highlight.js 各語法內建的別名（供 [highlightLanguage] 在不實例化全部語法樹的情況下 O(1) 判定並保持原樣回傳）。
const _builtinAliases = <String, String>{
  'h': 'c',
  'cc': 'cpp',
  'h++': 'cpp',
  'hpp': 'cpp',
  'hh': 'cpp',
  'hxx': 'cpp',
  'cxx': 'cpp',
  'c#': 'csharp',
  'golang': 'go',
  'gql': 'graphql',
  'jsp': 'java',
  'kts': 'kotlin',
  'ktm': 'kotlin',
  'ktx': 'kotlin',
  'mk': 'makefile',
  'mak': 'makefile',
  'make': 'makefile',
  'mkdown': 'markdown',
  'mkd': 'markdown',
  'nginxconf': 'nginx',
  'mm': 'objectivec',
  'obj-c': 'objectivec',
  'obj-c++': 'objectivec',
  'objective-c++': 'objectivec',
  'pl': 'perl',
  'pm': 'perl',
  'pwsh': 'powershell',
  'ps': 'powershell',
  'gyp': 'python',
  'ipython': 'python',
  'gemspec': 'ruby',
  'podspec': 'ruby',
  'thor': 'ruby',
  'irb': 'ruby',
  'shellsession': 'shell',
  'xhtml': 'xml',
  'rss': 'xml',
  'atom': 'xml',
  'xjb': 'xml',
  'xsd': 'xml',
  'xsl': 'xml',
  'plist': 'xml',
  'wsf': 'xml',
};

/// Markdown 裡常見的別名（highlight.js 自己也認得一些，這裡補它不認得的；跟網頁端插件的 ALIASES 同一份）。
const highlightAliases = <String, String>{
  'ts': 'typescript',
  'tsx': 'typescript',
  'mts': 'typescript',
  'cts': 'typescript',
  'js': 'javascript',
  'jsx': 'javascript',
  'mjs': 'javascript',
  'cjs': 'javascript',
  'sh': 'bash',
  'zsh': 'bash',
  'console': 'shell',
  'terminal': 'shell',
  'py': 'python',
  'rs': 'rust',
  'yml': 'yaml',
  'html': 'xml',
  'svg': 'xml',
  'vue': 'xml',
  'toml': 'ini',
  'conf': 'ini',
  'env': 'bash',
  'jsonc': 'json',
  'json5': 'json',
  'cs': 'csharp',
  'c++': 'cpp',
  'kt': 'kotlin',
  'rb': 'ruby',
  'md': 'markdown',
  'patch': 'diff',
  'ps1': 'powershell',
  'objc': 'objectivec',
  'proto': 'protobuf',
  'tex': 'latex',
  'ex': 'elixir',
  'exs': 'elixir',
  'hs': 'haskell',
  'docker': 'dockerfile',
};

/// 對話裡太大的程式碼區塊不上色（上色要時間，手機上會卡）。
const highlightLimit = 60000;

/// 檔案預覽可以給比較大的上限（網頁端 Preview.tsx 的 HIGHLIGHT_LIMIT）。
const previewHighlightLimit = 300000;

Highlight? _engine;
final _registered = <String>{};

Highlight _ensureLanguage(String name) {
  final engine = _engine ??= Highlight();
  final canonical = _builtinAliases[name] ?? name;
  void register(String lang) {
    if (!_registered.add(lang)) return;
    final factory = _languageFactories[lang];
    if (factory == null) {
      _registered.remove(lang);
      return;
    }
    engine.registerLanguage(lang, factory());
    final subs = _subLanguages[lang];
    if (subs != null) {
      for (final sub in subs) {
        register(sub);
      }
    }
  }

  register(canonical);
  return engine;
}

/// 要交給上色的語言名稱（別名換成正式的名稱）；認不得時是 null。不觸發任何語法樹實例化。
String? highlightLanguage(String language) {
  final wanted = language.toLowerCase();
  final name = highlightAliases[wanted] ?? wanted;
  return _languageFactories.containsKey(name) || _builtinAliases.containsKey(name) ? name : null;
}

/// 上色的分類（styles.css 裡 --hl-* 的那幾個顏色）。
enum HlKind { keyword, string, number, comment, function, type, attr, meta, addition, deletion }

/// 上好色的一段字：分類（沒有規則時是 null，照程式碼原本的字色）、斜體、粗體。
typedef HlRun = ({String text, HlKind? kind, bool italic, bool bold});

/// 一個 `.hljs-*` 元素自己的顏色規則（styles.css 的 `:is(.md pre, .preview-text.is-code) .hljs-*`）。[first] 是第一個
/// class 去掉 `hljs-`（`title.class` 這種分層的名稱，後面幾層是 `class_` 這類）；[inMeta] 是外層有 `.hljs-meta`。
HlKind? _rule(String first, List<String> rest, {required bool inMeta}) {
  // 兩個 class 的選擇器比一個的優先：`.hljs-meta .hljs-keyword`、`.hljs-title.class_`。
  if (first == 'keyword' && inMeta) return HlKind.meta;
  if (first == 'title' && rest.contains('class_')) return HlKind.type;
  return switch (first) {
    'keyword' || 'selector-tag' || 'literal' || 'doctag' || 'section' => HlKind.keyword,
    'string' || 'regexp' || 'char' || 'template-tag' => HlKind.string,
    'number' || 'symbol' || 'bullet' || 'link' => HlKind.number,
    'comment' || 'quote' => HlKind.comment,
    'title' || 'name' || 'selector-id' => HlKind.function,
    'type' || 'built_in' || 'selector-class' => HlKind.type,
    'attr' ||
    'attribute' ||
    'variable' ||
    'template-variable' ||
    'property' ||
    'selector-attr' ||
    'selector-pseudo' => HlKind.attr,
    'meta' => HlKind.meta,
    'addition' => HlKind.addition,
    'deletion' => HlKind.deletion,
    _ => null,
  };
}

typedef _Frame = ({HlKind? kind, bool italic, bool bold, bool meta});

/// 把 highlight.js 的節點樹走成一段一段的字，每一段照 CSS 的層疊算出顏色。
class _RunRenderer implements HighlightRenderer {
  final runs = <HlRun>[];
  final _stack = <_Frame>[(kind: null, italic: false, bold: false, meta: false)];

  @override
  void addText(String text) {
    if (text.isEmpty) return;
    final top = _stack.last;
    final last = runs.lastOrNull;
    if (last != null && last.kind == top.kind && last.italic == top.italic && last.bold == top.bold) {
      runs[runs.length - 1] = (text: last.text + text, kind: last.kind, italic: last.italic, bold: last.bold);
    } else {
      runs.add((text: text, kind: top.kind, italic: top.italic, bold: top.bold));
    }
  }

  @override
  void openNode(DataNode node) {
    final parent = _stack.last;
    final scope = node.scope;
    // 根節點與嵌在裡面的另一種語言（`language:xml`，class 是 language-xml，沒有規則）：跟外層一樣。
    if (scope == null || scope.startsWith('language:')) {
      _stack.add(parent);
      return;
    }
    // 分層的名稱：`title.class` → class 是 `hljs-title class_`（第二層起後面加底線，跟 highlight.js 的 scopeToCSSClass 一樣）。
    final pieces = scope.split('.');
    final first = pieces.first;
    final rest = [for (final (index, piece) in pieces.skip(1).indexed) '$piece${'_' * (index + 1)}'];
    _stack.add((
      kind: _rule(first, rest, inMeta: parent.meta) ?? parent.kind,
      italic: parent.italic || first == 'comment' || first == 'quote' || first == 'emphasis',
      bold: parent.bold || first == 'strong',
      meta: parent.meta || first == 'meta',
    ));
  }

  @override
  void closeNode(DataNode node) {
    if (_stack.length > 1) _stack.removeLast();
  }
}

HighlightResult? _parse(String code, String language, int limit) {
  final name = highlightLanguage(language);
  if (name == null || code.length > limit) return null;
  final engine = _ensureLanguage(name);
  final canonical = _builtinAliases[name] ?? name;
  try {
    return engine.highlight(code: code, language: canonical, ignoreIllegals: true);
  } catch (_) {
    return null;
  }
}

/// 上色的結果照 HTML 寫出來（跟網頁端插件的 highlight 一樣：認不得的語言、太大時是 null，字都跳脫過）。測試用來對照
/// 網頁端的案例。
String? highlightHtml(String code, String language, [int limit = highlightLimit]) =>
    _parse(code, language, limit)?.toHtml();

/// 最近上過色的（語言、程式碼 → 結果）：同時受筆數與總字元數上限約束。
final _recent = <(String, String), List<HlRun>?>{};
var _recentChars = 0;
const _recentMax = 64;
const _recentCharBudget = 256 * 1024;

/// 目前上色快取的筆數、總字元數與已載入語法數。
({int entries, int chars, int loadedLanguages}) highlightCacheStats() => (
  entries: _recent.length,
  chars: _recentChars,
  loadedLanguages: _registered.length,
);

/// 清空上色結果快取與已登記的語法實例。
void clearHighlightCache() {
  _recent.clear();
  _recentChars = 0;
  _registered.clear();
  _engine = null;
}

/// 照語言把程式碼切成上好色的幾段；認不得的語言、太大時是 null（照原文畫）。
List<HlRun>? highlightRuns(String code, String language, [int limit = highlightLimit]) {
  if (code.length > limit) return null;
  final key = (language, code);
  if (_recent.containsKey(key)) {
    // 用過的移到最後（最近用過的留著）。
    final runs = _recent.remove(key);
    return _recent[key] = runs;
  }
  final runs = _runsOf(code, language, limit);
  _recent[key] = runs;
  _recentChars += code.length;
  while (_recent.length > _recentMax || (_recentChars > _recentCharBudget && _recent.length > 1)) {
    final oldest = _recent.keys.first;
    _recent.remove(oldest);
    _recentChars -= oldest.$2.length;
  }
  return runs;
}

List<HlRun>? _runsOf(String code, String language, int limit) {
  final result = _parse(code, language, limit);
  if (result == null) return null;
  final renderer = _RunRenderer();
  result.render(renderer);
  // 解析器沒有吐出任何字（不該發生）：照原文。
  return renderer.runs.isEmpty ? null : renderer.runs;
}

List<HlRun>? _runsInIsolate((String, String, int) job) => _runsOf(job.$1, job.$2, job.$3);

/// 跟 [highlightRuns] 一樣，大的程式碼在另一個 isolate 算（原生；網頁版照樣在這裡算），不卡住畫面。
Future<List<HlRun>?> highlightRunsLater(String code, String language, [int limit = previewHighlightLimit]) async {
  if (code.length < 20000 || kIsWeb) return highlightRuns(code, language, limit);
  if (highlightLanguage(language) == null || code.length > limit) return null;
  return compute(_runsInIsolate, (code, language, limit));
}
