// 主題包在 App 裡的樣子：把「官方的寫法＋主題寫的值」照 CSS 的規則解成實際的顏色與陰影（網頁端交給瀏覽器：styles.css 的
// :root 宣告官方的寫法，主題的樣式 `:root[data-theme][data-scheme] { … }` 蓋過去，再由瀏覽器代換 var()、算出顏色）。
//
// 規則（照 CSS Custom Properties 與網頁端 theme.ts、themeCheck.ts 的輸出）：
// - 根元素上的宣告照疊放的先後：官方浅色 → 官方深色（深色時，tokens.json 的 dark）→ 主題這一套的設計變數 → 終端的配色
//   （帶了終端配色、這台裝置關掉「终端配色」時整段不套）→ 現在的 harness 那一組（`variants.*.harness`）。
// - 推出來的變數跟著基本變數變：每個變數在根元素上代換 var()（`var(--x, 後備)` 沒有 --x 時用後備），例如主題改了
//   --brand，官方的 --brand-soft（color-mix(in oklch, var(--brand) 9%, transparent)）跟著變淡色。
// - 互相引用成一個圈的變數，整個圈都算無效（CSS 的 guaranteed-invalid）；無效或這一步畫不出來的值，照官方的寫法在這個主題
//   裡再算一次（例如 --app-bg 是漸層時照官方的 var(--bg)）。
// - 主題沒動到的變數（代換完跟官方一模一樣）直接用 tokens.dart 從網頁端量到的值：官方「默认」的畫面一點都不變。
// - 會話欄的每一列、分頁、收起的那一排照自己的 CLI 換色（網頁端在那個元素上寫 data-harness）：那個元素只重新宣告那一組
//   harness 自己寫的變數（其他的照根元素算好的繼承下來，所以 --primary 這類在根元素推出來的不會跟著變），見 [ThemeLook.harnessed]。
// 這裡解顏色、陰影與終端的配色；其他步驟照這裡代換完的值另外解：圓角這類長度、字重與動畫
// （theme_sizes.dart，第二步）、漸層與圖片的底、毛玻璃（theme_paint.dart，第三步）、--sans、--mono 與主題自帶的字體
// （theme_fonts.dart，第四步）。theme.css 的掛勾樣式過濾好放在 [ThemeLook.sheet]（theme_css.dart、theme_parts.dart，第五步）。
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart';

import '../logic/ansi.dart';
import '../logic/theme_check.dart';
import 'color_mix.dart' show OklchColor, ThemeColor;
import 'css_value.dart';
import 'theme_css.dart' show ThemeSheet;
import 'token_specs.dart';
import 'tokens.dart';

/// 只用樣式上色的地方用的終端顏色（網頁端根元素的 --tc-*：每一色對終端的底色至少 4.5:1，跟 xterm 調過的一樣）。主題帶了
/// 終端配色、這台裝置也要用時才有；沒有時各處照原本寫死的顏色（網頁端 `var(--tc-fg, #e4e4e7)` 的後備）。
class TerminalTones {
  const TerminalTones({required this.fg, required this.cursor, required this.ansi});

  factory TerminalTones.of(TerminalPalette palette) => TerminalTones(
    fg: ensureContrast(palette.foreground, palette.background),
    cursor: ensureContrast(palette.cursor, palette.background),
    ansi: [for (final color in palette.ansi) ensureContrast(color, palette.background)],
  );

  /// `--tc-fg`
  final Color fg;

  /// `--tc-cursor`
  final Color cursor;

  /// `--tc-black` … `--tc-bright-white`（16 色依序）。
  final List<Color> ansi;

  Color get green => ansi[2];
  Color get yellow => ansi[3];
  Color get blue => ansi[4];
  Color get magenta => ansi[5];
  Color get cyan => ansi[6];
  Color get white => ansi[7];
  Color get brightBlack => ansi[8];

  @override
  bool operator ==(Object other) =>
      other is TerminalTones && other.fg == fg && other.cursor == cursor && _sameList(other.ansi, ansi);

  @override
  int get hashCode => Object.hash(fg, cursor, Object.hashAll(ansi));
}

bool _sameList<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    if (a[index] != b[index]) return false;
  }
  return true;
}

/// 一個驗證過的主題包（清單裡的一個主題，照 id 與檔案內容的雜湊記著）：照深淺、終端配色與 harness 解出來的樣子都記下，
/// 同樣的條件拿到同一份（TapTheme 照它判斷要不要通知底下重畫）。
class ThemePack {
  ThemePack({required this.id, required this.hash, required this.build});

  final String id;

  /// 主題檔案內容的雜湊（清單的 hash）：變了就重新驗證、重新解。
  final String hash;
  final ThemeBuild build;
  final _looks = <(bool, bool, String?), ThemeLook>{};

  /// 這一套深淺的樣子：主題沒為 [harness] 寫一組時跟沒有 harness 一樣，沒帶終端配色時不管 [terminal]（同一份，不必重畫）。
  ThemeLook look({required bool dark, bool terminal = true, String? harness}) {
    final scheme = dark ? 'dark' : 'light';
    final own = harness != null && (build.variants[scheme]?.harness.containsKey(harness) ?? false) ? harness : null;
    final term = build.terminal.contains(scheme) ? terminal : true;
    return _looks[(dark, term, own)] ??= resolveTheme(build, id: id, dark: dark, terminal: term, harness: own);
  }
}

/// 主題包某一套深淺解出來的樣子。
class ThemeLook {
  ThemeLook._(
    this._values,
    this._harness,
    this._base, {
    required this.id,
    required this.dark,
    required this.colors,
    required this.shadows,
    required this.tones,
    this.sheet,
  });

  /// 主題的 id。
  final String id;
  final bool dark;
  final TapColors colors;
  final TapShadows shadows;

  /// 只用樣式上色的地方的終端顏色；主題沒帶終端配色或這台裝置關掉時是 null。
  final TerminalTones? tones;

  /// 主題的掛勾樣式（theme.css，主題第五步；ui/theme_part.dart 照它畫）；沒寫、還沒讀到是 null。
  final ThemeSheet? sheet;

  /// 根元素上每個變數代換完的值（無效的是 null）。
  final Map<String, String?> _values;
  final Map<String, Map<String, String>> _harness;
  final _Base _base;
  final _cache = <String, ({TapColors colors, TapShadows shadows})>{};

  /// 根元素上某個變數代換完的值（測試與之後幾步用）；無效或沒有這個變數是 null。
  String? valueOf(String token) => _values[token];

  /// 寫了自己 harness 的元素（會話欄的一列、分頁）用的顏色：只重新宣告那一組 harness 寫的變數，其他的照根元素繼承。
  /// 這個主題沒為 [harness] 寫一組（或 [harness] 是 null、就是現在的 harness）時跟根元素一樣。
  ({TapColors colors, TapShadows shadows}) harnessed(String? harness) {
    final own = harness == null ? null : _harness[harness];
    if (own == null) return (colors: colors, shadows: shadows);
    return _cache[harness!] ??= _build(
      _Env(own, inherited: _values).all(),
      base: _base,
      reference: _values,
      colors: colors,
      shadows: shadows,
    );
  }
}

/// 官方那一套（比對「主題有沒有動到」用）：根元素上代換完的值與 tokens.dart 量到的顏色、陰影。
class _Base {
  _Base(this.dark)
    : colors = dark ? TapColors.dark : TapColors.light,
      shadows = dark ? TapShadows.dark : TapShadows.light,
      declared = {
        for (final MapEntry(:key, :value) in tokenSpecs.entries)
          if (value.declared(dark: dark) case final String text) key: text,
      } {
    values = _Env(declared).all();
  }

  final bool dark;
  final TapColors colors;
  final TapShadows shadows;

  /// 官方的寫法。
  final Map<String, String> declared;
  late final Map<String, String?> values;

  static final _light = _Base(false);
  static final _dark = _Base(true);
  static _Base of(bool dark) => dark ? _dark : _light;
}

/// 解出主題包某一套深淺的樣子。[terminal] 是這台裝置要不要讓終端也換成主題的配色（主題頁的「终端配色」），[harness] 是
/// 現在的 harness（正在看的會話、新会话頁選的 CLI；網頁端根元素的 data-harness）。這一套沒有時照主題有的那一套。
ThemeLook resolveTheme(
  ThemeBuild build, {
  required String id,
  required bool dark,
  bool terminal = true,
  String? harness,
}) {
  final scheme = dark ? 'dark' : 'light';
  final variant = build.variants[scheme] ?? const ThemeVariantTokens();
  final base = _Base.of(dark);
  // 帶了終端配色、這台裝置關掉時，主題的那一段整段不套（網頁端的 data-terminal="native"）。
  final terminalTheme = build.terminal.contains(scheme);
  final applyTerminal = !terminalTheme || terminal;
  final own = harness == null ? null : variant.harness[harness];
  final declared = {...base.declared, ...variant.general, if (applyTerminal) ...variant.terminal, ...?own};
  final values = _Env(declared).all();
  final built = _build(
    values,
    base: base,
    reference: base.values,
    colors: base.colors,
    shadows: base.shadows,
    themed: declared,
  );
  final palette = TerminalPalette.of(built.colors);
  return ThemeLook._(
    values,
    {
      for (final MapEntry(:key, :value) in variant.harness.entries)
        if (key != harness) key: value,
    },
    base,
    id: id,
    dark: dark,
    colors: built.colors,
    shadows: built.shadows,
    tones: terminalTheme && terminal ? TerminalTones.of(palette) : null,
    sheet: build.sheet,
  );
}

/// 測試用：不走「跟官方一樣就用量到的值」的捷徑，每個顏色變數都照代換完的值自己算（[build] 是 null 時算官方的），驗證這裡的
/// 算法跟瀏覽器一樣。算不出來的不在裡面。
@visibleForTesting
Map<String, Color> debugComputedColors(ThemeBuild? build, {required bool dark, bool terminal = true, String? harness}) {
  final scheme = dark ? 'dark' : 'light';
  final variant = build?.variants[scheme] ?? const ThemeVariantTokens();
  final applyTerminal = !(build?.terminal.contains(scheme) ?? false) || terminal;
  final values = _Env({
    ..._Base.of(dark).declared,
    ...variant.general,
    if (applyTerminal) ...variant.terminal,
    ...?(harness == null ? null : variant.harness[harness]),
  }).all();
  return {
    for (final token in colorTokens)
      if (values[token] case final String value)
        if (cssColorOf(value, dark: dark) case final Color color) token: color,
  };
}

/// 照代換完的值換掉 [colors]、[shadows] 裡變了的那幾個：跟 [reference]（根元素是官方的值，寫了 harness 的元素是根元素的值）
/// 一樣的照 [colors]、[shadows] 原本的；跟官方一模一樣的用 tokens.dart 量的值（瀏覽器畫的）；其他的自己算。這一步畫不出來的
/// （漸層、認不得的寫法、無效的），照官方的寫法在這個主題裡再算一次（[themed] 是根元素上的宣告；寫了 harness 的元素照根元素的）。
({TapColors colors, TapShadows shadows}) _build(
  Map<String, String?> values, {
  required _Base base,
  required Map<String, String?> reference,
  required TapColors colors,
  required TapShadows shadows,
  Map<String, String>? themed,
}) {
  final dark = base.dark;
  String? official(String token) {
    final fallback = base.declared[token];
    if (fallback == null || themed == null) return null;
    return _Env({...themed, token: fallback}).value(token);
  }

  final colorValues = <String, Color>{};
  for (final token in colorTokens) {
    final value = values[token];
    if (value == reference[token]) continue;
    if (value == base.values[token]) {
      colorValues[token] = colorOf(base.colors, token)!;
      continue;
    }
    var color = value == null ? null : _colorOf(value, dark: dark);
    if (color == null) {
      final again = official(token);
      if (again != null) {
        color = again == base.values[token] ? colorOf(base.colors, token) : _colorOf(again, dark: dark);
      }
    }
    if (color != null) colorValues[token] = color;
  }
  final shadowValues = <String, List<BoxShadow>>{};
  final insetValues = <String, List<BoxShadow>>{};
  // 跟官方一模一樣的用 tokens.dart 量的（框外的那幾層與 inset 的那幾層）。
  _Layers officialLayers(String token) => (outer: shadowOf(base.shadows, token)!, inset: base.shadows.insetOf(token));
  for (final token in shadowTokens) {
    final value = values[token];
    if (value == reference[token]) continue;
    _Layers? layers;
    if (value == base.values[token]) {
      layers = officialLayers(token);
    } else {
      layers = value == null ? null : _shadowOf(value, dark: dark);
      if (layers == null) {
        final again = official(token);
        if (again != null) layers = again == base.values[token] ? officialLayers(token) : _shadowOf(again, dark: dark);
      }
    }
    if (layers == null) continue;
    shadowValues[token] = layers.outer;
    insetValues[token] = layers.inset;
  }
  return (colors: colorsWith(colors, colorValues), shadows: shadowsWith(shadows, shadowValues, insets: insetValues));
}

/// 一組陰影：畫在框外的那幾層與 inset 的那幾層（Flutter 的 BoxShadow 只畫在框外，inset 的由 theme/inset_shadow.dart 畫）。
typedef _Layers = ({List<BoxShadow> outer, List<BoxShadow> inset});

/// 一個顏色：之後在元件裡混色時照 Chromium 的規則處理色相（lib/theme/color_mix.dart）。照 oklch 寫的（`oklch()`、
/// `color-mix(in oklch, …)` 混出來的）記成 [OklchColor]，帶著寫的 L、C、H（彩度是 0 也照寫的色相）；其他的記成 [ThemeColor]
/// （換到 oklch 時彩度太低的色相不算數）。
Color? _colorOf(String value, {required bool dark}) {
  final parsed = parseCssColor(value, dark: dark);
  if (parsed == null) return null;
  final color = parsed.toColor();
  if (parsed.space != CssSpace.oklch) return ThemeColor(color);
  final (lightness, chroma) = (parsed.c0, parsed.c1);
  // 明度、彩度是 none 的（很少見）沒有可以照著混的值：照 sRGB 的值混。
  if (lightness == null || chroma == null) return color;
  return OklchColor.from(color, lightness, chroma, parsed.c2);
}

/// 陰影：框外的那幾層與 inset 的那幾層分開（inset 的照 CSS 畫在框裡、底色之上，見 theme/inset_shadow.dart）。
_Layers? _shadowOf(String value, {required bool dark}) {
  final layers = parseCssShadow(value, dark: dark);
  if (layers == null) return null;
  return (
    outer: [for (final layer in layers.where((layer) => !layer.inset)) layer.toBoxShadow()],
    inset: [for (final layer in layers.where((layer) => layer.inset)) layer.toBoxShadow()],
  );
}

/// 一個元素上的自訂屬性：宣告（原文）→ 代換完的值。[inherited] 是從外層繼承、已經代換好的（只有在這裡重新宣告的才在
/// 這裡代換）。
class _Env {
  _Env(this.declared, {this.inherited = const {}});

  final Map<String, String?> declared;
  final Map<String, String?> inherited;
  final _done = <String, String?>{};
  Set<String>? _cyclic;

  /// 每一個變數代換完的值（沒有在這裡宣告的照繼承的）。
  Map<String, String?> all() {
    final out = <String, String?>{...inherited};
    for (final token in declared.keys) {
      out[token] = value(token);
    }
    return out;
  }

  /// 依賴的圖裡成圈的那幾個（含後備裡引用的，CSS 照這樣算）：都算無效。
  Set<String> get cyclic => _cyclic ??= _findCycles();

  Set<String> _findCycles() {
    final edges = <String, List<String>>{
      for (final MapEntry(:key, :value) in declared.entries)
        key: [
          for (final reference in value == null ? const <String>[] : cssReferences(value))
            if (declared.containsKey(reference)) reference,
        ],
    };
    // Tarjan 找強連通的一團（大於一個、或自己引用自己的就是圈）。
    var index = 0;
    final order = <String, int>{};
    final low = <String, int>{};
    final stack = <String>[];
    final onStack = <String>{};
    final found = <String>{};
    void visit(String node) {
      order[node] = low[node] = index++;
      stack.add(node);
      onStack.add(node);
      for (final next in edges[node] ?? const <String>[]) {
        if (!order.containsKey(next)) {
          visit(next);
          low[node] = low[node]! < low[next]! ? low[node]! : low[next]!;
        } else if (onStack.contains(next)) {
          low[node] = low[node]! < order[next]! ? low[node]! : order[next]!;
        }
      }
      if (low[node] == order[node]) {
        final group = <String>[];
        String member;
        do {
          member = stack.removeLast();
          onStack.remove(member);
          group.add(member);
        } while (member != node);
        if (group.length > 1 || (edges[node]?.contains(node) ?? false)) found.addAll(group);
      }
    }

    for (final node in edges.keys) {
      if (!order.containsKey(node)) visit(node);
    }
    return found;
  }

  /// 一個變數代換完的值；沒有、在圈裡、引用了無效又沒有後備的是 null。
  String? value(String token) {
    if (_done.containsKey(token)) return _done[token];
    if (!declared.containsKey(token)) return inherited[token];
    final text = declared[token];
    final result = text == null || cyclic.contains(token) ? null : _substitute(parseCss(text));
    _done[token] = result;
    return result;
  }

  /// 換掉一串節點裡的 var()；有無效的引用（又沒有後備）時是 null。
  String? _substitute(List<CssNode> nodes) {
    final out = StringBuffer();
    for (final node in nodes) {
      if (node is CssFunction && node.lower == 'var') {
        final parts = splitCss(node.nodes, ',');
        final name = meaningful(parts.first).whereType<CssWord>().firstOrNull?.value;
        final replaced = name == null ? null : value(name);
        if (replaced != null) {
          out.write(replaced);
          continue;
        }
        if (parts.length < 2) return null;
        // 後備是第一個逗號之後的全部（可以再有逗號）。
        final fallbackNodes = node.nodes.sublist(
          node.nodes.indexWhere((item) => item is CssDiv && item.value == ',') + 1,
        );
        final fallback = _substitute(fallbackNodes);
        if (fallback == null) return null;
        out.write(fallback.trim());
        continue;
      }
      if (node is CssFunction) {
        final inner = _substitute(node.nodes);
        if (inner == null) return null;
        out.write('${node.name}($inner)');
        continue;
      }
      out.write(node.toString());
    }
    return out.toString().trim();
  }
}
