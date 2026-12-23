// 主題包的驗證與過濾（docs/extensions/themes.md 的 T-xx 規則），逐段搬自網頁端 scripts/theme-check/themeCheck.ts 的 checkTheme：
// App 套用主題時用它，不合規則的設計變數一律不套，跟網頁端一樣。只搬會影響套用結果的那幾段：
// - 清單能不能用（T-01 的 id、T-02 的名稱與版本、apiVersion、T-03 的變體）：不能用的主題照官方的「默认」畫。
// - 第一層的設計變數（T-10 只能寫可主題化的變數、T-11 值合乎型別、T-12 引用存在而且不循環、T-15 動畫時間的上限）；
//   程式碼區塊沒寫自己的底色、邊框時跟著主題寫的終端底色、邊框；終端的配色（--term-*）另外放一段（這台裝置可以關掉）；
//   跟著 CLI 換的配色（`variants.*.harness`）不能寫終端的配色。
// 不搬的（只產生報告、不影響套用的）：對比度與語意顏色的檢查（T-13、T-14）、檔案與授權的報告（T-04、T-32–T-37）、預覽的顏色。
// 第二層的樣式（theme.css）有原文時照 theme/theme_css.dart 過濾（T-20–T-25，主題第五步），結果在 [ThemeBuild.sheet]；主題自帶
// 的字體（清單的 fonts）照 theme/theme_fonts.dart 的 themeFontFaces 過濾（T-30）、state/theme_font_loader.dart 登記（T-31，主題
// 第四步）。測試在 test/logic/theme_check_test.dart（網頁端 themeCheck.test.ts 的案例一起搬過來）、test/theme_css_test.dart
// 與 test/theme_fonts_test.dart。
import '../theme/css_value.dart';
import '../theme/theme_css.dart';
import '../theme/token_specs.dart';

/// 一個沒通過的規則：規則編號（T-xx）與哪個設計變數（跟清單有關的是空的）。
typedef ThemeProblem = ({String rule, String token});

/// 一套深淺（light 或 dark）通過驗證的設計變數（值是去掉前後空白的原文）。
class ThemeVariantTokens {
  const ThemeVariantTokens({this.general = const {}, this.terminal = const {}, this.harness = const {}});

  /// 終端配色以外的（含照終端補上的 --code-bg、--code-border）。
  final Map<String, String> general;

  /// 終端的配色（--term-*）：這台裝置在主題頁關掉「终端配色」時整段不套。
  final Map<String, String> terminal;

  /// 各 harness 自己的那一組（蓋過 [general]）。
  final Map<String, Map<String, String>> harness;
}

/// 驗證的結果（網頁端 checkTheme 的 ThemeOutput 裡套用要用的部分）。
class ThemeBuild {
  const ThemeBuild({
    required this.usable,
    this.problems = const [],
    this.schemes = const [],
    this.terminal = const [],
    this.variants = const {},
    this.css = false,
    this.fonts = false,
    this.sheet,
  });

  /// 清單本身能用（id、名稱、版本、變體都對）：不能用的主題不能選，能用但有錯的只套通過的部分。
  final bool usable;
  final List<ThemeProblem> problems;

  /// 主題有的深淺（浅色在前）。
  final List<String> schemes;

  /// 帶了終端配色（--term-* 裡底色、邊框以外的）的那幾套：主題頁有「终端配色」開關。
  final List<String> terminal;
  final Map<String, ThemeVariantTokens> variants;

  /// 清單寫了第二層的樣式檔（theme.css，過濾好的在 [sheet]）、主題自帶的字體（theme/theme_fonts.dart 載入與接字）。
  final bool css;
  final bool fonts;

  /// 過濾好的掛勾樣式（theme.css）；沒寫樣式檔、還沒讀到原文時是 null。
  final ThemeSheet? sheet;

  bool get ok => problems.isEmpty;
}

final _id = RegExp(r'^[a-z0-9][a-z0-9-]{0,38}[a-z0-9]$');
final _semver = RegExp(r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$');
final _forbidden = RegExp(r'expression\s*\(|javascript:|[@{};\\<>]|/\*|\*/|!', caseSensitive: false);
final _hexWord = RegExp(r'^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$', caseSensitive: false);
final _nameWord = RegExp(r'^[a-z]+$', caseSensitive: false);
final _length = RegExp(r'^-?(\d+\.?\d*|\.\d+)(px|rem|em)$');

const _colorFunctions = {
  'rgb',
  'rgba',
  'hsl',
  'hsla',
  'hwb',
  'lab',
  'lch',
  'oklab',
  'oklch',
  'color',
  'color-mix',
  'light-dark',
};
const _gradients = {
  'linear-gradient',
  'radial-gradient',
  'conic-gradient',
  'repeating-linear-gradient',
  'repeating-radial-gradient',
  'repeating-conic-gradient',
};
const _genericFonts = {
  'sans-serif',
  'serif',
  'monospace',
  'system-ui',
  'ui-sans-serif',
  'ui-serif',
  'ui-monospace',
  'cursive',
};
const _durationLimits = {'--dur-fast': 200, '--dur': 400, '--dur-panel': 600};

/// 有範圍的長度（px；em、rem 照 16px 算）：超出範圍會影響版面或看不清楚。
const _lengthLimits = <String, (double, double)>{
  '--focus-ring-width': (1, 4),
  '--focus-ring-offset': (0, 4),
  '--greeting-size': (18, 36),
  '--quote-pad': (0, 16),
  '--ui-letter-spacing': (-0.8, 1.6),
  '--radius-xs': (0, 9999),
  '--radius-sm': (0, 9999),
  '--radius-md': (0, 9999),
  '--radius-lg': (0, 9999),
  '--radius-xl': (0, 9999),
  '--radius-pill': (0, 9999),
};

/// 動畫時間的上限（ms，T-15）與有範圍的長度（px）：套用主題時經 var() 引用來的值照這兩份夾住（theme/theme_sizes.dart）。
const tokenDurationLimits = _durationLimits;
const tokenLengthLimits = _lengthLimits;

/// 一個值裡用到的 var(--…)。
List<String> cssReferences(String value) {
  final found = <String>[];
  walkCss(parseCss(value), (node) {
    if (node is CssFunction && node.lower == 'var') {
      final first = node.nodes.whereType<CssWord>().firstOrNull;
      if (first != null) found.add(first.value);
    }
  });
  return found;
}

bool _isVar(CssNode node) => node is CssFunction && node.lower == 'var';

/// 函式裡有沒有字串（顏色從來不會有；核心有些地方把顏色寫進 HTML，帶引號的值不能放行）。
bool _hasString(CssNode node) => node is CssString || (node is CssFunction && node.nodes.any(_hasString));

bool _isColorNode(CssNode node) {
  if (_isVar(node)) return true;
  if (node is CssWord) return _hexWord.hasMatch(node.value) || _nameWord.hasMatch(node.value);
  return node is CssFunction && _colorFunctions.contains(node.lower) && !_hasString(node);
}

bool _isLength(CssNode node) =>
    _isVar(node) || (node is CssWord && (node.value == '0' || _length.hasMatch(node.value)));

/// 字體清單：最後要是通用字體；合格傳回 null。
String? checkFontFamily(String value) {
  final parts = [
    for (final part in value.split(','))
      if (part.trim().isNotEmpty) part.trim(),
  ];
  if (parts.isEmpty) return '字体清单是空的';
  final name = RegExp(r'''^("[^"]{1,60}"|'[^']{1,60}'|[A-Za-z0-9 _-]{1,60})$''');
  if (parts.any((part) => !name.hasMatch(part))) return '字体名称只能是引号里的名称或简单的名称';
  if (!_genericFonts.contains(parts.last.toLowerCase())) return '字体清单最后要接通用字体（sans-serif、serif 或 monospace）';
  return null;
}

/// 照型別檢查設計變數的值（themeCheck.ts 的 checkValue）；合格傳回 null，否則傳回原因。[assets] 是主題列出的圖檔。
String? checkTokenValue(String type, String value, Set<String> assets, [String name = '']) {
  final text = value.trim();
  if (text.isEmpty) return '值是空的';
  if (text.length > 400) return '值太长';
  if (_forbidden.hasMatch(text)) return '值里有不允许的字符（@ { } ; \\ < > ! 或注释）';
  final urls = <String>[];
  final all = parseCss(text);
  walkCss(all, (node) {
    if (node is CssFunction && node.lower == 'url') {
      urls.add(stringifyCss(node.nodes).trim().replaceAll(RegExp(r'''^['"]|['"]$'''), ''));
    }
  });
  if (urls.isNotEmpty) {
    if (type != 'paint') return '只有 paint 类型的变量能用 url()';
    for (final url in urls) {
      if (!assets.contains(url.replaceFirst(RegExp(r'^\./'), ''))) return 'url() 只能指向 assets 里列出的图档：$url';
    }
  }
  final nodes = meaningful(all);
  final single = nodes.length == 1 ? nodes.single : null;
  switch (type) {
    case 'color':
      return single != null && _isColorNode(single) ? null : '要是一个颜色';
    case 'paint':
      if (text == 'none') return null;
      // 最多 4 層，用逗號分開；只有最後一層能是顏色（跟 background 一樣）。
      final layers = splitCss(nodes, ',');
      if (layers.length > 4) return '最多 4 层';
      for (final (index, layer) in layers.indexed) {
        final only = layer.firstOrNull;
        final image = only is CssFunction && (_gradients.contains(only.lower) || only.lower == 'url');
        final color = only != null && _isColorNode(only) && index == layers.length - 1;
        if (layer.length > 1 || !(image || color)) return '要是颜色、渐层或主题自己的图档（最多 4 层，颜色只能放最后一层）';
      }
      return null;
    case 'shadow':
      if (text == 'none') return null;
      final layers = text.split(RegExp(r',(?![^(]*\))'));
      if (layers.length > 4) return '阴影最多 4 层';
      for (final layer in layers) {
        final parts = meaningful(parseCss(layer));
        if (parts.isEmpty ||
            parts.any(
              (node) => !(_isLength(node) || _isColorNode(node) || (node is CssWord && node.value == 'inset')),
            )) {
          return '阴影只能有长度、颜色与 inset';
        }
      }
      return null;
    case 'length':
      if (single == null || !_isLength(single)) return '要是 0，或带 px、rem、em 的数字';
      final limit = _lengthLimits[name];
      final match = RegExp(r'^(-?[\d.]+)(px|rem|em)?$').firstMatch(text);
      if (limit == null || match == null) return null;
      final number = double.tryParse(match[1]!);
      if (number == null) return null;
      final px = number * (match[2] != null && match[2] != 'px' ? 16 : 1);
      return px < limit.$1 || px > limit.$2 ? '要在 ${_trim(limit.$1)}px 到 ${_trim(limit.$2)}px 之间' : null;
    case 'font-family':
      return checkFontFamily(text);
    case 'font-weight':
      return RegExp(r'^[1-9]00$').hasMatch(text) || (single != null && _isVar(single)) ? null : '要是 100 到 900';
    case 'text-transform':
      return const ['none', 'uppercase', 'lowercase', 'capitalize'].contains(text)
          ? null
          : '只能是 none、uppercase、lowercase、capitalize';
    case 'duration':
      final match = RegExp(r'^(\d+\.?\d*)(ms|s)$').firstMatch(text);
      if (match == null) return single != null && _isVar(single) ? null : '要是带 ms 或 s 的时间';
      final ms = double.parse(match[1]!) * (match[2] == 's' ? 1000 : 1);
      final limit = _durationLimits[name];
      return limit != null && ms > limit ? '不能超过 ${limit}ms（T-15）' : null;
    case 'easing':
      return RegExp(r'^(ease|linear|ease-in|ease-out|ease-in-out)$').hasMatch(text) ||
              RegExp(r'^cubic-bezier\(\s*-?[\d.]+\s*,\s*-?[\d.]+\s*,\s*-?[\d.]+\s*,\s*-?[\d.]+\s*\)$').hasMatch(text)
          ? null
          : '要是 ease 一类的关键字或 cubic-bezier()';
    case 'backdrop':
      if (text == 'none') return null;
      for (final node in nodes) {
        if (node is! CssFunction || !const ['blur', 'saturate', 'brightness', 'contrast'].contains(node.lower)) {
          return '只能是 blur()、saturate()、brightness()、contrast() 的组合';
        }
        if (node.lower == 'blur') {
          final px = double.tryParse(
            RegExp(r'^(\d+\.?\d*)px$').firstMatch(stringifyCss(node.nodes).trim())?.group(1) ?? '',
          );
          if (px == null || !(px <= 40)) return 'blur 不能超过 40px';
        }
      }
      return null;
    default:
      return null;
  }
}

String _trim(double value) => value == value.roundToDouble() ? '${value.round()}' : '$value';

bool _isObject(Object? value) => value is Map;

/// 驗證主題包的清單（theme.json 的內容），只留下通過的設計變數。[id] 是資料夾的名稱；[css] 是清單寫的樣式檔的原文（讀到了才有，
/// 照 T-20–T-25 過濾成 [ThemeBuild.sheet]）。
ThemeBuild checkTheme(
  String id,
  Object? manifest, {
  Map<String, TokenSpec> tokens = tokenSpecs,
  List<String> harnesses = tokenHarnesses,
  String? css,
}) {
  final problems = <ThemeProblem>[];
  void report(String rule, [String token = '']) => problems.add((rule: rule, token: token));
  final json = manifest is Map ? manifest : const {};
  String text(String key) => json[key] is String ? json[key] as String : '';

  // T-01、T-02：清單的欄位。
  var usable = true;
  void broken(String rule) {
    usable = false;
    report(rule);
  }

  if (manifest is! Map) broken('T-02');
  final ownId = text('id');
  if (!_id.hasMatch(ownId) || const ['light', 'dark', 'system', 'default'].contains(ownId)) {
    broken('T-01');
  } else if (ownId != id) {
    broken('T-01');
  }
  final name = text('name');
  if (name.isEmpty || name.length > 40) broken('T-02');
  if (!_semver.hasMatch(text('version'))) broken('T-02');
  if (json['apiVersion'] != tokenApiVersion) broken('T-02');

  // 圖檔（paint 的 url() 只能指向列出的）。
  final assets = <String>{
    if (json['assets'] case final List list)
      for (final asset in list)
        if (asset is String && RegExp(r'^assets/[a-z0-9][a-z0-9._-]*\.(png|webp|jpg|svg)$').hasMatch(asset)) asset,
  };

  // T-03、T-10–T-12、T-15：變體與設計變數。
  final variants = json['variants'];
  final schemes = <String>[];
  if (!_isObject(variants)) {
    broken('T-03');
  } else {
    for (final scheme in const ['light', 'dark']) {
      if (_isObject((variants as Map)[scheme])) schemes.add(scheme);
    }
    if (schemes.isEmpty) broken('T-03');
  }

  /// 一組設計變數裡合規的。
  Map<String, String> accept(Object? given, {required bool terminalAllowed}) {
    final accepted = <String, String>{};
    if (given is! Map) return accepted;
    for (final MapEntry(key: token, value: raw) in given.entries) {
      final spec = tokens['$token'];
      if (spec == null || !spec.themeable) {
        report('T-10', '$token');
        continue;
      }
      if (!terminalAllowed && '$token'.startsWith('--term-')) {
        report('T-10', '$token');
        continue;
      }
      if (raw is! String) {
        report('T-11', '$token');
        continue;
      }
      final problem = checkTokenValue(spec.type, raw, assets, '$token');
      if (problem != null) {
        report(problem.contains('T-15') ? 'T-15' : 'T-11', '$token');
        continue;
      }
      if (cssReferences(raw).any((reference) => !tokens.containsKey(reference))) {
        report('T-12', '$token');
        continue;
      }
      accepted['$token'] = raw.trim();
    }
    return accepted;
  }

  /// 官方在這一套深淺的寫法。
  Map<String, String> officialOf(String scheme) => {
    for (final MapEntry(:key, :value) in tokens.entries)
      if (value.declared(dark: scheme == 'dark') case final String text) key: text,
  };

  /// T-12：循環引用。照底下那一層（[base]：官方的寫法；harness 那一組是官方加上這一套深淺寫的）加上 [own] 一起找：主題寫的
  /// `--brand: var(--link)` 會跟官方的 `--link: var(--brand)` 成圈，瀏覽器裡兩個都失效。只拿掉 [own] 裡在圈上的（照寫的
  /// 順序；一個圈只拿掉先找到的那一個），拿掉之後那個變數照底下那一層，再找下一個圈（跟網頁端一樣）。
  void dropCycles(Map<String, String> base, Map<String, String> own) {
    final merged = {...base, ...own};
    // 從 start 的引用出發走得回 start 就是在圈上。
    bool onCycle(String start) {
      final seen = <String>{};
      final pending = [...cssReferences(merged[start] ?? '')];
      while (pending.isNotEmpty) {
        final token = pending.removeLast();
        if (token == start) return true;
        if (!merged.containsKey(token) || !seen.add(token)) continue;
        pending.addAll(cssReferences(merged[token]!));
      }
      return false;
    }

    for (final token in own.keys.toList()) {
      if (!onCycle(token)) continue;
      report('T-12', token);
      own.remove(token);
      if (base[token] case final String under) {
        merged[token] = under;
      } else {
        merged.remove(token);
      }
    }
  }

  final built = <String, ThemeVariantTokens>{};
  final terminal = <String>[];
  for (final scheme in schemes) {
    final variant = (variants as Map)[scheme] as Map;
    final given = variant['tokens'];
    if (given is! Map || given.isEmpty) report('T-03');
    for (final key in variant.keys) {
      if (key != 'tokens' && key != 'harness') report('T-03');
    }
    final accepted = accept(given, terminalAllowed: true);
    dropCycles(officialOf(scheme), accepted);
    // 程式碼區塊沒寫自己的底色、邊框時跟著終端（官方的 --code-bg 是 var(--term-bg)）：主題寫的值直接給程式碼區塊，
    // 「终端配色」的開關不動到它。
    for (final (code, source) in const [('--code-bg', '--term-bg'), ('--code-border', '--term-border')]) {
      if (accepted.containsKey(source) && !accepted.containsKey(code)) accepted[code] = accepted[source]!;
    }
    final general = {
      for (final MapEntry(:key, :value) in accepted.entries)
        if (!key.startsWith('--term-')) key: value,
    };
    final term = {
      for (final MapEntry(:key, :value) in accepted.entries)
        if (key.startsWith('--term-')) key: value,
    };
    if (term.keys.any((token) => token != '--term-bg' && token != '--term-border')) terminal.add(scheme);
    final harness = <String, Map<String, String>>{};
    final blocks = variant['harness'];
    if (blocks != null) {
      if (blocks is! Map) {
        report('T-03');
      } else {
        for (final MapEntry(key: kind, value: block) in blocks.entries) {
          if (!harnesses.contains('$kind')) {
            report('T-03');
            continue;
          }
          final tokensOf = block is Map ? block['tokens'] : null;
          if (tokensOf is! Map || tokensOf.isEmpty) {
            report('T-03');
            continue;
          }
          final own = accept(tokensOf, terminalAllowed: false);
          dropCycles({...officialOf(scheme), ...accepted}, own);
          if (own.isNotEmpty) harness['$kind'] = own;
        }
      }
    }
    built[scheme] = ThemeVariantTokens(general: general, terminal: term, harness: harness);
  }

  // T-20–T-25：第二層的樣式（清單寫了合格的檔名、原文讀到了才算）。
  final cssName = json['css'];
  ThemeSheet? sheet;
  if (css != null && cssName is String && RegExp(r'^[a-z0-9][a-z0-9._-]*\.css$').hasMatch(cssName)) {
    sheet = parseThemeSheet(css, id: id, schemes: schemes, assets: assets, tokens: tokens);
    for (final problem in sheet.problems) {
      if (problem.level == 'error') report(problem.rule);
    }
  }

  final fonts = json['fonts'];
  return ThemeBuild(
    usable: usable,
    problems: problems,
    schemes: schemes,
    terminal: terminal,
    variants: built,
    css: cssName is String && cssName.isNotEmpty,
    fonts: fonts is List && fonts.isNotEmpty,
    sheet: sheet,
  );
}

/// App 尚未套用的部分（網頁端支援、App 尚未實作的項目）：主題頁照實寫出來。順序固定，
/// 都套用了是空的。
List<String> unappliedParts(ThemeBuild build, {Map<String, TokenSpec> tokens = tokenSpecs}) {
  // 第二步（圓角與長度、字重與大小寫、字距、各種陰影與 inset、動畫節奏，theme/theme_sizes.dart、inset_shadow.dart）、第三步
  // （漸層與圖檔的底、毛玻璃、輸入卡的光圈、問候的漸層字，theme/theme_paint.dart、ui/theme_surface.dart）與第四步（主題自帶的
  // 字體與 --sans、--mono，theme/theme_fonts.dart）都已套用，不再列出。第五步的掛勾樣式（theme.css）：讀到原文之後只列 App 還沒
  // 接上的掛勾與做不到的寫法（theme/theme_css.dart 的 unappliedSheetParts）；還沒讀到時不知道寫了哪些，不列。
  return [if (build.sheet case final ThemeSheet sheet) ...unappliedSheetParts(sheet)];
}
